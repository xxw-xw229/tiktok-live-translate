import AVFoundation
import AVKit
import CoreMedia
import UIKit

/// 画中画字幕窗：验收标准的核心。
/// 打开翻译软件开始后切到 TikTok，这个小窗飘在 TikTok 画面上出中文，
/// 能拖动、能缩放、点一下能回主 App。
///
/// 实现方式：AVPictureInPictureController + AVSampleBufferDisplayLayer，
/// 把字幕文字画成一帧帧图片喂进去。不是播视频文件，是实时渲染字幕帧。
@MainActor
final class SubtitlePictureInPicture: NSObject, ObservableObject {
    @Published private(set) var isActive = false

    private let displayLayer = AVSampleBufferDisplayLayer()
    private var pipController: AVPictureInPictureController?
    private var heartbeatTimer: Timer?
    private var currentOriginal = ""
    private var currentTranslated = "字幕准备中…"
    private var frameIndex: Int64 = 0

    /// 字幕帧尺寸：宽屏小窗，16:9。
    private let frameSize = CGSize(width: 640, height: 360)

    override init() {
        super.init()
        displayLayer.videoGravity = .resizeAspect
        // 必须给 displayLayer 一个 timebase，画中画才认它在“播放”。
        var timebase: CMTimebase?
        CMTimebaseCreateWithSourceClock(
            allocator: kCFAllocatorDefault,
            sourceClock: CMClockGetHostTimeClock(),
            timebaseOut: &timebase
        )
        if let timebase {
            CMTimebaseSetTime(timebase, time: .zero)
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
    }

    func layout(in view: UIView) {
        displayLayer.frame = view.bounds
    }

    var isSupported: Bool {
        AVPictureInPictureController.isPictureInPictureSupported()
    }

    func start() {
        guard isSupported else { return }
        if pipController == nil {
            let source = AVPictureInPictureController.ContentSource(
                sampleBufferDisplayLayer: displayLayer,
                playbackDelegate: self
            )
            let controller = AVPictureInPictureController(contentSource: source)
            controller.delegate = self
            // 切到 TikTok 时自动进画中画，不用小谢再点。
            controller.canStartPictureInPictureAutomaticallyFromInline = true
            pipController = controller
        }
        enqueueFrame()
        startHeartbeat()
        pipController?.startPictureInPicture()
    }

    func stop() {
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil
        pipController?.stopPictureInPicture()
    }

    /// 新字幕到了就立刻刷一帧。
    func update(original: String, translated: String) {
        currentOriginal = original
        currentTranslated = translated
        enqueueFrame()
    }

    /// 每秒补一帧，防止系统觉得“视频停了”把画中画收掉。
    private func startHeartbeat() {
        heartbeatTimer?.invalidate()
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.enqueueFrame() }
        }
        RunLoop.main.add(timer, forMode: .common)
        heartbeatTimer = timer
    }

    private func enqueueFrame() {
        guard let pixelBuffer = SubtitleRenderer.render(
            original: currentOriginal,
            translated: currentTranslated,
            size: frameSize
        ) else { return }

        var formatDescription: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescriptionOut: &formatDescription
        )
        guard let formatDescription else { return }

        frameIndex += 1
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 1),
            presentationTimeStamp: CMTime(value: frameIndex, timescale: 1),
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
        Task { @MainActor in self.isActive = true }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        Task { @MainActor in self.isActive = false }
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

/// 把字幕画成一帧图片：深色底、大号中文、下面小字原文。
enum SubtitleRenderer {
    static func render(original: String, translated: String, size: CGSize) -> CVPixelBuffer? {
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

        // 中文译文：大字，最多 3 行。
        let translatedStyle = NSMutableParagraphStyle()
        translatedStyle.alignment = .center
        translatedStyle.lineBreakMode = .byTruncatingTail
        let translatedAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: 44, weight: .semibold),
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

        // 原文：小字灰色，最多 2 行。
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
