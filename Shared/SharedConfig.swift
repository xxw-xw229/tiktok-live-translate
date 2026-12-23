import Foundation

/// 主 App 与 Broadcast Upload Extension 共用的配置。
/// 注意：App Group ID 必须与两个 target 的 entitlements 文件里写的一致，
/// 也必须在签名时真实开通，否则共享容器拿不到，字幕通道会断。
enum SharedConfig {
    /// App Group 标识。改这里时，两个 .entitlements 文件也要一起改。
    static let appGroupID = "group.com.xiaoxie.tiktoklivetranslate"

    /// 扩展把系统声音写进这个共享环形缓冲文件，主 App 从里面读。
    static let audioRingFileName = "audio-ring.bin"

    /// 环形缓冲采样率：扩展统一转成 16kHz 单声道 Int16，够语音识别用，体积小。
    static let sampleRate: Double = 16_000

    /// 环形缓冲容量（采样点数）：16kHz * 30 秒 = 480000 点，约 0.96MB。
    static let ringCapacitySamples = 480_000

    /// UserDefaults（App Group）里存最新字幕的键。
    static let subtitleOriginalKey = "subtitle.original"
    static let subtitleTranslatedKey = "subtitle.translated"
    static let subtitleUpdatedAtKey = "subtitle.updatedAt"
    static let broadcastRunningKey = "broadcast.running"
    static let broadcastHeartbeatKey = "broadcast.heartbeat"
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
