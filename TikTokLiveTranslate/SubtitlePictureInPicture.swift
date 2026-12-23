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
    /// 字幕窗角落显示的语言标签，如「自动→中文」「已锁定英文→中文」。
    var languageLabel: String = "自动→中文" {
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
    /// 屏幕文字翻译（评论/标题），最新在前最多 3 条，显示在下区小字。
    private var currentScreenLines: [String] = []
    private var startRetryCount = 0
    /// 是否有一次启动请求还没成功（失败后靠它继续重试，
    /// 不再靠 stateText 前缀判断——delegate 失败回调会覆盖 stateText）。
    private var pendingStart = false
    private var retryTask: Task<Void, Never>?
    private var possibleObservation: NSKeyValueObservation?
    /// 最近一次启动失败的错误原文（domain+code），诊断行显示。
    private var lastStartError = ""
    /// 音频会话诊断：类别 + 激活是否成功，诊断行显示。
    @Published private(set) var audioSessionText = "音频会话未激活"
    /// 帧时间戳必须单调递增，记上一个防系统判不可播放。
    private var lastFramePTS = CMTime.invalid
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
        displayLayer.backgroundColor = UIColor(red: 0.06, green: 0.07, blue: 0.10, alpha: 1).cgColor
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
            // makeUIView 时 view 尺寸常为零，零尺寸源层会让
            // isPictureInPicturePossible 一直为 false、启动直接失败。
            displayLayer.frame = view.bounds.isEmpty
                ? CGRect(x: 0, y: 0, width: 160, height: 90)
                : view.bounds
            view.layer.addSublayer(displayLayer)
        }
        prepareController()
        enqueueFrame()
    }

    func layout(in view: UIView) {
        guard !view.bounds.isEmpty else { return }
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
        // possible 一变 true（源层可见、帧就绪、别的画中画让位），
        // 有待启动请求就立刻启动，不用干等重试定时器。
        possibleObservation = controller.observe(
            \.isPictureInPicturePossible, options: [.new]
        ) { [weak self] _, change in
            guard change.newValue == true else { return }
            Task { @MainActor in
                guard let self, self.pendingStart, !self.isActive else { return }
                self.attemptStart()
            }
        }
    }

    /// 诊断：系统现在允不允许启动（源层可见+有帧+没被别的画中画占位）。
    var possibleText: String {
        guard let pipController else { return "画中画控制器未建" }
        return pipController.isPictureInPicturePossible
            ? "系统允许启动"
            : "系统暂不允许启动（源窗没露出来，或 TikTok 小窗占着位）"
    }

    /// 启动字幕窗。顺序很关键（1.1 真机失败教训）：
    /// 共享后必须在前台先把字幕窗启动占位，再跳 TikTok；
    /// 切后台后再手动 start 会被系统拒（scene 不是前台活跃，
    /// AVKitErrorDomain -1001），后台只能靠 canStartAutomatically。
    /// TikTok 自己的小窗飘着时系统只有一个画中画位，我们启动必失败，
    /// 所以失败要隔 1 秒重试并明示关掉 TikTok 小窗。
    func start() {
        guard isSupported else {
            stateText = "这台手机不支持画中画字幕窗"
            return
        }
        pendingStart = true
        startRetryCount = 0
        lastStartError = ""
        startHeartbeat()
        if isActive {
            pendingStart = false
            stateText = "字幕窗已飘出"
            return
        }
        attemptStart()
    }

    /// 真正尝试启动一次：音频会话激活、喂几帧静态帧、查 possible
    /// 和前台状态，都满足才 start；不满足隔 1 秒重试（最多约 20 次，
    /// 覆盖关 TikTok 小窗、共享弹窗刚关 scene 还没活跃等情况）。
    private func attemptStart() {
        guard pendingStart, !isActive else { return }
        activateAudioSession()
        prepareController()
        // 先喂几帧，系统确认源层在“播放”才肯启动。
        enqueueFrame()
        enqueueFrame()
        enqueueFrame()

        let foreground = UIApplication.shared.applicationState == .active
        let possible = pipController?.isPictureInPicturePossible ?? false
        guard foreground, possible else {
            let reason = !foreground
                ? "软件不在前台"
                : "系统暂不允许（TikTok 小窗可能占着位，关掉它）"
            stateText = "字幕窗启动中…（\(reason)）\(lastStartError.isEmpty ? "" : " 上次失败：\(lastStartError)")"
            scheduleStartRetry()
            return
        }
        stateText = "字幕窗启动中…"
        pipController?.startPictureInPicture()
        scheduleStartRetry()
    }

    /// 1 秒后还没飘出来就重试。判断只看 pendingStart/isActive，
    /// 不看 stateText（delegate 失败回调会覆盖它，1.1 就是这样失效的）。
    private func scheduleStartRetry() {
        retryTask?.cancel()
        retryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard let self, self.pendingStart, !self.isActive,
                  !Task.isCancelled else { return }
            if self.startRetryCount < 20 {
                self.startRetryCount += 1
                self.attemptStart()
            } else {
                self.pendingStart = false
                self.stateText = "字幕窗没飘出来\(self.lastStartError.isEmpty ? "" : "（\(self.lastStartError)）")：关掉 TikTok 的小窗，点「飘出字幕窗」再试；还不行检查设置里画中画开关"
            }
        }
    }

    func stop() {
        pendingStart = false
        retryTask?.cancel()
        retryTask = nil
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil
        pipController?.stopPictureInPicture()
        if !isActive {
            stateText = "字幕窗未启动"
        }
    }

    private func activateAudioSession() {
        let session = AVAudioSession.sharedInstance()
        do {
            // 画中画要求 playback 类别且已激活；mixWithOthers 保证
            // 不打断 TikTok 声音。激活结果记进诊断，失败一眼能看到。
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
            audioSessionText = "音频会话 playback 已激活"
        } catch {
            let nsError = error as NSError
            audioSessionText = "音频会话激活失败（\(nsError.domain) \(nsError.code)）"
        }
    }

    /// 新字幕到了就立刻刷一帧。
    func update(original: String, translated: String) {
        currentOriginal = original
        currentTranslated = translated.isEmpty ? "正在听…" : translated
        enqueueFrame()
    }

    /// 屏幕文字翻译更新（评论/标题），显示在字幕窗下区小字。
    func updateScreen(lines: [String]) {
        let trimmed = Array(lines.prefix(3))
        guard trimmed != currentScreenLines else { return }
        currentScreenLines = trimmed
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
        let key = ([
            currentOriginal,
            currentTranslated,
            fontSize.rawValue,
            bilingual ? "双语" : "纯中文",
            languageLabel,
        ] + currentScreenLines).joined(separator: "|")
        let pixelBuffer: CVPixelBuffer
        if key == cachedFrameKey, let cachedPixelBuffer {
            pixelBuffer = cachedPixelBuffer
        } else {
            guard let rendered = SubtitleRenderer.render(
                original: bilingual ? currentOriginal : "",
                translated: currentTranslated,
                screenLines: currentScreenLines,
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

        // 时间戳用主机时钟，和 timebase 同源对齐；且必须单调递增，
        // 同一时刻连喂几帧时间戳相同会被系统判不可播放。
        var pts = CMClockGetTime(CMClockGetHostTimeClock())
        if lastFramePTS.isValid, CMTimeCompare(pts, lastFramePTS) <= 0 {
            pts = CMTimeAdd(lastFramePTS, CMTime(value: 1, timescale: 30))
        }
        lastFramePTS = pts
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 1),
            presentationTimeStamp: pts,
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
            // 层进 failed 后不重置喂什么都白喂，flush 并清掉旧帧。
            displayLayer.flush()
            displayLayer.flushAndRemoveImage()
            if let error = displayLayer.error {
                let nsError = error as NSError
                lastStartError = "显示层失败 \(nsError.domain) \(nsError.code)"
            }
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
            self.pendingStart = false
            self.retryTask?.cancel()
            self.stateText = "字幕窗已飘出"
        }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        Task { @MainActor in
            // 被 TikTok 小窗顶掉或手动关掉都要明示，给一键恢复入口。
            let wasActive = self.isActive
            self.isActive = false
            if wasActive {
                self.stateText = "字幕窗被关了（可能被 TikTok 小窗顶掉），点「飘出字幕窗」恢复"
            }
        }
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: Error
    ) {
        let nsError = error as NSError
        let detail = "\(nsError.domain) \(nsError.code)：\(nsError.localizedDescription)"
        Task { @MainActor in
            self.isActive = false
            self.lastStartError = detail
            // 不清 pendingStart：重试链继续（隔 1 秒），
            // 常见原因是 TikTok 小窗占位，关掉后重试就能成。
            self.stateText = "字幕窗启动失败（\(detail)），重试中…关掉 TikTok 小窗试试"
            if self.pendingStart {
                self.scheduleStartRetry()
            }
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

/// 把字幕画成一帧图片：深色底、左上语言标签、上区大号声音中文、
/// 原文小字、下区「屏幕」评论/标题翻译小字（没有时不占地方）。
enum SubtitleRenderer {
    static func render(
        original: String,
        translated: String,
        screenLines: [String],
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

        // 背景：深灰层次渐变（不是纯黑），飘在 TikTok 上不刺眼；
        // 顶部一条极细高光，像一块高级玻璃屏。
        let bgColors = [
            UIColor(red: 0.085, green: 0.10, blue: 0.14, alpha: 0.95).cgColor,
            UIColor(red: 0.04, green: 0.05, blue: 0.075, alpha: 0.95).cgColor,
        ] as CFArray
        if let gradient = CGGradient(
            colorsSpace: CGColorSpaceCreateDeviceRGB(),
            colors: bgColors,
            locations: [0, 1]
        ) {
            context.drawLinearGradient(
                gradient,
                start: .zero,
                end: CGPoint(x: 0, y: size.height),
                options: []
            )
        } else {
            UIColor(red: 0.06, green: 0.07, blue: 0.10, alpha: 0.95).setFill()
            UIBezierPath(rect: CGRect(origin: .zero, size: size)).fill()
        }
        UIColor(white: 1, alpha: 0.14).setFill()
        UIBezierPath(rect: CGRect(x: 0, y: 0, width: size.width, height: 1.5)).fill()

        let padding: CGFloat = 32
        let textWidth = size.width - padding * 2

        // 左上语言标签胶囊，如「英文→中文」。
        let labelAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: 20, weight: .semibold),
            .foregroundColor: UIColor(white: 0.82, alpha: 1),
        ]
        let labelSize = (languageLabel as NSString).size(withAttributes: labelAttrs)
        let pillRect = CGRect(
            x: padding, y: 18,
            width: labelSize.width + 28, height: labelSize.height + 12
        )
        UIColor(white: 1, alpha: 0.09).setFill()
        UIBezierPath(
            roundedRect: pillRect,
            cornerRadius: pillRect.height / 2
        ).fill()
        UIColor(white: 1, alpha: 0.14).setStroke()
        let pillStroke = UIBezierPath(
            roundedRect: pillRect.insetBy(dx: 0.75, dy: 0.75),
            cornerRadius: pillRect.height / 2
        )
        pillStroke.lineWidth = 1.5
        pillStroke.stroke()
        (languageLabel as NSString).draw(
            at: CGPoint(x: padding + 14, y: 24),
            withAttributes: labelAttrs
        )

        let hasScreen = !screenLines.isEmpty
        // 有屏幕文字时上区压缩，给下区留约 100 高；没有时和原来一样。
        let translatedHeight: CGFloat = hasScreen ? 108 : 190

        // 中文译文：大字，最多 3 行（有屏幕区时最多 2 行）。
        let translatedStyle = NSMutableParagraphStyle()
        translatedStyle.alignment = .center
        translatedStyle.lineSpacing = 6
        translatedStyle.lineBreakMode = .byTruncatingTail
        let translatedAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: fontSize.translatedPointSize, weight: .semibold),
            .foregroundColor: UIColor.white,
            .paragraphStyle: translatedStyle,
        ]
        let translatedRect = CGRect(
            x: padding, y: 60, width: textWidth, height: translatedHeight
        )
        (translated as NSString).draw(
            with: translatedRect,
            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
            attributes: translatedAttrs,
            context: nil
        )

        // 原文：小字灰色（双语开关关掉时 original 传空）。
        if !original.isEmpty {
            let originalStyle = NSMutableParagraphStyle()
            originalStyle.alignment = .center
            originalStyle.lineSpacing = 4
            originalStyle.lineBreakMode = .byTruncatingTail
            let originalAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: hasScreen ? 23 : 26),
                .foregroundColor: UIColor(white: 0.60, alpha: 1),
                .paragraphStyle: originalStyle,
            ]
            let originalRect = CGRect(
                x: padding,
                y: hasScreen ? 176 : 262,
                width: textWidth,
                height: hasScreen ? 56 : 76
            )
            (original as NSString).draw(
                with: originalRect,
                options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                attributes: originalAttrs,
                context: nil
            )
        }

        // 下区：屏幕文字翻译（评论/标题），小字左对齐，带「屏幕」标记，
        // 和声音字幕分开不混。最新在最上面，最多 3 条。
        if hasScreen {
            let dividerY: CGFloat = 240
            UIColor(white: 1, alpha: 0.13).setFill()
            UIBezierPath(
                rect: CGRect(x: padding, y: dividerY, width: textWidth, height: 1)
            ).fill()
            let tagAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 20, weight: .semibold),
                .foregroundColor: UIColor(red: 0.45, green: 0.72, blue: 0.98, alpha: 1),
            ]
            ("屏幕" as NSString).draw(
                at: CGPoint(x: padding, y: dividerY + 8),
                withAttributes: tagAttrs
            )
            let screenStyle = NSMutableParagraphStyle()
            screenStyle.alignment = .left
            screenStyle.lineSpacing = 5
            screenStyle.lineBreakMode = .byTruncatingTail
            let screenAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 24),
                .foregroundColor: UIColor(white: 0.90, alpha: 1),
                .paragraphStyle: screenStyle,
            ]
            let screenText = screenLines.prefix(3).joined(separator: "\n")
            let screenRect = CGRect(
                x: padding + 58,
                y: dividerY + 6,
                width: textWidth - 58,
                height: size.height - dividerY - 14
            )
            (screenText as NSString).draw(
                with: screenRect,
                options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                attributes: screenAttrs,
                context: nil
            )
        }

        return pixelBuffer
    }
}
