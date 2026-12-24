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
    /// 最新几条屏幕文字中文翻译（新的在前，最多保留 3 条；
    /// 实际显示 1/2/3 条由设置决定），
    /// 只显示在「屏幕评论」区，和主播说的话彻底分开。
    @Published private(set) var lines: [String] = []
    /// 状态一句话：未开启/等共享画面/已识别 x 行/黑屏读不到/发热降帧。
    @Published private(set) var statusText: String = "屏幕文字：等共享画面"
    /// 同值不赋值：@Published 同值赋值也触发整界面重渲染，
    /// 轮询每 0.25 秒重复写同一句状态是设置卡顿帮凶。
    private func setStatus(_ next: String) {
        if next != statusText { statusText = next }
    }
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
    /// 评论区稳定显示：新评论译好才整批替换，旧评论先留着；
    /// 两批间隔随设置「翻译速度」滑杆联动（2.9 起滑杆只管显示节奏：
    /// 字幕保留时长 + 评论换批间隔，不再拖慢主播送翻）：
    /// 慢端约 1.56 秒（评论保留久一点再换批），默认 0.54 处
    /// 0.8 秒（2.7 现行为），快端 0.15 秒（评论跟得紧）。
    /// 期间只保留最新一批，防整区闪烁；拖动滑杆立刻生效。
    private var linesPublishInterval: TimeInterval {
        let speed = min(1, max(0,
            UserDefaults.standard.object(forKey: "settings.translationSpeed")
                as? Double ?? 0.54))
        return 0.15 + 1.41 * (1 - speed)
    }
    private var lastLinesPublishAt = Date.distantPast
    private var pendingLines: [String]?
    private var pendingLinesTask: Task<Void, Never>?
    /// 主播当前说话的中文译文 + 原文（ContentView 同步进来）。
    /// 屏幕 OCR 会把自己的字幕窗/预览读回去，凡是和说话相同或
    /// 高度重合的行一律过滤，不让评论区混进主播的话。
    var speechEchoTexts: [String] = [] {
        didSet { pruneEchoLines() }
    }

    func setEnabled(_ enabled: Bool) {
        isEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: "settings.screenText")
        // 同步给扩展：关了扩展就停抽帧省电。
        let defaults = SharedConfig.sharedDefaults
        defaults?.set(enabled, forKey: SharedConfig.screenTextEnabledKey)
        defaults?.synchronize()
        if !enabled {
            pendingLines = nil
            pendingLinesTask?.cancel()
            pendingLinesTask = nil
            lines = []
            setStatus("屏幕文字：已关闭")
        } else if isRunning {
            setStatus("屏幕文字：等共享画面")
        }
    }

    func start() {
        guard !isRunning else { return }
        isRunning = true
        // 启动时把开关同步给扩展（默认开，扩展没收到过也按开处理）。
        setEnabled(isEnabled)
        pollTimer?.invalidate()
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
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
            minGap = 0.45
        case .serious:
            minGap = 3
            setStatus("屏幕文字：手机发热，已降帧（声音字幕不受影响）")
        case .critical:
            setStatus("屏幕文字：手机过热，暂停读屏（声音字幕不受影响）")
            return
        @unknown default:
            minGap = 0.45
        }
        guard Date().timeIntervalSince(lastProcessedAt) >= minGap else { return }

        SharedConfig.sharedDefaults?.synchronize()
        let frameAt = SharedConfig.sharedDefaults?
            .double(forKey: SharedConfig.screenFrameAtKey) ?? 0
        guard frameAt > lastFrameAt else {
            if frameAt == 0 || Date().timeIntervalSince1970 - frameAt > 5 {
                if emptyFrameStreak == 0 {
                    setStatus("屏幕文字：等共享画面（点开始共享后自动读评论）")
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
        Task.detached(priority: .userInitiated) { [weak self] in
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
        // 礼物计数噪声：「27 fireworks」「x27 rose」这类数字打头
        // 带礼物词的不是评论，不要。
        if isGiftCountNoise(text) { return false }
        // 符号打头的极短垃圾行（真机「× aes」）：OCR 把图标/
        // 计数残片读成符号+几个字母，不是评论。
        if isSymbolGarbage(text) { return false }
        return true
    }

    /// 符号垃圾判定：符号打头且字母不足 5 个，如「× aes」
    /// 「♪ abc」。正常短评论（lol/omg/wow/hi/yes/love/nice 等）
    /// 和字母够多的行（「❤️ love you」）放行，不误杀。
    private nonisolated static func isSymbolGarbage(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard let first = trimmed.first,
              !first.isLetter, !first.isNumber else { return false }
        let letters = trimmed.filter(\.isLetter)
        guard letters.count < 5 else { return false }
        let commonShort: Set<String> = [
            "lol", "omg", "wow", "hi", "yes", "no", "ok", "thx",
            "love", "nice",
        ]
        return !commonShort.contains(String(letters).lowercased())
    }

    /// 礼物计数噪声判定（原文阶段）：以数字（可带 x/×）开头，
    /// 且含礼物词（英/中），或数字占大半。真评论一般不这样开头。
    private nonisolated static func isGiftCountNoise(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard let first = trimmed.first,
              first.isNumber || first == "x" || first == "X" || first == "×"
        else { return false }
        // x/× 开头后面必须紧跟数字才算计数（如 x27），普通英文词不误伤。
        if !first.isNumber {
            let second = trimmed.dropFirst().first
            guard second?.isNumber == true else { return false }
        }
        let lower = trimmed.lowercased()
        let giftWords = [
            "firework", "gift", "rose", "heart", "coin", "diamond",
            "star", "flame", "fire", "like", "follow",
            "烟花", "玫瑰", "爱心", "礼物", "金币", "钻石",
            "星星", "火焰", "点赞", "关注",
        ]
        if giftWords.contains(where: { lower.contains($0) }) { return true }
        // 数字占一半以上（如「27 27 27」刷屏计数）也不要。
        let digits = trimmed.filter(\.isNumber).count
        return digits * 2 >= trimmed.count
    }

    /// 礼物计数噪声判定（译文阶段）：「27个烟花」「27 火的改变」
    /// 这类数字打头 + 量词/礼物词的中文，翻译后也要拦一道。
    private nonisolated static func isTranslatedGiftNoise(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard trimmed.first?.isNumber == true else { return false }
        let giftWords = [
            "烟花", "玫瑰", "爱心", "礼物", "金币", "钻石", "星星",
            "火焰", "火的", "点赞", "关注",
        ]
        // 礼物词出现在前 6 个字内才拦；「27岁了」这类真评论放行。
        let head = String(trimmed.prefix(6))
        if giftWords.contains(where: { head.contains($0) }) { return true }
        // 只有量词（个/朵/颗/枚/束）时还要求整行很短，
        // 「27个烟花」拦、「3个问题想问主播」这类真评论放行。
        let measureWords = ["个", "朵", "颗", "枚", "束"]
        return trimmed.count <= 7
            && measureWords.contains(where: { head.contains($0) })
    }

    /// 回声判定：候选行与主播说话（译文或原文）相同或高度重合。
    /// 归一化后一方包含另一方（短边至少 2 字、且占长边一半以上），
    /// 或字符二元组重合率 ≥ 0.6，都算把自己的字幕读回去了。
    private nonisolated static func isEcho(_ candidate: String, of speechTexts: [String]) -> Bool {
        let cand = fingerprint(of: candidate)
        guard cand.count >= 2 else { return false }
        for speech in speechTexts {
            let ref = fingerprint(of: speech)
            guard ref.count >= 2 else { continue }
            if cand == ref { return true }
            let (short, long) = cand.count <= ref.count ? (cand, ref) : (ref, cand)
            if long.contains(short), short.count * 2 >= long.count {
                return true
            }
            if bigramOverlap(cand, ref) >= 0.6 { return true }
        }
        return false
    }

    /// 字符二元组 Jaccard 重合率，判「高度重合」用。
    private nonisolated static func bigramOverlap(_ a: String, _ b: String) -> Double {
        func bigrams(_ text: String) -> Set<String> {
            let chars = Array(text)
            guard chars.count >= 2 else { return [text] }
            return Set((0..<(chars.count - 1)).map { String(chars[$0...($0 + 1)]) })
        }
        let setA = bigrams(a)
        let setB = bigrams(b)
        let union = setA.union(setB).count
        guard union > 0 else { return 0 }
        return Double(setA.intersection(setB).count) / Double(union)
    }

    /// 说话更新后，把已显示评论里与新说话重合的清掉
    /// （回声可能先于说话译文进评论区）。
    private func pruneEchoLines() {
        guard !lines.isEmpty, !speechEchoTexts.isEmpty else { return }
        let kept = lines.filter { !Self.isEcho($0, of: speechEchoTexts) }
        if kept != lines { publishLines(kept) }
    }

    /// 文本指纹：只留字母数字小写，滚动位置变了指纹不变，去重靠它。
    private nonisolated static func fingerprint(of text: String) -> String {
        String(text.lowercased().unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0)
        }.map(Character.init))
    }

    // MARK: - 去重 + 翻译（批内并行，声音字幕仍是主线）

    private func handleRecognizedLines(_ recognized: [String]) {
        if recognized.count != lastLineCount {
            lastLineCount = recognized.count
        }
        if recognized.isEmpty {
            emptyFrameStreak += 1
            if emptyFrameStreak >= 10 {
                setStatus("屏幕文字：读不到字（受保护视频可能是黑屏，或画面上没字）")
            }
            return
        }
        emptyFrameStreak = 0
        setStatus("屏幕文字：已识别 \(recognized.count) 行")

        pruneSeen()
        let now = Date()
        var fresh: [String] = []
        for line in recognized {
            // 把自己字幕读回去的行（与主播说话原文/译文重合）直接丢。
            if Self.isEcho(line, of: speechEchoTexts) { continue }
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
            // 一批最多 4 条并行翻（旧版串行逐条等），顺序保持不变；
            // 缓存命中的直接用，不进翻译通道。
            var slots: [String?] = fresh.map {
                self.translationCache[Self.fingerprint(of: $0)]
            }
            // 最多 2 条并行：评论是副线，4 路齐发会和主播翻译
            // 抢系统翻译服务，主播中文被拖超时空白（真机）。
            let pending = fresh.enumerated().filter { slots[$0.offset] == nil }
            var cursor = 0
            while cursor < pending.count {
                let batch = Array(pending[cursor..<min(cursor + 2, pending.count)])
                cursor += batch.count
                await withTaskGroup(of: (Int, String).self) { group in
                    for (index, line) in batch {
                        group.addTask { @MainActor [weak self] in
                            guard let self else { return (index, line) }
                            return (index, await self.translateLine(line).text)
                        }
                    }
                    for await (index, translated) in group {
                        slots[index] = translated
                        // 翻失败回退原文的不许进缓存、不许占去重名额：
                        // 旧版把原文当译文缓存+指纹已见，这条评论
                        // 永远不再重试，评论区长期不译（真机）。
                        if translated != fresh[index] {
                            self.translationCache[Self.fingerprint(of: fresh[index])] = translated
                        } else {
                            self.seenFingerprints.removeValue(
                                forKey: Self.fingerprint(of: fresh[index]))
                        }
                    }
                }
            }
            let translatedBatch = slots.map { $0 ?? "" }
            guard self.isEnabled else { return }
            // 译文阶段再拦一道：与主播说话重合的、礼物计数的不要
            // （原文是英文时回声要翻完才看得出来，如 Come on→快点儿）。
            let clean = translatedBatch.filter {
                !Self.isEcho($0, of: self.speechEchoTexts)
                    && !Self.isTranslatedGiftNoise($0)
                    && !Self.isSymbolGarbage($0)
            }
            // 新的在前，保留最新 3 条；显示条数由设置截取。
            // clean 为空时不发布，旧评论继续留着，不闪空。
            if !clean.isEmpty {
                self.publishLines(Array((clean + self.lines).prefix(3)))
            }
        }
    }

    private func publishLines(_ next: [String]) {
        guard next != lines else {
            pendingLines = nil
            return
        }
        let elapsed = Date().timeIntervalSince(lastLinesPublishAt)
        if lines.isEmpty || elapsed >= linesPublishInterval {
            pendingLines = nil
            pendingLinesTask?.cancel()
            pendingLinesTask = nil
            lines = next
            lastLinesPublishAt = Date()
            return
        }
        pendingLines = next
        guard pendingLinesTask == nil else { return }
        pendingLinesTask = Task { @MainActor [weak self] in
            // 分段等：拖快滑杆后间隔变短，立刻跟上，不等旧间隔。
            while let self, !Task.isCancelled,
                  Date().timeIntervalSince(self.lastLinesPublishAt)
                      < self.linesPublishInterval {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            guard let self, !Task.isCancelled else { return }
            self.pendingLinesTask = nil
            guard self.isEnabled, let pending = self.pendingLines else {
                self.pendingLines = nil
                return
            }
            self.pendingLines = nil
            if pending != self.lines {
                self.lines = pending
                self.lastLinesPublishAt = Date()
            }
        }
    }

    private func pruneSeen() {
        let cutoff = Date().addingTimeInterval(-600)
        seenFingerprints = seenFingerprints.filter { $0.value > cutoff }
        if translationCache.count > 300 {
            translationCache.removeAll()
        }
    }

    private func translateLine(_ line: String) async -> (text: String, ok: Bool) {
        let code = Self.detectLanguageCode(of: line)
        guard code != "zh" else { return (line, true) }
        // 三级兜底同主播翻译：判定语言 -> 自动检测 -> 英文。
        // 阿尔巴尼亚语等未覆盖语言判定会给出 sq 等真实码，
        // 系统支持就直译，不支持再退英文，最后显示原文不白屏。
        var codes: [String] = [code]
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(line)
        if var detected = recognizer.dominantLanguage?.rawValue {
            if detected == "tl" { detected = "fil" }
            detected = String(detected.split(separator: "-").first
                              ?? Substring(detected))
            if !detected.hasPrefix("zh"), !codes.contains(detected) {
                codes.append(detected)
            }
        }
        if !codes.contains("en") { codes.append("en") }
        var lastError: Error?
        for attempt in codes {
            do {
                let translated = try await Self.translateOnce(
                    line, sourceCode: attempt, timeout: 4)
                return (translated, true)
            } catch {
                lastError = error
            }
        }
        // 状态如实写：超时就写超时，只有语言包真没下载/
        // 不支持才写没就绪，不许一律甩锅语言包（真机截图
        // 语言包已就绪、评论却写没就绪，自相矛盾）。
        if let lastError,
           TranslationError.notInstalled ~= lastError
            || TranslationError.unsupportedLanguagePairing ~= lastError
            || TranslationError.unsupportedSourceLanguage ~= lastError {
            setStatus("屏幕文字：翻译语言包没就绪，先显示原文")
        } else {
            setStatus("屏幕文字：评论翻译超时，先显示原文（会自动重试）")
        }
        return (line, false)
    }

    /// 一次评论翻译：全新 session + 4 秒超时竞速（不取消 session），
    /// 防评论翻译卡死占着通道拖主播翻译。
    private nonisolated static func translateOnce(
        _ text: String, sourceCode: String, timeout: TimeInterval
    ) async throws -> String {
        let session = TranslationSession(
            installedSource: Locale.Language(identifier: sourceCode),
            target: Locale.Language(identifier: "zh-Hans")
        )
        return try await withCheckedThrowingContinuation { continuation in
            let box = CommentResumeOnce(continuation)
            Task {
                do {
                    let response = try await session.translate(text)
                    box.resume(returning: response.targetText)
                } catch {
                    box.resume(throwing: error)
                }
            }
            Task {
                try? await Task.sleep(
                    nanoseconds: UInt64(timeout * 1_000_000_000))
                box.resume(throwing: CommentTimeoutError())
            }
        }
    }

    private struct CommentTimeoutError: Error {}

    private final class CommentResumeOnce: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<String, Error>?
        init(_ continuation: CheckedContinuation<String, Error>) {
            self.continuation = continuation
        }
        func resume(returning value: String) {
            lock.lock(); let cont = continuation; continuation = nil; lock.unlock()
            cont?.resume(returning: value)
        }
        func resume(throwing error: Error) {
            lock.lock(); let cont = continuation; continuation = nil; lock.unlock()
            cont?.resume(throwing: error)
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
        var hasArabicScript = false
        var hasCyrillic = false
        var scriptCode: String?
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x3040...0x30FF: hasKana = true
            case 0xAC00...0xD7AF: hasHangul = true
            case 0x0E00...0x0E7F: hasThai = true
            case 0x0E80...0x0EFF: scriptCode = scriptCode ?? "lo"
            case 0x1000...0x109F: scriptCode = scriptCode ?? "my"
            case 0x1780...0x17FF: scriptCode = scriptCode ?? "km"
            case 0x0370...0x03FF: scriptCode = scriptCode ?? "el"
            case 0x0590...0x05FF: scriptCode = scriptCode ?? "he"
            case 0x0980...0x09FF: scriptCode = scriptCode ?? "bn"
            case 0x0B80...0x0BFF: scriptCode = scriptCode ?? "ta"
            // 阿拉伯字母可能是阿拉伯/波斯/乌尔都，西里尔字母
            // 可能是俄/乌克兰，交给 NaturalLanguage 细分。
            case 0x0600...0x06FF: hasArabicScript = true
            case 0x0900...0x097F: scriptCode = scriptCode ?? "hi"
            case 0x0400...0x04FF: hasCyrillic = true
            default: continue
            }
        }
        if hasKana { return "ja" }
        if hasHangul { return "ko" }
        if hasThai { return "th" }
        if let scriptCode { return scriptCode }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        if recognizer.dominantLanguage?.rawValue == "tl" { return "fil" }
        // 新增语言用 rawValue 判定，避免枚举成员名差异。
        switch recognizer.dominantLanguage?.rawValue {
        case "it": return "it"
        case "nl": return "nl"
        case "tr": return "tr"
        case "pl": return "pl"
        case "uk": return "uk"
        case "sv": return "sv"
        case "nb", "no": return "nb"
        case "da": return "da"
        case "fi": return "fi"
        case "cs": return "cs"
        case "el": return "el"
        case "he": return "he"
        case "fa": return "fa"
        case "ur": return "ur"
        case "bn": return "bn"
        case "ta": return "ta"
        default: break
        }
        if hasArabicScript { return "ar" }
        if hasCyrillic { return "ru" }
        switch recognizer.dominantLanguage {
        case .english: return "en"
        case .spanish: return "es"
        case .french: return "fr"
        case .german: return "de"
        case .vietnamese: return "vi"
        case .japanese: return "ja"
        case .korean: return "ko"
        case .thai: return "th"
        case .indonesian: return "id"
        case .malay: return "ms"
        case .portuguese: return "pt"
        case .russian: return "ru"
        case .arabic: return "ar"
        case .hindi: return "hi"
        case .burmese: return "my"
        case .khmer: return "km"
        case .lao: return "lo"
        case .simplifiedChinese, .traditionalChinese: return "zh"
        default:
            // 阿尔巴尼亚语 sq 等未单列语言保留真实码直译，
            // 系统不支持时 translateLine 会退英文兜底。
            if let raw = recognizer.dominantLanguage?.rawValue,
               !raw.hasPrefix("zh") {
                return String(raw.split(separator: "-").first
                              ?? Substring(raw))
            }
            return "en"
        }
    }
}
