import AVFoundation
import AVKit
import CoreMedia
import UIKit

/// 字幕字号三档。
enum SubtitleFontSize: String, CaseIterable, Identifiable {
    case small = "小"
    case medium = "中"
    case large = "大"

    var id: String { rawValue }

    /// 画在 640x360 帧上的中文基准字号。
    var translatedPointSize: CGFloat {
        switch self {
        case .small: return 36
        case .medium: return 44
        case .large: return 54
        }
    }
}

/// 画中画字幕窗：验收标准的核心。
/// 打开翻译软件开始后切到 TikTok，这个小窗飘在 TikTok 画面上出中文，
/// 能拖动、能缩放、点一下能回主 App。
///
/// 实现方式：AVPictureInPictureController + AVSampleBufferDisplayLayer，
/// 把字幕文字画成一帧帧图片喂进去。不是播视频文件，是实时渲染字幕帧。
///
/// 2026-12-24 真机问题：切到 TikTok 后字幕窗没飘出来，且界面上看不到
/// 任何失败原因。本版修：帧时间戳改用主机时钟（原来用自增秒数，
/// 和 timebase 对不上帧可能被系统丢弃）；启动失败自动重试几次；
/// 失败原因显示在界面诊断行；开始时先喂「正在听…」占位帧。
@MainActor
final class SubtitlePictureInPicture: NSObject, ObservableObject {
    @Published private(set) var isActive = false
    /// 字幕窗状态一句话：未启动/启动中/已飘出/启动失败+原因。
    @Published private(set) var stateText = "字幕窗未启动"

    /// 字号三档和双语开关，记住上次选择。
    @Published var fontSize: SubtitleFontSize {
        didSet {
            UserDefaults.standard.set(fontSize.rawValue, forKey: "settings.subtitleFontSize")
            cachedFrameKey = nil
            enqueueFrame()
        }
    }
    @Published var bilingual: Bool {
        didSet {
            UserDefaults.standard.set(bilingual, forKey: "settings.bilingual")
            cachedFrameKey = nil
            enqueueFrame()
        }
    }
    /// 字幕窗角落显示的语言标签，如「英文→中文」。
    var languageLabel: String = "英文→中文" {
        didSet {
            cachedFrameKey = nil
            enqueueFrame()
        }
    }

    private let displayLayer = AVSampleBufferDisplayLayer()
    private var pipController: AVPictureInPictureController?
    private var heartbeatTimer: Timer?
    private var currentOriginal = ""
    private var currentTranslated = "正在听…"
    private var startRetryCount = 0
    private var cachedFrameKey: String?
    private var cachedPixelBuffer: CVPixelBuffer?

    /// 字幕帧尺寸：宽屏小窗，16:9。
    private let frameSize = CGSize(width: 640, height: 360)

    override init() {
        let savedSize = UserDefaults.standard.string(forKey: "settings.subtitleFontSize")
        fontSize = SubtitleFontSize(rawValue: savedSize ?? "") ?? .medium
        bilingual = UserDefaults.standard.object(forKey: "settings.bilingual") as? Bool ?? true
        super.init()
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = UIColor(red: 0.05, green: 0.05, blue: 0.08, alpha: 1).cgColor
        // 必须给 displayLayer 一个 timebase，画中画才认它在“播放”。
        // 时间戳和 timebase 都以主机时钟为准，两边必须对齐，
        // 否则帧会被当成过期/未来帧丢掉，窗就飘不出来。
        var timebase: CMTimebase?
        CMTimebaseCreateWithSourceClock(
            allocator: kCFAllocatorDefault,
            sourceClock: CMClockGetHostTimeClock(),
            timebaseOut: &timebase
        )
        if let timebase {
            CMTimebaseSetTime(timebase, time: CMClockGetTime(CMClockGetHostTimeClock()))
            CMTimebaseSetRate(timebase, rate: 1.0)
            displayLayer.controlTimebase = timebase
        }
    }

    /// 把 displayLayer 挂到界面上（画中画要求源 layer 在视图层级里）。
    func attach(to view: UIView) {
        if displayLayer.superlayer !== view.layer {
            displayLayer.removeFromSuperlayer()
            displayLayer.frame = view.bounds
            view.layer.addSublayer(displayLayer)
        }
        prepareController()
        enqueueFrame()
    }

    func layout(in view: UIView) {
        displayLayer.frame = view.bounds
    }

    var isSupported: Bool {
        AVPictureInPictureController.isPictureInPictureSupported()
    }

    private func prepareController() {
        guard isSupported, pipController == nil else { return }
        let source = AVPictureInPictureController.ContentSource(
            sampleBufferDisplayLayer: displayLayer,
            playbackDelegate: self
        )
        let controller = AVPictureInPictureController(contentSource: source)
        controller.delegate = self
        // 切到 TikTok 时自动进画中画，不用小谢再点。
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        controller.requiresLinearPlayback = false
        pipController = controller
    }

    /// 启动字幕窗：先激活音频会话、喂占位帧，再启动；失败自动重试。
    func start() {
        guard isSupported else {
            stateText = "这台手机不支持画中画字幕窗"
            return
        }
        activateAudioSession()
        prepareController()
        enqueueFrame()
        startHeartbeat()
        if isActive {
            stateText = "字幕窗已飘出"
            return
        }
        stateText = "字幕窗启动中…"
        startRetryCount = 0
        pipController?.startPictureInPicture()
        scheduleStartRetry()
    }

    /// 启动后 1.5 秒还没飘出来就重试，最多 3 次，原因留在 stateText。
    private func scheduleStartRetry() {
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard let self, !self.isActive else { return }
            if self.startRetryCount < 3 {
                self.startRetryCount += 1
                self.stateText = "字幕窗启动中…（重试 \(self.startRetryCount)/3）"
                self.activateAudioSession()
                self.enqueueFrame()
                self.pipController?.startPictureInPicture()
                self.scheduleStartRetry()
            } else if self.stateText.hasPrefix("字幕窗启动中") {
                self.stateText = "字幕窗没飘出来：点「飘出字幕窗」再试，或检查设置里画中画开关"
            }
        }
    }

    func stop() {
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil
        pipController?.stopPictureInPicture()
        if !isActive {
            stateText = "字幕窗未启动"
        }
    }

    private func activateAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        try? session.setActive(true)
    }

    /// 新字幕到了就立刻刷一帧。
    func update(original: String, translated: String) {
        currentOriginal = original
        currentTranslated = translated.isEmpty ? "正在听…" : translated
        enqueueFrame()
    }

    /// 每秒补一帧，防止系统觉得“视频停了”把画中画收掉。
    /// 文本没变时复用缓存帧，只换时间戳，不重复渲染省电。
    private func startHeartbeat() {
        heartbeatTimer?.invalidate()
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.enqueueFrame() }
        }
        RunLoop.main.add(timer, forMode: .common)
        heartbeatTimer = timer
    }

    private func enqueueFrame() {
        let key = [
            currentOriginal,
            currentTranslated,
            fontSize.rawValue,
            bilingual ? "双语" : "纯中文",
            languageLabel,
        ].joined(separator: "|")
        let pixelBuffer: CVPixelBuffer
        if key == cachedFrameKey, let cachedPixelBuffer {
            pixelBuffer = cachedPixelBuffer
        } else {
            guard let rendered = SubtitleRenderer.render(
                original: bilingual ? currentOriginal : "",
                translated: currentTranslated,
                languageLabel: languageLabel,
                fontSize: fontSize,
                size: frameSize
            ) else { return }
            pixelBuffer = rendered
            cachedFrameKey = key
            cachedPixelBuffer = rendered
        }

        var formatDescription: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescriptionOut: &formatDescription
        )
        guard let formatDescription else { return }

        // 时间戳用主机时钟，和 timebase 同源对齐。
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 1),
            presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        let status = CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescription: formatDescription,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        )
        guard status == noErr, let sampleBuffer else { return }

        if displayLayer.status == .failed {
            displayLayer.flush()
        }
        displayLayer.enqueue(sampleBuffer)
    }
}

extension SubtitlePictureInPicture: AVPictureInPictureControllerDelegate {
    nonisolated func pictureInPictureControllerDidStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        Task { @MainActor in
            self.isActive = true
            self.stateText = "字幕窗已飘出"
        }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        Task { @MainActor in
            self.isActive = false
            self.stateText = "字幕窗已关闭，点「飘出字幕窗」重新打开"
        }
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: Error
    ) {
        let message = error.localizedDescription
        Task { @MainActor in
            self.isActive = false
            self.stateText = "字幕窗启动失败：\(message)"
        }
    }
}

extension SubtitlePictureInPicture: AVPictureInPictureSampleBufferPlaybackDelegate {
    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        setPlaying playing: Bool
    ) {}

    nonisolated func pictureInPictureControllerTimeRangeForPlayback(
        _ pictureInPictureController: AVPictureInPictureController
    ) -> CMTimeRange {
        // 直播式：没有起止点。
        CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
    }

    nonisolated func pictureInPictureControllerIsPlaybackPaused(
        _ pictureInPictureController: AVPictureInPictureController
    ) -> Bool {
        false
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        didTransitionToRenderSize newRenderSize: CMVideoDimensions
    ) {}

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        skipByInterval skipInterval: CMTime,
        completion completionHandler: @escaping () -> Void
    ) {
        completionHandler()
    }
}

/// 把字幕画成一帧图片：深色底、左上语言标签、大号中文、下面小字原文。
enum SubtitleRenderer {
    static func render(
        original: String,
        translated: String,
        languageLabel: String,
        fontSize: SubtitleFontSize,
        size: CGSize
    ) -> CVPixelBuffer? {
        var pixelBuffer: CVPixelBuffer?
        let attrs: [String: Any] = [
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
        ]
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            Int(size.width),
            Int(size.height),
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary,
            &pixelBuffer
        )
        guard status == kCVReturnSuccess, let pixelBuffer else { return nil }

        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }

        guard let context = CGContext(
            data: CVPixelBufferGetBaseAddress(pixelBuffer),
            width: Int(size.width),
            height: Int(size.height),
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer),
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }

        // CGContext 原点在左下，翻转成左上方便排版。
        context.translateBy(x: 0, y: size.height)
        context.scaleBy(x: 1, y: -1)
        UIGraphicsPushContext(context)
        defer { UIGraphicsPopContext() }

        // 背景：半透明深色，飘在 TikTok 上不刺眼。
        UIColor(red: 0.05, green: 0.05, blue: 0.08, alpha: 0.92).setFill()
        UIBezierPath(rect: CGRect(origin: .zero, size: size)).fill()

        let padding: CGFloat = 28
        let textWidth = size.width - padding * 2

        // 左上语言标签，如「英文→中文」。
        let labelAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: 22, weight: .medium),
            .foregroundColor: UIColor(white: 0.65, alpha: 1),
        ]
        (languageLabel as NSString).draw(
            at: CGPoint(x: padding, y: 16),
            withAttributes: labelAttrs
        )

        // 中文译文：大字，最多 3 行。
        let translatedStyle = NSMutableParagraphStyle()
        translatedStyle.alignment = .center
        translatedStyle.lineBreakMode = .byTruncatingTail
        let translatedAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: fontSize.translatedPointSize, weight: .semibold),
            .foregroundColor: UIColor.white,
            .paragraphStyle: translatedStyle,
        ]
        let translatedRect = CGRect(x: padding, y: 56, width: textWidth, height: 190)
        (translated as NSString).draw(
            with: translatedRect,
            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
            attributes: translatedAttrs,
            context: nil
        )

        // 原文：小字灰色，最多 2 行（双语开关关掉时 original 传空）。
        if !original.isEmpty {
            let originalStyle = NSMutableParagraphStyle()
            originalStyle.alignment = .center
            originalStyle.lineBreakMode = .byTruncatingTail
            let originalAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 26),
                .foregroundColor: UIColor(white: 0.75, alpha: 1),
                .paragraphStyle: originalStyle,
            ]
            let originalRect = CGRect(x: padding, y: 262, width: textWidth, height: 76)
            (original as NSString).draw(
                with: originalRect,
                options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                attributes: originalAttrs,
                context: nil
            )
        }

        return pixelBuffer
    }
}
