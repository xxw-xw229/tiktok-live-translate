import AVFoundation
import Combine
import Foundation
import Speech
import Translation

/// 一句字幕记录（最近几句，可复制）。
struct SubtitleEntry: Identifiable, Equatable {
    let id = UUID()
    let original: String
    let translated: String
    let date: Date
}

/// 主 App 的发动机：从共享环形缓冲读扩展转发的 TikTok 直播声音，
/// 用 Speech 识别成原文，用 Translation 框架翻成简体中文。
///
/// 主 App 切到后台后靠两样东西保持运行：
/// 1. 画中画字幕窗开着（PictureInPictureController）；
/// 2. UIBackgroundModes 的 audio + 活跃的 AVAudioSession。
/// 两样缺一样，系统都可能把主 App 挂起，字幕就会停。
@MainActor
final class TranscriptionEngine: ObservableObject {
    @Published private(set) var originalText: String = ""
    @Published private(set) var translatedText: String = "还没听到声音，去直播间试试"
    @Published private(set) var statusText: String = "还没开始"
    @Published private(set) var isBroadcastRunning = false
    /// 语音识别权限被拒时为 true，界面显示去设置打开的提示和按钮。
    @Published private(set) var speechPermissionDenied = false
    /// 最近音频电平 0~1（主 App 实际读到的声音），诊断条显示。
    @Published private(set) var audioLevel: Double = 0
    /// 识别状态一句话：未启动/识别中/出错重启中/语言不可用。
    @Published private(set) var recognitionStateText: String = "识别未启动"
    /// 扩展心跳诊断：已连接（x 秒前）/未连接。
    @Published private(set) var heartbeatText: String = "共享未连接"
    /// 最近几句字幕，新的在最上面，最多留 20 句。
    @Published private(set) var history: [SubtitleEntry] = []
    /// 语言包状态，ContentView 的 translationTask 回填。
    @Published var languagePackText: String = "语言包未检查"
    @Published private(set) var isRunning = false

    var sourceLanguage: SourceLanguage = .fallback {
        didSet {
            SharedConfig.sharedDefaults?.set(sourceLanguage.id, forKey: SharedConfig.sourceLanguageKey)
            // 只有真的换了语言才重置本机识别尝试。界面 onAppear 每次都会
            // 赋同一个值，原来无条件重置会把已确认的回退又切回本机强制。
            guard oldValue.id != sourceLanguage.id else { return }
            if isRunning { restartRecognition() }
        }
    }

    private var ring: AudioRingBuffer?
    private var pumpTimer: Timer?
    private var recognizer: SFSpeechRecognizer?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var recognitionStartedAt = Date()
    private var lastTranslatedSource = ""
    private var lastTranslateAt = Date.distantPast
    private var translateTask: Task<Void, Never>?
    /// 1.2 起默认不强制本机识别：模型没下好时强制本机直接报错、
    /// 不回退云端，是 1.1「识别出错重启中」的最疑似根因。
    /// 先让系统自己选（本机模型就绪走本机，否则走云端），先保证有字幕；
    /// 验证通了以后再考虑恢复本机优先。
    private var useOnDeviceRecognition = false
    private var lastRecognitionRestartAt = Date.distantPast
    /// 识别任务代次：重启后旧任务的取消/错误回调还会晚到，
    /// 不隔离的话旧回调会把刚启动的新任务又重启掉，连环重启永远出不了字。
    private var recognitionGeneration = 0
    /// 识别重启间隙（旧任务取消、新任务未建好）先攒着的音频，
    /// 新任务建好立刻喂进去，重启不丢话。最多攒约 3 秒，超了丢最旧。
    private var pendingSamples: [Int16] = []
    private let maxPendingSamples = 48_000
    private var broadcastAliveSince: Date?
    private var lastAudibleAt: Date?
    private var lastDiagnosticAt = Date.distantPast
    private var warnedNoAudio = false

    /// Speech 单次识别任务有约 1 分钟上限，到点主动重启，衔接不断句太久。
    private let maxRecognitionSeconds: TimeInterval = 50
    /// 共享已连接但超过这么久没听到声音，就提示检查。
    private let noAudioWarnSeconds: TimeInterval = 15

    // MARK: - 启停

    func start() {
        guard !isRunning else { return }
        isRunning = true
        statusText = "正在启动…"
        Task {
            let authorized = await requestSpeechAuthorization()
            guard authorized else {
                speechPermissionDenied = true
                statusText = "没拿到语音识别权限：去「设置 → 隐私与安全性 → 语音识别」打开「直播翻译」"
                recognitionStateText = "识别没权限"
                isRunning = false
                return
            }
            speechPermissionDenied = false
            activateAudioSession()
            ring = AudioRingBuffer()
            if ring == nil {
                statusText = "共享容器拿不到，声音传不过来（看下面诊断行）"
            }
            ring?.skipToLatest()
            startRecognition()
            startPump()
            if isBroadcastRunning {
                statusText = "正在听直播声音"
            } else {
                statusText = "等屏幕共享开始：点下面蓝色大按钮"
            }
        }
    }

    func stop() {
        isRunning = false
        pumpTimer?.invalidate()
        pumpTimer = nil
        stopRecognition()
        recognitionGeneration += 1
        pendingSamples = []
        translateTask?.cancel()
        audioLevel = 0
        recognitionStateText = "识别已停止"
        statusText = "已停止"
    }

    // MARK: - 权限与音频会话

    private func requestSpeechAuthorization() async -> Bool {
        await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status == .authorized)
            }
        }
    }

    private func activateAudioSession() {
        let session = AVAudioSession.sharedInstance()
        // 只播放不录音：声音来自扩展转发的系统声音，不用麦克风。
        // .mixWithOthers 保证不打断 TikTok 的声音。
        try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        try? session.setActive(true)
    }

    // MARK: - 音频泵：环形缓冲 -> 识别请求

    private func startPump() {
        pumpTimer?.invalidate()
        // 每 100ms 读一次新音频喂给识别器。
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.pumpOnce() }
        }
        RunLoop.main.add(timer, forMode: .common)
        pumpTimer = timer
    }

    private func pumpOnce() {
        refreshBroadcastState()
        guard let ring else { return }
        let samples = ring.readAvailable()
        if samples.isEmpty {
            audioLevel = max(0, audioLevel * 0.8)
            checkNoAudioWarning()
            return
        }

        let level = Self.level(of: samples)
        audioLevel = max(level, audioLevel * 0.7)
        if level > 0.01 {
            lastAudibleAt = Date()
            if warnedNoAudio {
                warnedNoAudio = false
                statusText = "听到声音了，正在识别"
            }
        }
        checkNoAudioWarning()

        if recognitionRequest != nil,
           Date().timeIntervalSince(recognitionStartedAt) > maxRecognitionSeconds {
            restartRecognition()
        }
        // 识别请求还没建好（重启间隙）时音频先攒着，不丢。
        guard let request = recognitionRequest else {
            pendingSamples.append(contentsOf: samples)
            if pendingSamples.count > maxPendingSamples {
                pendingSamples.removeFirst(pendingSamples.count - maxPendingSamples)
            }
            return
        }
        guard let buffer = makePCMBuffer(from: samples) else { return }
        request.append(buffer)
    }

    /// 采样电平：均方根 / 满量程，0~1。
    private static func level(of samples: [Int16]) -> Double {
        guard !samples.isEmpty else { return 0 }
        var sum = 0.0
        for sample in samples {
            let value = Double(sample) / 32768.0
            sum += value * value
        }
        return min(1.0, (sum / Double(samples.count)).squareRoot() * 3)
    }

    private func checkNoAudioWarning() {
        guard isBroadcastRunning, !warnedNoAudio else { return }
        let reference = lastAudibleAt ?? broadcastAliveSince
        guard let reference,
              Date().timeIntervalSince(reference) > noAudioWarnSeconds
        else { return }
        warnedNoAudio = true
        statusText = "共享开着但 15 秒没听到声音：确认 TikTok 直播有声音、没静音，再不行停掉共享重开一次"
    }

    /// 环里是 Int16，喂识别器前转 Float32（Speech 官方示例和麦克风
    /// tap 都是 Float32；Int16 本身不一定报错，但转掉排除一个变量）。
    /// 顺带 1.5 倍增益帮主播声音偏小时识别，削顶钳在 ±1。
    private func makePCMBuffer(from samples: [Int16]) -> AVAudioPCMBuffer? {
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: SharedConfig.sampleRate,
            channels: 1,
            interleaved: false
        ) else { return nil }
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: format,
            frameCapacity: AVAudioFrameCount(samples.count)
        ) else { return nil }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        if let channel = buffer.floatChannelData?[0] {
            for index in samples.indices {
                let value = Float(samples[index]) / 32768.0 * 1.5
                channel[index] = max(-1.0, min(1.0, value))
            }
        }
        return buffer
    }

    private func refreshBroadcastState() {
        // 跨进程读 UserDefaults 可能有缓存，每秒强制同步一次。
        let now = Date()
        if now.timeIntervalSince(lastDiagnosticAt) >= 1 {
            lastDiagnosticAt = now
            SharedConfig.sharedDefaults?.synchronize()
        }
        let defaults = SharedConfig.sharedDefaults
        let running = defaults?.bool(forKey: SharedConfig.broadcastRunningKey) ?? false
        let heartbeat = defaults?.double(forKey: SharedConfig.broadcastHeartbeatKey) ?? 0
        let heartbeatAge = heartbeat > 0 ? now.timeIntervalSince1970 - heartbeat : -1
        let alive = running && heartbeatAge >= 0 && heartbeatAge < 6

        if alive {
            heartbeatText = "共享已连接（心跳 \(Int(heartbeatAge)) 秒前）"
        } else if running {
            heartbeatText = "共享标记开着但心跳断了（\(heartbeatAge < 0 ? "无心跳" : "\(Int(heartbeatAge)) 秒前")）"
        } else {
            heartbeatText = "共享未连接"
        }

        if alive != isBroadcastRunning {
            isBroadcastRunning = alive
            if alive {
                broadcastAliveSince = now
                lastAudibleAt = nil
                warnedNoAudio = false
                statusText = "共享已连接，正在听直播声音"
                // 共享刚开始，环里可能有旧声音，跳到最新。
                ring?.skipToLatest()
            } else {
                broadcastAliveSince = nil
                statusText = "等屏幕共享开始：点下面蓝色大按钮"
            }
        }
    }

    // MARK: - Speech 识别

    private func startRecognition() {
        stopRecognition()
        recognitionGeneration += 1
        let generation = recognitionGeneration
        recognizer = SFSpeechRecognizer(locale: Locale(identifier: sourceLanguage.id))
        guard let recognizer, recognizer.isAvailable else {
            recognitionStateText = "识别不可用（\(sourceLanguage.displayName) \(sourceLanguage.id)）"
            statusText = "这个语言的识别暂时不可用，换个语言或等语言包下好"
            return
        }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        // 直播是连续说话，用听写模式而不是短句搜索模式。
        request.taskHint = .dictation
        // 1.2 默认不强制本机（见 useOnDeviceRecognition 说明），
        // 让系统自己选本机或云端。
        if useOnDeviceRecognition, recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }
        recognitionRequest = request
        recognitionStartedAt = Date()
        recognitionStateText = useOnDeviceRecognition
            ? "识别中（本机 \(sourceLanguage.id)）"
            : "识别中（系统自动选 \(sourceLanguage.id)）"

        recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            Task { @MainActor in
                // 旧任务的晚到回调（取消/错误）一律忽略，
                // 否则会把刚启动的新任务又重启掉，连环重启出不了字。
                guard let self, self.isRunning,
                      generation == self.recognitionGeneration else { return }
                if let result {
                    let text = result.bestTranscription.formattedString
                    self.handleRecognized(text, isFinal: result.isFinal)
                    if result.isFinal {
                        self.restartRecognition()
                        return
                    }
                }
                if let error {
                    self.handleRecognitionError(error as NSError)
                }
            }
        }

        // 重启间隙攒下的音频立刻喂给新任务，不丢话。
        if !pendingSamples.isEmpty {
            let pending = pendingSamples
            pendingSamples = []
            if let buffer = makePCMBuffer(from: pending) {
                request.append(buffer)
            }
        }
    }

    /// 识别错误分类处理。诊断行必须带 domain+code 原文，
    /// 1.1 只显示「识别出错」真机上根本定位不了。
    /// 常见码（Apple 文档/社区一致口径）：
    /// - kAFAssistantErrorDomain 1110：没识别到说话（静音/噪音），
    ///   不是故障，快速重启继续听，不误报出错、不切本机设置；
    /// - kLSRErrorDomain 102：本机识别资源没装好，关本机强制；
    /// - kLSRErrorDomain 201：Siri/听写被关，明示去设置，慢速重试；
    /// - kLSRErrorDomain 301：请求被取消（多半是自己重启），忽略；
    /// - kAFAssistantErrorDomain 1100：上一个实例还没结束，退避久一点；
    /// - 203/1101/1107：识别连接失败/中断，退避重启。
    private func handleRecognitionError(_ error: NSError) {
        let tag = "\(error.domain) \(error.code)"
        switch (error.domain, error.code) {
        case (_, 1110):
            recognitionStateText = "正在听（暂时没识别到说话，\(tag)）"
            restartRecognitionThrottled(delay: 0.3)
        case (_, 301):
            // 自己取消的，不重启、不报错。
            return
        case (_, 102), (_, 300):
            useOnDeviceRecognition = false
            recognitionStateText = "本机识别资源没就绪，改系统自动选（\(tag)）"
            restartRecognitionThrottled(delay: 0.5)
        case (_, 201):
            recognitionStateText = "Siri/听写没开，识别用不了（\(tag)）：去设置打开 Siri 和听写"
            restartRecognitionThrottled(delay: 5)
        case (_, 1100):
            recognitionStateText = "识别重启中（上一个还没结束，\(tag)）"
            restartRecognitionThrottled(delay: 1.5)
        default:
            recognitionStateText = "识别出错，重启中（\(tag)）"
            restartRecognitionThrottled(delay: 1)
        }
    }

    private func restartRecognition() {
        guard isRunning else { return }
        lastRecognitionRestartAt = Date()
        startRecognition()
    }

    /// 出错重启退避：距上次重启太近就等够 delay 再重启，
    /// 避免错误连环触发时疯狂重启（还会撞 1100 上一个还没结束）。
    /// 等待期间音频由 pump 攒进 pendingSamples，不丢。
    private func restartRecognitionThrottled(delay: TimeInterval) {
        guard isRunning else { return }
        // 先停掉出错的任务，pump 才会把音频攒起来而不是喂给死请求。
        stopRecognition()
        recognitionGeneration += 1
        let elapsed = Date().timeIntervalSince(lastRecognitionRestartAt)
        let wait = max(delay, 1 - elapsed)
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            guard let self, self.isRunning, self.recognitionRequest == nil else { return }
            self.restartRecognition()
        }
    }

    private func stopRecognition() {
        recognitionRequest?.endAudio()
        recognitionTask?.cancel()
        recognitionRequest = nil
        recognitionTask = nil
    }

    private func handleRecognized(_ text: String, isFinal: Bool) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        originalText = trimmed
        recognitionStateText = "识别中（已出字）"
        // 中间结果也翻，但节流：至少间隔 0.6 秒，且文本变了才翻。
        let now = Date()
        guard trimmed != lastTranslatedSource,
              isFinal || now.timeIntervalSince(lastTranslateAt) >= 0.6
        else { return }
        lastTranslatedSource = trimmed
        lastTranslateAt = now
        translate(trimmed, isFinal: isFinal)
    }

    // MARK: - Translation 翻译（iOS 26 本机翻译）

    private func translate(_ text: String, isFinal: Bool) {
        translateTask?.cancel()
        let sourceCode = sourceLanguage.translationCode
        translateTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                // iOS 26 起可以无界面直接建会话，前提是语言包已下载。
                // 首次下载语言包在主界面用 translationTask 触发（见 ContentView）。
                let session = TranslationSession(
                    installedSource: Locale.Language(identifier: sourceCode),
                    target: Locale.Language(identifier: "zh-Hans")
                )
                let response = try await session.translate(text)
                guard !Task.isCancelled else { return }
                self.translatedText = response.targetText
                if isFinal {
                    self.appendHistory(original: text, translated: response.targetText)
                }
                self.publishSubtitle()
            } catch {
                // 语言包没下好或翻译失败：先把原文顶上，不让字幕窗空白。
                guard !Task.isCancelled else { return }
                self.translatedText = text
                self.languagePackText = "翻译语言包没就绪，先显示原文"
                if isFinal {
                    self.appendHistory(original: text, translated: text)
                }
                self.publishSubtitle()
            }
        }
    }

    private func appendHistory(original: String, translated: String) {
        if history.first?.original == original { return }
        history.insert(
            SubtitleEntry(original: original, translated: translated, date: Date()),
            at: 0
        )
        if history.count > 20 {
            history.removeLast(history.count - 20)
        }
    }

    private func publishSubtitle() {
        let defaults = SharedConfig.sharedDefaults
        defaults?.set(originalText, forKey: SharedConfig.subtitleOriginalKey)
        defaults?.set(translatedText, forKey: SharedConfig.subtitleTranslatedKey)
        defaults?.set(Date().timeIntervalSince1970, forKey: SharedConfig.subtitleUpdatedAtKey)
    }
}
