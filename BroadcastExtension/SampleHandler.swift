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
    private var lastHeartbeat = Date.distantPast

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        ring = AudioRingBuffer()
        setBroadcastRunning(true)
    }

    override func broadcastPaused() {
        setBroadcastRunning(false)
    }

    override func broadcastResumed() {
        setBroadcastRunning(true)
    }

    override func broadcastFinished() {
        setBroadcastRunning(false)
        ring = nil
        converter = nil
        converterInputFormat = nil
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
        heartbeatIfNeeded()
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
        postDarwinNotification(SharedConfig.broadcastStateNotification)
    }

    /// 每 2 秒写一次心跳，主 App 靠它判断扩展是不是还活着。
    private func heartbeatIfNeeded() {
        let now = Date()
        guard now.timeIntervalSince(lastHeartbeat) >= 2 else { return }
        lastHeartbeat = now
        SharedConfig.sharedDefaults?.set(
            now.timeIntervalSince1970,
            forKey: SharedConfig.broadcastHeartbeatKey
        )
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
