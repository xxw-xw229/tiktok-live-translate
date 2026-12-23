import Foundation
import Security

/// 主 App 与 Broadcast Upload Extension 共用的配置。
///
/// 2026-12-24 真机教训：免费签名（siboot/SideStore 这类侧载工具）会
/// 重映射 bundle id 和 App Group，写死的组名和签名后实际开通的组名
/// 对不上，扩展写、主 App 读就断了（共享红点亮、就是没字幕）。
/// 所以组名必须运行时从自己的 entitlements 里读实际值，
/// 主 App 和扩展都走这里，读不到才回退到写死值。
enum SharedConfig {
    /// 工程里写死的组名，只作回退。改这里时两个 .entitlements 也要一起改。
    static let fallbackAppGroupID = "group.com.xiaoxie.tiktoklivetranslate"

    /// 实际生效的 App Group：优先读 entitlements 里签名后真实开通的组名。
    static let appGroupID: String = resolveAppGroupID()

    /// 组名来源，诊断行显示用：一眼看出是读到的还是回退的。
    static let appGroupSource: String = {
        entitlementAppGroups().isEmpty ? "写死回退" : "签名实际值"
    }()

    private static func resolveAppGroupID() -> String {
        let groups = entitlementAppGroups()
        if let first = groups.first, !first.isEmpty {
            return first
        }
        // 读不到 entitlements 时，再试几个常见重映射形态，
        // 哪个能拿到共享容器就用哪个，最后才回退写死值。
        var candidates = [fallbackAppGroupID]
        if let bundleID = Bundle.main.bundleIdentifier {
            candidates.append("group.\(bundleID)")
            candidates.append("group.\(bundleID.lowercased())")
        }
        for candidate in candidates {
            if FileManager.default.containerURL(
                forSecurityApplicationGroupIdentifier: candidate
            ) != nil {
                return candidate
            }
        }
        return fallbackAppGroupID
    }

    /// 读自己签名里 com.apple.security.application-groups 的实际值。
    private static func entitlementAppGroups() -> [String] {
        guard let task = SecTaskCreateFromSelf(nil) else { return [] }
        var error: Unmanaged<CFError>?
        guard let value = SecTaskCopyValueForEntitlement(
            task,
            "com.apple.security.application-groups" as CFString,
            &error
        ) else { return [] }
        return value as? [String] ?? []
    }

    /// Broadcast 扩展的 bundle id：运行时从主 App 自己的 id 推导。
    /// 签名重映射后主 App id 变了，扩展 id 跟着变（后缀不变），
    /// 写死原 id 会导致共享弹窗默认选的不是「直播翻译」。
    /// 注意：只在主 App 里调用；扩展里 Bundle.main 是扩展自己。
    static var broadcastExtensionBundleID: String {
        let mainID = Bundle.main.bundleIdentifier ?? "com.xiaoxie.TikTokLiveTranslate"
        if mainID.hasSuffix(".BroadcastExtension") {
            return mainID
        }
        return mainID + ".BroadcastExtension"
    }

    /// 扩展把系统声音写进这个共享环形缓冲文件，主 App 从里面读。
    static let audioRingFileName = "audio-ring.bin"

    /// 环形缓冲采样率：扩展统一转成 16kHz 单声道 Int16，够语音识别用，体积小。
    static let sampleRate: Double = 16_000

    /// 环形缓冲容量（采样点数）：16kHz * 30 秒 = 480000 点，约 0.96MB。
    static let ringCapacitySamples = 480_000

    /// UserDefaults（App Group）里存状态的键。
    static let subtitleOriginalKey = "subtitle.original"
    static let subtitleTranslatedKey = "subtitle.translated"
    static let subtitleUpdatedAtKey = "subtitle.updatedAt"
    static let broadcastRunningKey = "broadcast.running"
    static let broadcastHeartbeatKey = "broadcast.heartbeat"
    /// 扩展最近一次音频电平（0~1）和写入时间，诊断用。
    static let broadcastLevelKey = "broadcast.level"
    static let broadcastAudioAtKey = "broadcast.audioAt"
    static let sourceLanguageKey = "settings.sourceLanguage"

    /// Darwin 通知名：扩展写了新状态后发这个通知，主 App 收到就刷新。
    static let subtitleChangedNotification = "com.xiaoxie.tiktoklivetranslate.subtitleChanged"
    static let broadcastStateNotification = "com.xiaoxie.tiktoklivetranslate.broadcastState"

    static var sharedDefaults: UserDefaults? {
        UserDefaults(suiteName: appGroupID)
    }

    static var sharedContainerURL: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID)
    }

    static var audioRingURL: URL? {
        sharedContainerURL?.appendingPathComponent(audioRingFileName)
    }

    /// 诊断一行：组名 + 来源 + 容器是否拿到。真机出问题时先看这行。
    static var diagnosticText: String {
        let container = sharedContainerURL == nil ? "容器拿不到" : "容器正常"
        return "共享组 \(appGroupID)（\(appGroupSource)，\(container)）"
    }
}

/// 支持识别的源语言。主播说什么语言，就在主 App 里选什么语言。
struct SourceLanguage: Identifiable, Hashable {
    let id: String          // Speech 识别用的 locale，如 en-US
    let displayName: String // 中文名
    let translationCode: String // Translation 框架用的语言码，如 en

    static let all: [SourceLanguage] = [
        SourceLanguage(id: "en-US", displayName: "英文", translationCode: "en"),
        SourceLanguage(id: "ja-JP", displayName: "日文", translationCode: "ja"),
        SourceLanguage(id: "ko-KR", displayName: "韩文", translationCode: "ko"),
        SourceLanguage(id: "es-ES", displayName: "西班牙文", translationCode: "es"),
        SourceLanguage(id: "th-TH", displayName: "泰文", translationCode: "th"),
        SourceLanguage(id: "vi-VN", displayName: "越南文", translationCode: "vi"),
        SourceLanguage(id: "fr-FR", displayName: "法文", translationCode: "fr"),
        SourceLanguage(id: "de-DE", displayName: "德文", translationCode: "de"),
    ]

    static let fallback = all[0]

    static func by(id: String?) -> SourceLanguage {
        all.first(where: { $0.id == id }) ?? fallback
    }
}
