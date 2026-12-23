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
            useOnDeviceRecognition = true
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
    /// 本机识别模型没下好时强制本机会直接报错；出错一次就关掉本机强制，
    /// 让系统自己选（可能走云端），保证先有字幕。
    private var useOnDeviceRecognition = true
    private var lastRecognitionRestartAt = Date.distantPast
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

        if Date().timeIntervalSince(recognitionStartedAt) > maxRecognitionSeconds {
            restartRecognition()
        }
        guard let request = recognitionRequest else { return }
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

    private func makePCMBuffer(from samples: [Int16]) -> AVAudioPCMBuffer? {
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: SharedConfig.sampleRate,
            channels: 1,
            interleaved: true
        ) else { return nil }
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: format,
            frameCapacity: AVAudioFrameCount(samples.count)
        ) else { return nil }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        if let channel = buffer.int16ChannelData?[0] {
            samples.withUnsafeBufferPointer { src in
                if let base = src.baseAddress {
                    channel.update(from: base, count: samples.count)
                }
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
        recognizer = SFSpeechRecognizer(locale: Locale(identifier: sourceLanguage.id))
        guard let recognizer, recognizer.isAvailable else {
            recognitionStateText = "识别不可用（\(sourceLanguage.displayName)）"
            statusText = "这个语言的识别暂时不可用，换个语言或等语言包下好"
            return
        }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        // 优先本机识别：快、不上传。但本机模型没下好时强制本机会直接报错，
        // 出错后 useOnDeviceRecognition 会被关掉，改让系统自己选。
        if useOnDeviceRecognition, recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }
        recognitionRequest = request
        recognitionStartedAt = Date()
        recognitionStateText = useOnDeviceRecognition ? "识别中（本机）" : "识别中"

        recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            Task { @MainActor in
                guard let self, self.isRunning else { return }
                if let result {
                    let text = result.bestTranscription.formattedString
                    self.handleRecognized(text, isFinal: result.isFinal)
                    if result.isFinal {
                        self.restartRecognition()
                        return
                    }
                }
                if error != nil {
                    // 本机模型没就绪是最常见原因：先关掉本机强制再重启。
                    if self.useOnDeviceRecognition {
                        self.useOnDeviceRecognition = false
                        self.recognitionStateText = "本机识别没就绪，改系统自动选"
                    } else {
                        self.recognitionStateText = "识别出错，重启中"
                    }
                    self.restartRecognitionThrottled()
                }
            }
        }
    }

    private func restartRecognition() {
        guard isRunning else { return }
        lastRecognitionRestartAt = Date()
        startRecognition()
    }

    /// 出错重启限流，避免错误连环触发时疯狂重启。
    private func restartRecognitionThrottled() {
        guard isRunning else { return }
        let elapsed = Date().timeIntervalSince(lastRecognitionRestartAt)
        if elapsed >= 1 {
            restartRecognition()
        } else {
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, self.isRunning else { return }
                self.restartRecognition()
            }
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
