import Foundation

/// 主 App 与 Broadcast Upload Extension 共用的配置。
///
/// 2026-12-24 真机教训：免费签名（siboot/SideStore 这类侧载工具）会
/// 重映射 bundle id 和 App Group，写死的组名和签名后实际开通的组名
/// 对不上，扩展写、主 App 读就断了（共享红点亮、就是没字幕）。
/// iOS 上没有读取自己 entitlements 的公开接口（那是 macOS 才有的），
/// 所以改成运行时探测：按候选顺序逐个问系统要共享容器，
/// 还要在容器里真写一个小测试文件验证可写，第一个能用的就是实际组名。
/// 主 App 和扩展都走这里同一套逻辑。
enum SharedConfig {
    /// 工程里写死的组名，只作候选之一和最后回退。
    /// 改这里时两个 .entitlements 也要一起改。
    static let fallbackAppGroupID = "group.com.xiaoxie.tiktoklivetranslate"

    /// 工程里写死的主 App bundle id，推导候选组名用。
    private static let originalMainBundleID = "com.xiaoxie.TikTokLiveTranslate"

    /// 探测结果只算一次：组名 + 来源说明（诊断行显示）。
    private static let resolution: (id: String, source: String) = resolveAppGroupID()

    /// 实际生效的 App Group：探测命中的第一个可用组名。
    static let appGroupID: String = resolution.id

    /// 组名来源，诊断行显示用：一眼看出命中第几个候选还是回退写死。
    static let appGroupSource: String = resolution.source

    /// 从当前进程的 bundle id 推导主 App 的 bundle id。
    /// 主 App 里就是它自己；扩展里去掉中间的 BroadcastExtension 一段。
    /// 这样两边推导出的主 id 相同，后面的共同候选顺序也完全一致，
    /// 不会主 App 选一个组、扩展选另一个组。
    private static func derivedMainBundleID() -> String {
        guard let current = Bundle.main.bundleIdentifier, !current.isEmpty else {
            return originalMainBundleID
        }
        var parts = current.split(separator: ".").map(String.init)
        if let index = parts.firstIndex(of: "BroadcastExtension") {
            parts.remove(at: index)
        }
        let main = parts.joined(separator: ".")
        return main.isEmpty ? originalMainBundleID : main
    }

    /// 候选组名清单（去重、保序）。除最后一条外全部只用两边都能
    /// 推导出的共同值（写死组名、主 App id、扩展 id、可能的团队编号），
    /// 保证两边按同一顺序探测、选到同一个组。
    private static func candidateAppGroupIDs() -> [String] {
        let mainID = derivedMainBundleID()
        let extensionID = mainID + ".BroadcastExtension"
        var candidates: [String] = []

        // 侧载工具若在 Info.plist 里注入了实际组名清单（ALTAppGroups），
        // 那是最权威的，放最前面。没注入则跳过。
        if let injected = Bundle.main.object(forInfoDictionaryKey: "ALTAppGroups") as? [String] {
            candidates.append(contentsOf: injected)
        }

        // 1. 工程写死的原组名（没被重映射时就是它）。
        candidates.append(fallbackAppGroupID)
        // 2. group.<主 App bundle id>：AltStore/SideStore 类工具
        //    常见的重映射形态。
        candidates.append("group.\(mainID)")
        candidates.append("group.\(mainID.lowercased())")
        // 3. group.<扩展 bundle id>。
        candidates.append("group.\(extensionID)")
        candidates.append("group.\(extensionID.lowercased())")
        // 4. group.<原主 App bundle id>（大小写形态）。
        candidates.append("group.\(originalMainBundleID)")

        // 5. 主 id 末段若是侧载工具追加的团队编号（10 位字母数字），
        //    再试带团队编号的几种拼法，以及去掉团队编号的形态。
        let parts = mainID.split(separator: ".").map(String.init)
        if let last = parts.last, parts.count > 1,
           last.count == 10, last.allSatisfy({ $0.isLetter || $0.isNumber }) {
            let team = last
            let baseMainID = parts.dropLast().joined(separator: ".")
            candidates.append("\(fallbackAppGroupID).\(team)")
            candidates.append("group.\(team).com.xiaoxie.tiktoklivetranslate")
            candidates.append("group.\(baseMainID)")
            candidates.append("group.\(baseMainID.lowercased())")
            candidates.append("group.\(baseMainID).\(team)")
        }

        // 6. 最后兜底：group.<当前进程 bundle id>。两边这一条不同，
        //    但若实际组名真是这个形态，另一边在上面的共同候选里
        //    （group.<主 id> 或 group.<扩展 id>）会先命中同一个组名。
        if let current = Bundle.main.bundleIdentifier, !current.isEmpty {
            candidates.append("group.\(current)")
            candidates.append("group.\(current.lowercased())")
        }

        var seen = Set<String>()
        return candidates.filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    /// 验证某个组名真的可用：系统能给出共享容器，且容器里能真写文件。
    /// 只问容器不够——没开通的组也可能返回路径但写不进去。
    /// 测试文件用进程号加随机串命名，写完即删，不碰音频环文件。
    private static func isUsableAppGroup(_ groupID: String) -> Bool {
        let fileManager = FileManager.default
        guard let container = fileManager.containerURL(
            forSecurityApplicationGroupIdentifier: groupID
        ) else {
            return false
        }
        do {
            try fileManager.createDirectory(
                at: container,
                withIntermediateDirectories: true,
                attributes: nil
            )
        } catch {
            return false
        }
        let probeName = ".appgroup-probe-\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString)"
        let probeURL = container.appendingPathComponent(probeName)
        let payload = Data("ok".utf8)
        guard fileManager.createFile(atPath: probeURL.path, contents: payload, attributes: nil) else {
            return false
        }
        let readBack = try? Data(contentsOf: probeURL)
        try? fileManager.removeItem(at: probeURL)
        return readBack == payload
    }

    private static func resolveAppGroupID() -> (id: String, source: String) {
        let candidates = candidateAppGroupIDs()
        for (index, candidate) in candidates.enumerated() {
            if isUsableAppGroup(candidate) {
                return (candidate, "探测命中候选\(index + 1)/\(candidates.count)")
            }
        }
        return (fallbackAppGroupID, "回退写死，候选\(candidates.count)个全未命中")
    }

    /// Broadcast 扩展的 bundle id：运行时从主 App 自己的 id 推导。
    /// 签名重映射后主 App id 变了，扩展 id 跟着变（后缀不变），
    /// 写死原 id 会导致共享弹窗默认选的不是「小蟹专属」。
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
    /// 屏幕文字翻译开关（默认开）：主 App 写，扩展读，关了扩展就不抽帧省电。
    /// 键不存在时按开处理（小谢要求全自动不用手动，不要默认关）。
    static let screenTextEnabledKey = "settings.screenTextEnabled"
    /// 扩展最近一帧屏幕画面的写入时间（timeIntervalSince1970），主 App 轮询。
    static let screenFrameAtKey = "screen.frameAt"

    /// 扩展抽的屏幕帧文件名：降分辨率压缩 JPEG，原子写，主 App 读来做 OCR。
    /// 画面只在本机流转识别，不存档、不上传，下一帧直接覆盖。
    static let screenFrameFileName = "screen-frame.jpg"

    static var screenFrameURL: URL? {
        sharedContainerURL?.appendingPathComponent(screenFrameFileName)
    }

    /// 屏幕文字翻译是否开启：没设置过默认开。
    static var screenTextEnabled: Bool {
        sharedDefaults?.object(forKey: screenTextEnabledKey) as? Bool ?? true
    }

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

    /// 共享心跳文件：扩展每 2 秒原子写「运行标记 + 时间戳」。
    /// 跨进程 UserDefaults 有缓存、主 App 可能长时间读到旧值
    /// （真机：共享已开始却显示还没开始），文件没有这层缓存，
    /// 主 App 优先读文件、UserDefaults 只作兜底。
    static let broadcastHeartbeatFileName = "broadcast-heartbeat.txt"

    static var broadcastHeartbeatURL: URL? {
        sharedContainerURL?.appendingPathComponent(broadcastHeartbeatFileName)
    }

    static func writeBroadcastHeartbeat(running: Bool) {
        guard let url = broadcastHeartbeatURL else { return }
        let text = "\(running ? 1 : 0) \(Date().timeIntervalSince1970)"
        try? text.write(to: url, atomically: true, encoding: .utf8)
    }

    static func readBroadcastHeartbeat() -> (running: Bool, timestamp: Double)? {
        guard let url = broadcastHeartbeatURL,
              let text = try? String(contentsOf: url, encoding: .utf8)
        else { return nil }
        let parts = text.split(separator: " ")
        guard parts.count == 2, let timestamp = Double(parts[1]) else { return nil }
        return (parts[0] == "1", timestamp)
    }

    /// 诊断一行：组名 + 来源 + 容器是否拿到。真机出问题时先看这行。
    static var diagnosticText: String {
        let container = sharedContainerURL == nil ? "容器拿不到" : "容器正常"
        return "共享组 \(appGroupID)（\(appGroupSource)，\(container)）"
    }
}

/// 支持识别的源语言。默认自动识别锁定，手动选只是兜底。
struct SourceLanguage: Identifiable, Hashable {
    let id: String          // Speech 识别用的 locale，如 en-US
    let displayName: String // 中文名
    let translationCode: String // Translation 框架用的语言码，如 en

    static let all: [SourceLanguage] = [
        SourceLanguage(id: "en-US", displayName: "英文", translationCode: "en"),
        SourceLanguage(id: "ja-JP", displayName: "日文", translationCode: "ja"),
        SourceLanguage(id: "ko-KR", displayName: "韩文", translationCode: "ko"),
        SourceLanguage(id: "th-TH", displayName: "泰文", translationCode: "th"),
        SourceLanguage(id: "vi-VN", displayName: "越南文", translationCode: "vi"),
        SourceLanguage(id: "id-ID", displayName: "印度尼西亚文", translationCode: "id"),
        SourceLanguage(id: "ms-MY", displayName: "马来文", translationCode: "ms"),
        SourceLanguage(id: "es-ES", displayName: "西班牙文", translationCode: "es"),
        SourceLanguage(id: "fr-FR", displayName: "法文", translationCode: "fr"),
        SourceLanguage(id: "de-DE", displayName: "德文", translationCode: "de"),
        SourceLanguage(id: "pt-BR", displayName: "葡萄牙文", translationCode: "pt"),
        SourceLanguage(id: "ru-RU", displayName: "俄文", translationCode: "ru"),
        SourceLanguage(id: "ar-SA", displayName: "阿拉伯文", translationCode: "ar"),
        SourceLanguage(id: "hi-IN", displayName: "印地文", translationCode: "hi"),
        SourceLanguage(id: "my-MM", displayName: "缅甸文", translationCode: "my"),
        SourceLanguage(id: "km-KH", displayName: "高棉文", translationCode: "km"),
        SourceLanguage(id: "lo-LA", displayName: "老挝文", translationCode: "lo"),
        SourceLanguage(id: "it-IT", displayName: "意大利文", translationCode: "it"),
        SourceLanguage(id: "nl-NL", displayName: "荷兰文", translationCode: "nl"),
        SourceLanguage(id: "tr-TR", displayName: "土耳其文", translationCode: "tr"),
        SourceLanguage(id: "pl-PL", displayName: "波兰文", translationCode: "pl"),
        SourceLanguage(id: "uk-UA", displayName: "乌克兰文", translationCode: "uk"),
        SourceLanguage(id: "sv-SE", displayName: "瑞典文", translationCode: "sv"),
        SourceLanguage(id: "nb-NO", displayName: "挪威文", translationCode: "nb"),
        SourceLanguage(id: "da-DK", displayName: "丹麦文", translationCode: "da"),
        SourceLanguage(id: "fi-FI", displayName: "芬兰文", translationCode: "fi"),
        SourceLanguage(id: "cs-CZ", displayName: "捷克文", translationCode: "cs"),
        SourceLanguage(id: "el-GR", displayName: "希腊文", translationCode: "el"),
        SourceLanguage(id: "he-IL", displayName: "希伯来文", translationCode: "he"),
        SourceLanguage(id: "fa-IR", displayName: "波斯文", translationCode: "fa"),
        SourceLanguage(id: "ur-PK", displayName: "乌尔都文", translationCode: "ur"),
        SourceLanguage(id: "bn-IN", displayName: "孟加拉文", translationCode: "bn"),
        SourceLanguage(id: "ta-IN", displayName: "泰米尔文", translationCode: "ta"),
    ]

    static let fallback = all[0]

    /// 自动识别第一梯队：开播先英/日/韩/西四路并行探测，
    /// 比出字量和置信度，赢家锁定单路跑（省电不卡）。
    static let probePrimary: [SourceLanguage] = ["en-US", "ja-JP", "ko-KR", "es-ES"].map { by(id: $0) }
    /// 第二梯队：东南亚优先，探泰/越/印尼/马来。
    static let probeSecondary: [SourceLanguage] = ["th-TH", "vi-VN", "id-ID", "ms-MY"].map { by(id: $0) }
    /// 第三梯队：法/德/葡/俄/阿/印地/缅/高棉/老挝。
    /// 不是所有语言苹果识别都支持，不支持的路运行时跳过（见引擎）。
    static let probeTertiary: [SourceLanguage] = ["fr-FR", "de-DE", "pt-BR",
                                                  "ru-RU", "ar-SA", "hi-IN", "my-MM",
                                                  "km-KH", "lo-LA"].map { by(id: $0) }
    /// 第四梯队：意/荷/土/波兰/乌克兰/瑞典/挪威/丹麦。
    /// 新增语言只放后段，不拖慢英文和东南亚锁定。
    static let probeQuaternary: [SourceLanguage] = ["it-IT", "nl-NL", "tr-TR",
                                                    "pl-PL", "uk-UA", "sv-SE",
                                                    "nb-NO", "da-DK"].map { by(id: $0) }
    /// 第五梯队：芬兰/捷克/希腊/希伯来/波斯/乌尔都/孟加拉/泰米尔。
    /// 苹果识别或翻译不支持的路运行时优雅跳过，不崩溃。
    static let probeQuinary: [SourceLanguage] = ["fi-FI", "cs-CZ", "el-GR",
                                                 "he-IL", "fa-IR", "ur-PK",
                                                 "bn-IN", "ta-IN"].map { by(id: $0) }

    /// 探测梯队总数（0...4）。
    static let probeTierCount = 5

    /// 按梯队序号取探测语言：0 第一、1 第二、2 第三、3 第四、4 第五。
    static func probeTier(_ tier: Int) -> [SourceLanguage] {
        switch tier {
        case 0: return probePrimary
        case 1: return probeSecondary
        case 2: return probeTertiary
        case 3: return probeQuaternary
        default: return probeQuinary
        }
    }

    /// 探测评分权重：日/韩/泰一句话字数天然比英文少，
    /// 不加权会永远输给英文的乱识别。按字均信息量粗调。
    var probeScoreWeight: Double {
        switch id {
        case "ja-JP": return 1.8
        case "ko-KR": return 1.6
        case "th-TH": return 1.4
        case "my-MM", "km-KH", "lo-LA": return 1.4
        case "ar-SA", "hi-IN", "el-GR", "he-IL", "fa-IR", "ur-PK",
             "bn-IN", "ta-IN": return 1.2
        case "vi-VN": return 1.1
        default: return 1.0
        }
    }

    static func by(id: String?) -> SourceLanguage {
        all.first(where: { $0.id == id }) ?? fallback
    }
}
