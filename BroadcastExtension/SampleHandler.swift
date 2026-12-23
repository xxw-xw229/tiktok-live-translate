import AVFoundation
import CoreMedia
import ReplayKit

/// Broadcast Upload Extension 入口。
///
/// 职责只有一件：把系统声音（.audioApp，也就是 TikTok 直播的声音）
/// 转成 16kHz 单声道 Int16，写进 App Group 共享环形缓冲。
///
/// 为什么不在这里做识别和翻译：Broadcast 扩展内存上限约 50MB，
/// Speech 识别模型一加载就可能被系统杀掉。识别+翻译放在主 App，
/// 主 App 靠画中画字幕窗保持运行。画面帧和麦克风帧直接丢弃，
/// 既省内存，也不会录到小谢自己的声音。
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
        timer.schedule(deadline: .now() + 2, repeating: 2)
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
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer,
                                      with sampleBufferType: RPSampleBufferType) {
        // 只要 App 声音（TikTok 直播声）。画面和麦克风一律丢。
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
