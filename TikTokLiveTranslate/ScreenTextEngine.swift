import Foundation
import ImageIO
import NaturalLanguage
import Translation
import Vision

/// 屏幕文字翻译：读扩展抽的屏幕帧（评论、标题、画面上的字），
/// 本机 OCR 识别、去重、翻成中文，显示在字幕窗下区。
///
/// 隐私：画面只在这台手机里识别，识别完即弃，不存档、不上传。
/// 优先级：声音字幕是主线，屏幕文字是副线——忙时丢帧，
/// 发热时降帧并明示，绝不拖慢声音字幕。
/// 受保护视频（Netflix 等 DRM）共享画面是黑屏，读不到字会明示，
/// TikTok/YouTube 的评论标题不受影响。
@MainActor
final class ScreenTextEngine: ObservableObject {
    /// 最新几条屏幕文字中文翻译（新的在前，最多 3 条），字幕窗下区显示。
    @Published private(set) var lines: [String] = []
    /// 状态一句话：未开启/等共享画面/已识别 x 行/黑屏读不到/发热降帧。
    @Published private(set) var statusText: String = "屏幕文字：等共享画面"
    /// 最近一帧识别到的有效行数，诊断用。
    @Published private(set) var lastLineCount: Int = 0
    /// 开关，默认开（全自动不用手动），记住选择并同步给扩展。
    @Published private(set) var isEnabled: Bool =
        UserDefaults.standard.object(forKey: "settings.screenText") as? Bool ?? true

    private var pollTimer: Timer?
    private var isRunning = false
    private var lastFrameAt: Double = 0
    private var isProcessing = false
    private var lastProcessedAt = Date.distantPast
    /// 已见文本指纹 -> 首次见到时间，滚动评论不重复翻。
    private var seenFingerprints: [String: Date] = [:]
    /// 翻译缓存：同一句再出现直接用，不重复翻。
    private var translationCache: [String: String] = [:]
    /// 连续有帧但读不到字的次数，判断黑屏/无字用。
    private var emptyFrameStreak = 0

    func setEnabled(_ enabled: Bool) {
        isEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: "settings.screenText")
        // 同步给扩展：关了扩展就停抽帧省电。
        let defaults = SharedConfig.sharedDefaults
        defaults?.set(enabled, forKey: SharedConfig.screenTextEnabledKey)
        defaults?.synchronize()
        if !enabled {
            lines = []
            statusText = "屏幕文字：已关闭"
        } else if isRunning {
            statusText = "屏幕文字：等共享画面"
        }
    }

    func start() {
        guard !isRunning else { return }
        isRunning = true
        // 启动时把开关同步给扩展（默认开，扩展没收到过也按开处理）。
        setEnabled(isEnabled)
        pollTimer?.invalidate()
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.pollOnce() }
        }
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    func stop() {
        isRunning = false
        pollTimer?.invalidate()
        pollTimer = nil
    }

    // MARK: - 轮询新帧

    private func pollOnce() {
        guard isEnabled, !isProcessing else { return }
        // 发热降帧：越热处理间隔越长，严重发热暂停并明示，保声音主线。
        let thermal = ProcessInfo.processInfo.thermalState
        let minGap: TimeInterval
        switch thermal {
        case .nominal, .fair:
            minGap = 0.8
        case .serious:
            minGap = 3
            statusText = "屏幕文字：手机发热，已降帧（声音字幕不受影响）"
        case .critical:
            statusText = "屏幕文字：手机过热，暂停读屏（声音字幕不受影响）"
            return
        @unknown default:
            minGap = 0.8
        }
        guard Date().timeIntervalSince(lastProcessedAt) >= minGap else { return }

        SharedConfig.sharedDefaults?.synchronize()
        let frameAt = SharedConfig.sharedDefaults?
            .double(forKey: SharedConfig.screenFrameAtKey) ?? 0
        guard frameAt > lastFrameAt else {
            if frameAt == 0 || Date().timeIntervalSince1970 - frameAt > 5 {
                if emptyFrameStreak == 0 {
                    statusText = "屏幕文字：等共享画面（点开始共享后自动读评论）"
                }
            }
            return
        }
        guard let url = SharedConfig.screenFrameURL,
              let data = try? Data(contentsOf: url), !data.isEmpty
        else { return }
        lastFrameAt = frameAt
        lastProcessedAt = Date()
        isProcessing = true
        Task.detached(priority: .utility) { [weak self] in
            let recognized = Self.recognizeText(in: data)
            await MainActor.run {
                guard let self else { return }
                self.isProcessing = false
                guard self.isRunning, self.isEnabled else { return }
                self.handleRecognizedLines(recognized)
            }
        }
    }

    // MARK: - OCR（后台线程，副线低优先级）

    private nonisolated static func recognizeText(in data: Data) -> [String] {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { return [] }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        // 让系统自己判文字语言（英/日/韩/泰等评论都能读）。
        request.automaticallyDetectsLanguage = true
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return []
        }
        let observations = request.results ?? []
        // Vision 坐标原点在左下：y 大的在上面，按从上到下排。
        let sorted = observations.sorted {
            $0.boundingBox.origin.y > $1.boundingBox.origin.y
        }
        var lines: [String] = []
        for observation in sorted {
            guard let candidate = observation.topCandidates(1).first,
                  candidate.confidence > 0.3
            else { continue }
            let text = candidate.string
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if isUsefulLine(text) {
                lines.append(text)
            }
        }
        return lines
    }

    /// 过滤：已是中文的行、纯数字符号、@用户名、太短的噪声不要。
    private nonisolated static func isUsefulLine(_ text: String) -> Bool {
        guard text.count >= 2 else { return false }
        // @用户名（没空格）跳过，评论正文才翻。
        if text.hasPrefix("@"), !text.contains(" ") { return false }
        var letters = 0
        var chinese = 0
        for scalar in text.unicodeScalars {
            if CharacterSet.letters.contains(scalar) {
                letters += 1
            }
            if (0x4E00...0x9FFF).contains(scalar.value) {
                chinese += 1
            }
        }
        guard letters >= 2 else { return false }
        // 大半是中文说明本来就是中文，不用翻。
        if chinese * 2 > letters { return false }
        return true
    }

    /// 文本指纹：只留字母数字小写，滚动位置变了指纹不变，去重靠它。
    private nonisolated static func fingerprint(of text: String) -> String {
        String(text.lowercased().unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0)
        }.map(Character.init))
    }

    // MARK: - 去重 + 翻译（串行，不和声音翻译抢）

    private func handleRecognizedLines(_ recognized: [String]) {
        lastLineCount = recognized.count
        if recognized.isEmpty {
            emptyFrameStreak += 1
            if emptyFrameStreak >= 10 {
                statusText = "屏幕文字：读不到字（受保护视频可能是黑屏，或画面上没字）"
            }
            return
        }
        emptyFrameStreak = 0
        statusText = "屏幕文字：已识别 \(recognized.count) 行"

        pruneSeen()
        let now = Date()
        var fresh: [String] = []
        for line in recognized {
            let key = Self.fingerprint(of: line)
            guard key.count >= 2, seenFingerprints[key] == nil else { continue }
            seenFingerprints[key] = now
            fresh.append(line)
            // 每帧最多翻 4 条新的，评论刷太快只跟最新，不堆积。
            if fresh.count >= 4 { break }
        }
        guard !fresh.isEmpty else { return }

        Task { @MainActor [weak self] in
            guard let self else { return }
            var translatedBatch: [String] = []
            for line in fresh {
                let key = Self.fingerprint(of: line)
                if let cached = self.translationCache[key] {
                    translatedBatch.append(cached)
                    continue
                }
                let translated = await self.translateLine(line)
                self.translationCache[key] = translated
                translatedBatch.append(translated)
            }
            guard self.isEnabled else { return }
            // 新的在前，只留最新 3 条，不刷屏不盖主播。
            self.lines = Array((translatedBatch + self.lines).prefix(3))
        }
    }

    private func pruneSeen() {
        let cutoff = Date().addingTimeInterval(-600)
        seenFingerprints = seenFingerprints.filter { $0.value > cutoff }
        if translationCache.count > 300 {
            translationCache.removeAll()
        }
    }

    private func translateLine(_ line: String) async -> String {
        let code = Self.detectLanguageCode(of: line)
        guard code != "zh" else { return line }
        do {
            let session = TranslationSession(
                installedSource: Locale.Language(identifier: code),
                target: Locale.Language(identifier: "zh-Hans")
            )
            let response = try await session.translate(line)
            return response.targetText
        } catch {
            // 语言包没就绪先显示原文，不白屏。
            statusText = "屏幕文字：翻译语言包没就绪，先显示原文"
            return line
        }
    }

    /// 判语种：先看文字系统（假名=日文、谚文=韩文、泰文=泰文），
    /// 拉丁字母再用 NaturalLanguage 分英/西/法/德/越。
    private nonisolated static func detectLanguageCode(of text: String) -> String {
        // 全文扫一遍：假名/谚文/泰文是铁证，汉字可能是中文也可能是日文汉字，
        // 不能见汉字就判中文（日文评论常汉字打头、假名在后面）。
        var hasKana = false
        var hasHangul = false
        var hasThai = false
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x3040...0x30FF: hasKana = true
            case 0xAC00...0xD7AF: hasHangul = true
            case 0x0E00...0x0E7F: hasThai = true
            default: continue
            }
        }
        if hasKana { return "ja" }
        if hasHangul { return "ko" }
        if hasThai { return "th" }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        switch recognizer.dominantLanguage {
        case .english: return "en"
        case .spanish: return "es"
        case .french: return "fr"
        case .german: return "de"
        case .vietnamese: return "vi"
        case .japanese: return "ja"
        case .korean: return "ko"
        case .thai: return "th"
        case .simplifiedChinese, .traditionalChinese: return "zh"
        default: return "en"
        }
    }
}
