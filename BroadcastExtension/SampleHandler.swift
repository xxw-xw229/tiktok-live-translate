import AVFoundation
import CoreGraphics
import CoreMedia
import ImageIO
import ReplayKit
import VideoToolbox

/// Broadcast Upload Extension 入口。
///
/// 职责两件，都是轻活：
/// 1. 把系统声音（.audioApp，也就是 TikTok 直播的声音）转成
///    16kHz 单声道 Int16，写进 App Group 共享环形缓冲（主线）；
/// 2. 每 0.5 秒抽一帧屏幕画面，降分辨率压缩成 JPEG 写进共享容器，
///    主 App 读去 OCR 翻评论/标题（副线，失败不影响声音）。
///
/// 为什么不在这里做识别/翻译/OCR：Broadcast 扩展内存上限约 50MB，
/// 模型一加载就可能被系统杀掉。重活全放主 App，主 App 靠画中画
/// 字幕窗保持运行。麦克风帧直接丢弃，不录小谢自己的声音；
/// 画面帧只在本机识别，下一帧覆盖，不存档、不上传。
final class SampleHandler: RPBroadcastSampleHandler {

    private var ring: AudioRingBuffer?
    private var converter: AVAudioConverter?
    private var converterInputFormat: AVAudioFormat?
    private let targetFormat = AVAudioFormat(
        commonFormat: .pcmFormatInt16,
        sampleRate: SharedConfig.sampleRate,
        channels: 1,
        interleaved: true
    )
    private var lastLevelWrite = Date.distantPast
    /// 上次抽帧时间：画面每 0.5 秒最多抽 1 帧，评论跟得快、扩展不撑爆。
    private var lastFrameCapture = Date.distantPast
    /// 独立心跳定时器：主播不说话、没有音频帧时也要证明扩展还活着。
    /// 原来心跳只挂在音频帧上，静音久了主 App 会误判扩展死了。
    private var heartbeatTimer: DispatchSourceTimer?

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        ring = AudioRingBuffer()
        setBroadcastRunning(true)
        startHeartbeatTimer()
    }

    override func broadcastPaused() {
        stopHeartbeatTimer()
        setBroadcastRunning(false)
    }

    override func broadcastResumed() {
        setBroadcastRunning(true)
        startHeartbeatTimer()
    }

    override func broadcastFinished() {
        stopHeartbeatTimer()
        setBroadcastRunning(false)
        ring = nil
        converter = nil
        converterInputFormat = nil
    }

    /// 每 2 秒写一次心跳，独立于音频帧。
    private func startHeartbeatTimer() {
        stopHeartbeatTimer()
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now(), repeating: 2)
        timer.setEventHandler { [weak self] in
            self?.writeHeartbeat()
        }
        timer.resume()
        heartbeatTimer = timer
    }

    private func stopHeartbeatTimer() {
        heartbeatTimer?.cancel()
        heartbeatTimer = nil
    }

    private func writeHeartbeat() {
        let defaults = SharedConfig.sharedDefaults
        defaults?.set(true, forKey: SharedConfig.broadcastRunningKey)
        defaults?.set(
            Date().timeIntervalSince1970,
            forKey: SharedConfig.broadcastHeartbeatKey
        )
        defaults?.synchronize()
        // 文件心跳给主 App 优先读，绕开跨进程 UserDefaults 缓存；
        // 再发 Darwin 通知，主 App 立刻刷新，不等下一轮轮询。
        SharedConfig.writeBroadcastHeartbeat(running: true)
        postDarwinNotification(SharedConfig.broadcastStateNotification)
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer,
                                      with sampleBufferType: RPSampleBufferType) {
        // 画面帧：每 0.5 秒抽 1 帧给主 App OCR 翻评论（副线，失败不影响声音）。
        if sampleBufferType == .video {
            captureScreenFrameIfNeeded(sampleBuffer)
            return
        }
        // 只要 App 声音（TikTok 直播声）。麦克风一律丢，不录小谢的声音。
        guard sampleBufferType == .audioApp else { return }
        guard let ring, let targetFormat else { return }
        guard let pcmBuffer = makePCMBuffer(from: sampleBuffer) else { return }

        // 采样率/声道对不上时用 AVAudioConverter 转到 16kHz 单声道 Int16。
        let output: AVAudioPCMBuffer
        if pcmBuffer.format == targetFormat {
            output = pcmBuffer
        } else {
            guard let converted = convert(pcmBuffer, to: targetFormat) else { return }
            output = converted
        }

        guard let channel = output.int16ChannelData?[0] else { return }
        let count = Int(output.frameLength)
        guard count > 0 else { return }
        ring.write(UnsafeBufferPointer(start: channel, count: count))
        writeLevelIfNeeded(channel: channel, count: count)
    }

    // MARK: - 屏幕抽帧（副线：给主 App OCR 翻评论/标题）

    /// 每 0.5 秒抽 1 帧：降到宽 900 压缩 JPEG，原子写共享容器 + 时间戳。
    /// 扩展里不做 OCR、不加载模型，处理完立刻释放，守约 50MB 上限；
    /// 任何一步失败直接放弃这一帧，绝不影响音频主线。
    /// 屏幕文字开关关掉时不抽帧省电（默认开，没设置过按开）。
    private func captureScreenFrameIfNeeded(_ sampleBuffer: CMSampleBuffer) {
        let now = Date()
        guard now.timeIntervalSince(lastFrameCapture) >= 0.5 else { return }
        lastFrameCapture = now
        SharedConfig.sharedDefaults?.synchronize()
        guard SharedConfig.screenTextEnabled,
              let url = SharedConfig.screenFrameURL,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer)
        else { return }

        autoreleasepool {
            var cgImage: CGImage?
            let status = VTCreateCGImageFromCVPixelBuffer(
                pixelBuffer, options: nil, imageOut: &cgImage
            )
            guard status == noErr, let cgImage else { return }
            let scaled = Self.scaledImage(cgImage, maxWidth: 900) ?? cgImage
            guard let jpeg = Self.jpegData(from: scaled, quality: 0.65) else { return }
            // 原子写：主 App 读到的永远是完整一帧，不会读到写一半的。
            do {
                try jpeg.write(to: url, options: [.atomic])
            } catch {
                return
            }
            let defaults = SharedConfig.sharedDefaults
            defaults?.set(now.timeIntervalSince1970,
                          forKey: SharedConfig.screenFrameAtKey)
            defaults?.synchronize()
        }
    }

    /// 等比缩到 maxWidth 宽（评论小字要看得清，又不能太大撑扩展内存）。
    private static func scaledImage(_ image: CGImage, maxWidth: Int) -> CGImage? {
        guard image.width > maxWidth, image.width > 0, image.height > 0 else {
            return image
        }
        let scale = Double(maxWidth) / Double(image.width)
        let width = maxWidth
        let height = max(1, Int(Double(image.height) * scale))
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }

    private static func jpegData(from image: CGImage, quality: Double) -> Data? {
        guard let data = CFDataCreateMutable(nil, 0),
              let destination = CGImageDestinationCreateWithData(
                data, "public.jpeg" as CFString, 1, nil
              ) else { return nil }
        let options: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: quality
        ]
        CGImageDestinationAddImage(destination, image, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }

    // MARK: - CMSampleBuffer -> AVAudioPCMBuffer

    private func makePCMBuffer(from sampleBuffer: CMSampleBuffer) -> AVAudioPCMBuffer? {
        guard let formatDescription = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(formatDescription)?.pointee
        else { return nil }

        var mutableASBD = asbd
        guard let format = AVAudioFormat(streamDescription: &mutableASBD) else { return nil }

        let frameCount = AVAudioFrameCount(CMSampleBufferGetNumSamples(sampleBuffer))
        guard frameCount > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount)
        else { return nil }
        buffer.frameLength = frameCount

        let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sampleBuffer,
            at: 0,
            frameCount: Int32(frameCount),
            into: buffer.mutableAudioBufferList
        )
        guard status == noErr else { return nil }
        return buffer
    }

    private func convert(_ input: AVAudioPCMBuffer, to target: AVAudioFormat) -> AVAudioPCMBuffer? {
        if converter == nil || converterInputFormat != input.format {
            converter = AVAudioConverter(from: input.format, to: target)
            converterInputFormat = input.format
        }
        guard let converter else { return nil }

        let ratio = target.sampleRate / input.format.sampleRate
        let capacity = AVAudioFrameCount(Double(input.frameLength) * ratio) + 1024
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else {
            return nil
        }

        var fedInput = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, outStatus in
            if fedInput {
                outStatus.pointee = .noDataNow
                return nil
            }
            fedInput = true
            outStatus.pointee = .haveData
            return input
        }
        guard status != .error, output.frameLength > 0 else { return nil }
        return output
    }

    // MARK: - 状态同步给主 App

    private func setBroadcastRunning(_ running: Bool) {
        let defaults = SharedConfig.sharedDefaults
        defaults?.set(running, forKey: SharedConfig.broadcastRunningKey)
        defaults?.set(Date().timeIntervalSince1970, forKey: SharedConfig.broadcastHeartbeatKey)
        defaults?.synchronize()
        SharedConfig.writeBroadcastHeartbeat(running: running)
        postDarwinNotification(SharedConfig.broadcastStateNotification)
    }

    /// 每秒把音频电平写给主 App 做诊断：扩展到底听没听到声音，
    /// 和主 App 读没读到分开看，一眼定位断在哪一段。
    private func writeLevelIfNeeded(channel: UnsafePointer<Int16>, count: Int) {
        let now = Date()
        guard now.timeIntervalSince(lastLevelWrite) >= 1 else { return }
        lastLevelWrite = now
        var sum = 0.0
        for index in 0..<count {
            let value = Double(channel[index]) / 32768.0
            sum += value * value
        }
        let level = min(1.0, (sum / Double(count)).squareRoot() * 3)
        let defaults = SharedConfig.sharedDefaults
        defaults?.set(level, forKey: SharedConfig.broadcastLevelKey)
        if level > 0.01 {
            defaults?.set(now.timeIntervalSince1970, forKey: SharedConfig.broadcastAudioAtKey)
        }
        defaults?.synchronize()
    }

    private func postDarwinNotification(_ name: String) {
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFNotificationName(name as CFString),
            nil,
            nil,
            true
        )
    }
}
