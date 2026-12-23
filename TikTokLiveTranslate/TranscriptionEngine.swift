import AVFoundation
import Combine
import Foundation
import Speech
import Translation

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
    @Published private(set) var translatedText: String = "字幕准备中…"
    @Published private(set) var statusText: String = "还没开始"
    @Published private(set) var isBroadcastRunning = false

    var sourceLanguage: SourceLanguage = .fallback {
        didSet {
            SharedConfig.sharedDefaults?.set(sourceLanguage.id, forKey: SharedConfig.sourceLanguageKey)
            if isRunning { restartRecognition() }
        }
    }

    private var ring: AudioRingBuffer?
    private var pumpTimer: Timer?
    private var recognizer: SFSpeechRecognizer?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var recognitionStartedAt = Date()
    private var isRunning = false
    private var lastTranslatedSource = ""
    private var lastTranslateAt = Date.distantPast
    private var translateTask: Task<Void, Never>?

    /// Speech 单次识别任务有约 1 分钟上限，到点主动重启，衔接不断句太久。
    private let maxRecognitionSeconds: TimeInterval = 50

    // MARK: - 启停

    func start() {
        guard !isRunning else { return }
        isRunning = true
        statusText = "正在启动…"
        Task {
            let authorized = await requestSpeechAuthorization()
            guard authorized else {
                statusText = "没拿到语音识别权限，去设置里打开"
                isRunning = false
                return
            }
            activateAudioSession()
            ring = AudioRingBuffer()
            ring?.skipToLatest()
            startRecognition()
            startPump()
            statusText = "已开始，去 TikTok 进直播间"
        }
    }

    func stop() {
        isRunning = false
        pumpTimer?.invalidate()
        pumpTimer = nil
        stopRecognition()
        translateTask?.cancel()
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
        guard !samples.isEmpty else { return }

        if Date().timeIntervalSince(recognitionStartedAt) > maxRecognitionSeconds {
            restartRecognition()
        }
        guard let request = recognitionRequest else { return }
        guard let buffer = makePCMBuffer(from: samples) else { return }
        request.append(buffer)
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
        let defaults = SharedConfig.sharedDefaults
        let running = defaults?.bool(forKey: SharedConfig.broadcastRunningKey) ?? false
        let heartbeat = defaults?.double(forKey: SharedConfig.broadcastHeartbeatKey) ?? 0
        let alive = running && Date().timeIntervalSince1970 - heartbeat < 6
        if alive != isBroadcastRunning {
            isBroadcastRunning = alive
            statusText = alive ? "正在听直播声音" : "等屏幕共享开始"
        }
    }

    // MARK: - Speech 识别

    private func startRecognition() {
        stopRecognition()
        recognizer = SFSpeechRecognizer(locale: Locale(identifier: sourceLanguage.id))
        guard let recognizer, recognizer.isAvailable else {
            statusText = "这个语言的识别暂时不可用"
            return
        }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        // 优先本机识别：快、不上传。语言包没下好时系统会自动走云端。
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }
        recognitionRequest = request
        recognitionStartedAt = Date()

        recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            Task { @MainActor in
                guard let self else { return }
                if let result {
                    let text = result.bestTranscription.formattedString
                    self.handleRecognized(text, isFinal: result.isFinal)
                    if result.isFinal, self.isRunning {
                        self.restartRecognition()
                    }
                }
                if error != nil, self.isRunning {
                    // 识别出错（常见于长时间没声音）就重启一轮，不停字幕。
                    self.restartRecognition()
                }
            }
        }
    }

    private func restartRecognition() {
        guard isRunning else { return }
        startRecognition()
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
        // 中间结果也翻，但节流：至少间隔 0.6 秒，且文本变了才翻。
        let now = Date()
        guard trimmed != lastTranslatedSource,
              isFinal || now.timeIntervalSince(lastTranslateAt) >= 0.6
        else { return }
        lastTranslatedSource = trimmed
        lastTranslateAt = now
        translate(trimmed)
    }

    // MARK: - Translation 翻译（iOS 26 本机翻译）

    private func translate(_ text: String) {
        translateTask?.cancel()
        let sourceCode = sourceLanguage.translationCode
        translateTask = Task { [weak self] in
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
                self.publishSubtitle()
            } catch {
                // 语言包没下好或翻译失败：先把原文顶上，不让字幕窗空白。
                guard !Task.isCancelled else { return }
                self.translatedText = text
                self.statusText = "翻译没成功，先显示原文（检查语言包）"
                self.publishSubtitle()
            }
        }
    }

    private func publishSubtitle() {
        let defaults = SharedConfig.sharedDefaults
        defaults?.set(originalText, forKey: SharedConfig.subtitleOriginalKey)
        defaults?.set(translatedText, forKey: SharedConfig.subtitleTranslatedKey)
        defaults?.set(Date().timeIntervalSince1970, forKey: SharedConfig.subtitleUpdatedAtKey)
    }
}
