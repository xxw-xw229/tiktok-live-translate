import AVFoundation
import Combine
import Foundation
import NaturalLanguage
import SoundAnalysis
import Speech
import Translation

/// 一句字幕记录（最近几句，可复制）。
struct SubtitleEntry: Identifiable, Equatable {
    let id = UUID()
    let original: String
    let translated: String
    let date: Date
}

/// 一路识别通道：自动探测时多路并行喂同一份音频，
/// 锁定后只留一路。手动模式从头到尾只有一路。
@MainActor
private final class RecognitionLane {
    let language: SourceLanguage
    var recognizer: SFSpeechRecognizer?
    var request: SFSpeechAudioBufferRecognitionRequest?
    var task: SFSpeechRecognitionTask?
    /// 这路目前识别出的最好文本和评分，探测比大小用。
    var bestText = ""
    var score = 0.0
    var dead = false

    init(language: SourceLanguage) {
        self.language = language
    }
}

/// 背景音乐分类观察者：SoundAnalysis 回调在分析队列上，
/// 只把 music/singing/speech 三个置信度转回主线程，不碰识别主线。
private final class MusicClassifyObserver: NSObject, SNResultsObserving {
    var onResult: ((Double, Double, Double) -> Void)?

    func request(_ request: SNRequest, didProduce result: SNResult) {
        guard let result = result as? SNClassificationResult else { return }
        var music = 0.0, singing = 0.0, speech = 0.0
        for classification in result.classifications {
            switch classification.identifier {
            case "music": music = classification.confidence
            case "singing": singing = classification.confidence
            case "speech": speech = classification.confidence
            default: break
            }
        }
        onResult?(music, singing, speech)
    }

    func request(_ request: SNRequest, didFailWithError error: Error) {
        // 分类失败静默降级：不屏蔽，绝不影响识别主线。
    }

    func requestDidComplete(_ request: SNRequest) {}
}

/// 中文朗读：系统语音合成读译文。默认全关，用户在设置里
/// 打开才读（系统语音合成不需要额外权限弹窗）。
/// 主播译文优先：新句打断旧句立刻读，不排队堆积；
/// 评论只在没人说话时读最新一条，绝不跟主播抢声、不吵。
@MainActor
private final class ChineseNarrator {
    enum Kind { case speech, comment, preview }
    private let synthesizer = AVSpeechSynthesizer()
    private var currentKind: Kind?
    private var lastSpeechText = ""
    private var recentCommentTexts: [String] = []

    /// 挑好的声音缓存：speechVoices() 枚举全部系统语音很贵，
    /// 旧版设置页每次重渲染都现算（界面 50 次/秒重绘时
    /// 枚举 50 次/秒），是设置滑动卡顿重影的主因之一。
    /// 现在只在首次/进设置/点试听时刷新，平时用缓存；
    /// 用户下载高品质语音后进一次设置或点试听就自动用上。
    private static var cachedVoice: AVSpeechSynthesisVoice?
    private static var cachedVoiceDescription: String?
    private static var voiceCacheAt = Date.distantPast

    /// 挑系统里最好的中文女声：高级（premium）> 增强（enhanced）
    /// > 普通，女声优先，普通话（zh-CN）优先于其他中文变体，
    /// 已知甜美女声（婷婷等）再加分，搞怪音色扣分。
    static func bestChineseVoice(forceRefresh: Bool = false)
        -> AVSpeechSynthesisVoice? {
        if !forceRefresh, let cachedVoice,
           Date().timeIntervalSince(voiceCacheAt) < 300 {
            return cachedVoice
        }
        let sweetNames = ["tingting", "婷婷", "meijia", "美嘉",
                          "lili", "丽丽", "yue", "小月"]
        func score(_ voice: AVSpeechSynthesisVoice) -> Int {
            let language = voice.language.lowercased()
            var value: Int
            switch language {
            case "zh-cn", "zh-hans-cn": value = 100
            case "zh-hans": value = 90
            case "zh": value = 70
            default: value = 40 // zh-tw / zh-hk 等，只作兜底
            }
            switch voice.quality {
            case .premium: value += 60
            case .enhanced: value += 40
            default: break
            }
            if voice.gender == .female { value += 30 }
            let name = voice.name.lowercased()
            let identifier = voice.identifier.lowercased()
            if sweetNames.contains(where: {
                name.contains($0) || identifier.contains($0)
            }) { value += 15 }
            if identifier.contains("premium") { value += 5 }
            if identifier.contains("enhanced") { value += 3 }
            if voice.voiceTraits.contains(.isNoveltyVoice) { value -= 80 }
            if voice.voiceTraits.contains(.isPersonalVoice) { value -= 80 }
            return value
        }
        let chinese = AVSpeechSynthesisVoice.speechVoices().filter {
            $0.language.lowercased().hasPrefix("zh")
        }
        let best = chinese.max(by: { score($0) < score($1) })
            ?? AVSpeechSynthesisVoice(language: "zh-CN")
        cachedVoice = best
        cachedVoiceDescription = nil
        voiceCacheAt = Date()
        return best
    }

    /// 当前会用的声音叫什么、什么品质，设置里显示给用户看，
    /// 下载了高品质语音后能确认有没有用上。
    static func voiceDescription(forceRefresh: Bool = false) -> String {
        if !forceRefresh, let cachedVoiceDescription,
           Date().timeIntervalSince(voiceCacheAt) < 300 {
            return cachedVoiceDescription
        }
        guard let voice = bestChineseVoice(forceRefresh: forceRefresh) else {
            return "系统默认中文声音"
        }
        let quality: String
        switch voice.quality {
        case .premium: quality = "高级版"
        case .enhanced: quality = "增强版"
        default: quality = "普通版"
        }
        let description = "\(voice.name)（\(quality)）"
        cachedVoiceDescription = description
        return description
    }

    /// 送读前清理：去符号表情、合并重复标点、数字读法自然，
    /// 让停顿落在标点上、像人说话有呼吸感。
    static func cleanForSpeech(_ text: String) -> String {
        var result = text
        func replace(_ pattern: String, _ template: String) {
            result = result.replacingOccurrences(
                of: pattern, with: template, options: .regularExpression)
        }
        // 网址、@用户名不读出来。
        replace("https?://\\S+|www\\.\\S+", "")
        replace("@[\\p{L}\\p{N}_.-]+", "")
        // 钱和百分比读成中文说法，数字本身交给系统自然读。
        replace("\\$\\s*(\\d+(?:\\.\\d+)?)", "$1美元")
        replace("¥\\s*(\\d+(?:\\.\\d+)?)", "$1元")
        replace("(\\d+(?:\\.\\d+)?)\\s*%", "百分之$1")
        // 省略号、破折号变逗号停顿；重复标点合并成一个。
        replace("[…]{1,}|\\.{3,}", "，")
        replace("[—–~～]+", "，")
        replace("([，。！？；：、,.!?;:])\\1+", "$1")
        replace("[！!][？?]+|[？?][！!]+", "！")
        // 去掉符号表情和括号本身（括号里的字保留）。
        replace("[♪♫★☆♥♡●○■□▲△◆◇#*_=+\\\\/|<>^`]", "")
        replace("[\\[\\]【】()（）{}「」『』《》“”\"']", "")
        // 中文之间多余空格去掉，英文词间空格保留。
        replace("(?<=[\\p{Han}])\\s+(?=[\\p{Han}，。！？；：、])", "")
        replace("\\s+", " ")
        result = result.trimmingCharacters(in: .whitespacesAndNewlines)
        // 句首残留标点去掉；句尾没标点补句号，语调自然落下。
        replace("^[，。！？；：、,.!?;:]+", "")
        if let last = result.last,
           !"。！？.!?".contains(last) {
            result += "。"
        }
        return result
    }

    private func utterance(_ text: String, rate: Float) -> AVSpeechUtterance {
        let utterance = AVSpeechUtterance(string: Self.cleanForSpeech(text))
        utterance.voice = Self.bestChineseVoice()
        utterance.rate = min(0.65, max(0.35, rate))
        // 音调略高一点点更甜美，但不尖；句前句后留自然停顿。
        utterance.pitchMultiplier = 1.08
        utterance.preUtteranceDelay = 0.05
        utterance.postUtteranceDelay = 0.15
        utterance.volume = 1
        return utterance
    }

    /// 试听：读一句示例，开关关着也能试，方便用户确认声音。
    func preview(rate: Float) {
        _ = Self.bestChineseVoice(forceRefresh: true)
        synthesizer.stopSpeaking(at: .immediate)
        currentKind = .preview
        synthesizer.speak(utterance(
            "你好呀，我是小蟹专属的朗读声音。主播说的话，我会这样温柔地读给你听。",
            rate: rate))
    }

    /// 读主播新一句译文：同一句不重复读；新句来打断旧句。
    func speakSpeech(_ text: String, rate: Float) {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard clean.count >= 2, clean != lastSpeechText,
              Self.cleanForSpeech(clean).count >= 2 else { return }
        lastSpeechText = clean
        synthesizer.stopSpeaking(at: .immediate)
        currentKind = .speech
        synthesizer.speak(utterance(clean, rate: rate))
    }

    /// 读评论：只读最新一条没读过的；正在读主播时直接跳过
    /// （不排队，免得读过期评论）；纯用户名/符号行不读。
    func speakComment(lines: [String], rate: Float) {
        guard !synthesizer.isSpeaking else {
            // 忙时这一批评论标记已见，不补读旧的。
            for line in lines where !recentCommentTexts.contains(line) {
                recentCommentTexts.append(line)
            }
            trimRecentComments()
            return
        }
        for line in lines {
            let clean = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !recentCommentTexts.contains(clean) else { continue }
            recentCommentTexts.append(clean)
            trimRecentComments()
            let chineseCount = clean.unicodeScalars.filter {
                (0x4E00...0x9FFF).contains($0.value)
            }.count
            guard chineseCount >= 2,
                  Self.cleanForSpeech(clean).count >= 2 else { continue }
            currentKind = .comment
            synthesizer.speak(utterance(clean, rate: rate))
            return
        }
    }

    private func trimRecentComments() {
        if recentCommentTexts.count > 30 {
            recentCommentTexts.removeFirst(recentCommentTexts.count - 30)
        }
    }

    /// 关某个朗读开关时立刻停读那一路，不误停另一路。
    func stop(_ kind: Kind) {
        if currentKind == kind {
            synthesizer.stopSpeaking(at: .immediate)
            currentKind = nil
        }
        if kind == .speech { lastSpeechText = "" }
    }

    func stopAll() {
        synthesizer.stopSpeaking(at: .immediate)
        currentKind = nil
        lastSpeechText = ""
    }
}

/// 主 App 的发动机：从共享环形缓冲读扩展转发的直播/视频声音，
/// 用 Speech 识别成原文，用 Translation 框架翻成简体中文。
///
/// 2.0 全自动：默认自动识别主播语言——先英/日/韩/西四路并行探测
/// 5~8 秒，比出字量和置信度，赢家锁定单路跑；探不出再探泰/越/印尼/马来，再探菲/法/德/葡/俄/阿/印地/缅/高棉/老挝；
/// 锁定后 15 秒听不到字（但有声音）自动重探，防主播换语言。
/// 手动选语言只作兜底。探测期间最领先那路的半句就先上字幕，不等锁定。
///
/// 主 App 切到后台后靠两样东西保持运行：
/// 1. 画中画字幕窗开着（PictureInPictureController）；
/// 2. UIBackgroundModes 的 audio + 活跃的 AVAudioSession。
/// 两样缺一样，系统都可能把主 App 挂起，字幕就会停。
@MainActor
final class TranscriptionEngine: ObservableObject {
    @Published private(set) var originalText: String = ""
    @Published private(set) var translatedText: String = "还没听到声音，去直播间试试"
    @Published private(set) var statusText: String = "还没开始"
    @Published private(set) var isBroadcastRunning = false
    /// 冷启动/回前台第一眼还没查完时为 true，界面显示「正在检测」，
    /// 不要一上来就误报「还没开始」让用户重复点开始。
    @Published private(set) var isCheckingBroadcast = true
    /// 用户亲手点了「停止翻译」才为 true。闪退/重启后为 false，
    /// 检测到共享还在跑就自动恢复听声音，不用用户再点。
    private(set) var userStoppedTranslation = false
    /// 上一次共享停下是不是扩展明确写的「已停止」
    /// （用户停共享/暂停，扩展立刻写 running=false）。
    /// true = 真停了，之后再开是重新开始共享，小窗该自动飘；
    /// false = 只是心跳断了的抖动（标记还开着、心跳过期），
    /// 心跳恢复不算重新共享，用户手动关过的小窗不许自己再飘。
    /// 初始 true：第一次开始共享就是新共享。
    private(set) var lastBroadcastStopWasExplicit = true
    /// 语音识别权限被拒时为 true，界面显示去设置打开的提示和按钮。
    @Published private(set) var speechPermissionDenied = false
    /// 最近音频电平 0~1（主 App 实际读到的声音），诊断条显示。
    @Published private(set) var audioLevel: Double = 0
    /// 识别状态一句话：未启动/识别中/出错重启中/语言不可用。
    @Published private(set) var recognitionStateText: String = "识别未启动"
    /// 自动识别状态：自动识别中…/已锁定：英文→中文/手动：英文→中文。
    @Published private(set) var detectedLanguageText: String = "自动识别中…"
    /// 当前生效语言（单一事实源）：手动=手动语言；自动=锁定语言优先，
    /// 没锁定时才用探测暂定语言。识别、送翻、语言包准备、诊断文案
    /// 全部只认它（经 refreshActiveLanguage 统一刷新），暂定语言
    /// 绝不许覆盖已锁定语言——真机截图识别锁定英文、翻译却在用
    /// 马来文，就是暂定路把 activeLanguage 顶掉后各处各用各的。
    @Published private(set) var activeLanguage: SourceLanguage = .fallback
    /// 是否已锁定语言（界面准备语言包时锁定语言不等防抖、立刻准备）。
    @Published private(set) var isLanguageLocked = false
    /// 探测期暂定语言（领先路）：只在没锁定时生效，锁定后作废。
    private var provisionalLanguage: SourceLanguage?
    /// 主播翻译实际源语言：锁定后永远是锁定语言。
    var effectiveTranslationLanguage: SourceLanguage {
        if !isAutoMode { return sourceLanguage }
        return lockedLanguage ?? provisionalLanguage ?? sourceLanguage
    }
    /// 统一刷新 activeLanguage/isLanguageLocked，禁止各处直接赋值。
    private func refreshActiveLanguage() {
        let next = effectiveTranslationLanguage
        if next.id != activeLanguage.id { activeLanguage = next }
        let locked = isAutoMode && lockedLanguage != nil
        if locked != isLanguageLocked { isLanguageLocked = locked }
    }
    /// 扩展心跳诊断：已连接（x 秒前）/未连接。
    @Published private(set) var heartbeatText: String = "共享未连接"
    /// 最近几句字幕，新的在最上面，最多留 20 句。
    @Published private(set) var history: [SubtitleEntry] = []
    /// 语言包状态，ContentView 的 translationTask 回填。
    @Published var languagePackText: String = "语言包未检查"
    @Published private(set) var isRunning = false
    /// 背景音乐屏蔽是否生效中：生效时不更新字幕，界面显示提示，
    /// 免得用户以为坏了。主播一开口立刻解除。
    @Published private(set) var isMusicShielded = false
    /// 是否屏蔽背景音乐，默认开，设置第二层可关。
    @Published private(set) var musicShieldEnabled: Bool =
        UserDefaults.standard.object(forKey: "settings.blockMusic") as? Bool ?? true
    /// 主播说话翻译开关，默认开。关掉后保留原文识别和显示，
    /// 只停中文翻译请求；重新打开立刻补翻当前句。
    @Published private(set) var speechTranslationEnabled: Bool =
        UserDefaults.standard.object(forKey: "settings.speechTranslation")
            as? Bool ?? true
    /// 主播译文中文朗读开关，默认关。用户打开才把主播的
    /// 中文译文读出来；系统语音合成不需要额外权限弹窗。
    @Published private(set) var speechNarrationEnabled: Bool =
        UserDefaults.standard.object(forKey: "settings.narrateSpeech")
            as? Bool ?? false
    /// 评论中文朗读开关，默认关，避免吵。打开后只在没读
    /// 主播时读最新一条评论。
    @Published private(set) var commentNarrationEnabled: Bool =
        UserDefaults.standard.object(forKey: "settings.narrateComments")
            as? Bool ?? false
    /// 朗读语速（系统语音速率，默认 0.5），设置滑杆调节。
    /// 2.9 起不再随翻译速度滑杆联动，朗读不挂钩翻译路径。
    @Published var narrationRate: Double = min(0.65, max(0.35,
        UserDefaults.standard.object(forKey: "settings.narrationRate")
            as? Double ?? 0.5)) {
        didSet {
            let clamped = min(0.65, max(0.35, narrationRate))
            if clamped != narrationRate {
                narrationRate = clamped
                return
            }
            scheduleSettingsPersist(key: "settings.narrationRate",
                                    value: clamped)
        }
    }
    private let narrator = ChineseNarrator()
    /// 滑杆拖动时每帧写 UserDefaults 会抢主线程：值立刻生效，
    /// 写盘防抖到停手 0.4 秒，只写最后一次。
    private var settingsPersistTasks: [String: Task<Void, Never>] = [:]
    private func scheduleSettingsPersist(key: String, value: Double) {
        settingsPersistTasks[key]?.cancel()
        settingsPersistTasks[key] = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled else { return }
            UserDefaults.standard.set(value, forKey: key)
        }
    }
    /// 实际朗读速率就是语速滑杆本身，不再联动其他设置。
    private var effectiveNarrationRate: Float {
        Float(narrationRate)
    }
    /// 是否自动识别语言，默认开（全自动不用手动）。
    @Published private(set) var isAutoMode: Bool =
        UserDefaults.standard.object(forKey: "settings.autoLanguage") as? Bool ?? true
    /// 翻译速度 0（慢·稳）~1（快·跟得紧），设置滑杆调节，持久保存。
    /// 2.9 退回 2.6 翻译核心：送翻永远立刻走，这个滑杆不再
    /// 控制送翻延迟、不节流、不冷却，也不拖慢译文上屏。
    /// 它只管两件显示节奏的事（不是假滑杆）：
    /// 1. 主播停顿后字幕保留多久才清空（见 subtitleRetentionSeconds）；
    /// 2. 屏幕评论两批之间隔多久换批（ScreenTextEngine 读同一键）。
    /// 任何位置都不中间清成空白：保留当前一句，下一句接上再换。
    @Published var translationSpeed: Double = min(1, max(0,
        UserDefaults.standard.object(forKey: "settings.translationSpeed")
            as? Double ?? 0.54)) {
        didSet {
            let clamped = min(1, max(0, translationSpeed))
            if clamped != translationSpeed {
                translationSpeed = clamped
                return
            }
            scheduleSettingsPersist(key: "settings.translationSpeed",
                                    value: clamped)
        }
    }
    /// 当前速度档位中文，设置滑杆旁显示。
    var translationSpeedLabel: String {
        switch translationSpeed {
        case ..<0.25: return "稳"
        case ..<0.75: return "均衡"
        default: return "快"
        }
    }
    /// 主播停说话后字幕保留时长，随滑杆联动：慢端约 6.4 秒
    /// （留着慢慢看），默认 0.54 处约 4 秒（原行为），快端 2 秒
    /// （清得快）。只影响停顿后的清空，不拖慢新句上屏：
    /// 主播一开口新译文立刻替换旧句。
    private var subtitleRetentionSeconds: TimeInterval {
        2 + 4.35 * (1 - translationSpeed)
    }

    /// 手动兜底语言：自动探不出时回退到它，手动模式直接用它。
    var sourceLanguage: SourceLanguage = .fallback {
        didSet {
            SharedConfig.sharedDefaults?.set(sourceLanguage.id, forKey: SharedConfig.sourceLanguageKey)
            guard oldValue.id != sourceLanguage.id else { return }
            if !isAutoMode {
                refreshActiveLanguage()
                detectedLanguageText = "手动：\(sourceLanguage.displayName)→中文"
                if isRunning { restartRecognition() }
            }
        }
    }

    private var ring: AudioRingBuffer?
    private var pumpTimer: Timer?
    /// 当前所有识别通道：探测时多路，锁定/手动时一路。
    private var lanes: [RecognitionLane] = []
    /// 自动模式已锁定的语言；nil 表示还在探测。
    private var lockedLanguage: SourceLanguage?
    /// 探测梯队：0 第一（英日韩西），1 第二（泰越印尼马来），2 第三（菲法德葡俄阿印地缅高棉老挝）。
    private var probeTier = 0
    private var probeStartedAt = Date()
    private var lockedAt = Date.distantPast
    /// 锁定后最近一次出字时间，15 秒无字重探用。
    private var lastRecognizedAt = Date()
    /// 锁定后连续低置信定稿次数，疑似主播换语言时重探。
    private var lowConfidenceFinals = 0
    private var recognitionStartedAt = Date()
    private var lastTranslatedSource = ""
    /// 当前屏幕上译文对应的原文。换新句时旧译文先留着，
    /// 新译文到了才替换，绝不先清成空白（2.6 真机闪烁主因）。
    private var displayedTranslationSource = ""
    /// 翻译单飞队列：在途只跑一句，期间来的新半句只留最新一句排队，
    /// 在途完成立刻翻排队句。绝不取消在途翻译——2.3 起每来新半句
    /// 就取消旧任务、还复用同一个 session，苹果 TranslationError
    /// .alreadyCancelled 明说取消过的 session 不再产出结果，
    /// 于是中文永远落不了地（2.5 真机永远「翻译中…」）。
    private var queuedTranslate: (text: String, language: SourceLanguage,
                                  isFinal: Bool, recordHistory: Bool)?
    /// 译文缓存：同一句再出现（重启重放等）直接上屏，不重翻。
    private var translationCache: [String: String] = [:]
    /// 最后一次翻译失败原因，诊断区显示，不许永远卡「翻译中…」。
    @Published private(set) var lastTranslationError = ""
    /// 连续翻译失败次数：连败说明锁定语言/语言包大概率错了，
    /// 到阈值自动解锁重探，不死锁在错语言上无限空白。
    private var consecutiveTranslationFailures = 0
    private var lastLanguageResetAt = Date.distantPast
    /// 中文区小字提示：连续失败且中文还空着时给一句原因，
    /// 不许无限空白无声；译文一到立刻清掉。不是占位字，
    /// 只在真失败连败时出现。
    @Published private(set) var translationHintText = ""
    /// 主播翻译诊断一行：设置检查里可见，含锁定语言和连败次数。
    @Published private(set) var translationDiagnosticText = "主播翻译：还没翻过"
    /// 翻译自检结果：启动/开始共享时自动翻一句英文测试句，
    /// 设置检查里一眼能看到成功译文或失败原因，方便截图定位。
    @Published private(set) var translationSelfTestText = "翻译自检：还没跑"
    private var selfTestRunning = false
    /// 界面 .translationTask 给的系统会话（苹果官方路径）：
    /// prepareTranslation 下载/确认语言包后，这个会话直接翻。
    /// 2.7 起只靠 installedSource 新建会话真机一直超时空白，
    /// 现在主播翻译优先走这个会话，installedSource 只作兜底。
    private var taskTranslationSession: TranslationSession?
    private var taskTranslationSourceCode = ""
    private var taskSessionGeneration = 0
    /// 翻译任务代次：看门狗强清卡死在途后，旧任务晚到结果作废，
    /// 不许它把新在途标记清掉。
    private var translationGeneration = 0
    /// 背景音乐屏蔽开始时间：屏蔽太久强制放行一轮，
    /// 防误判把主播说话一直挡在外面不抓。
    private var musicShieldedSince: Date?
    /// 识别停滞看门狗上次重启时间，防连环重启。
    private var lastRecognitionWatchdogAt = Date.distantPast
    private var lanesEmptySince: Date?
    /// 电平/心跳文案发布限频：音频泵 20ms 一泵，但界面重绘不用这么密。
    private var lastLevelPublishAt = Date.distantPast
    private var lastHeartbeatPublishAt = Date.distantPast
    /// 1.2 起默认不强制本机识别：模型没下好时强制本机直接报错、
    /// 不回退云端，是 1.1「识别出错重启中」的最疑似根因。
    /// 先让系统自己选（本机模型就绪走本机，否则走云端），先保证有字幕。
    private var useOnDeviceRecognition = false
    private var lastRecognitionRestartAt = Date.distantPast
    /// 识别任务代次：重启后旧任务的取消/错误回调还会晚到，
    /// 不隔离的话旧回调会把刚启动的新任务又重启掉，连环重启永远出不了字。
    private var recognitionGeneration = 0
    /// 识别重启间隙（旧任务取消、新任务未建好）先攒着的音频，
    /// 新任务建好立刻喂进去，重启不丢话。最多攒约 3 秒，超了丢最旧。
    private var pendingSamples: [Int16] = []
    private let maxPendingSamples = 48_000
    private var broadcastAliveSince: Date?
    /// 共享状态独立监测：不挂在音频泵上。旧版只在 pumpOnce 里刷新，
    /// 引擎一停（点停止翻译/闪退重启后没启动）就永远不再检测，
    /// 共享明明开着却一直显示「还没开始」（真机截图）。
    private var broadcastMonitorTimer: Timer?
    private var lastAudibleAt: Date?
    private var lastDiagnosticAt = Date.distantPast
    private var warnedNoAudio = false
    // 背景音乐分类：独立队列攒约 0.5 秒音频分析一次，不堵识别主线。
    private var musicAnalyzer: SNAudioStreamAnalyzer?
    private var musicObserver: MusicClassifyObserver?
    private let musicQueue = DispatchQueue(label: "music.classify", qos: .utility)
    private var musicSamples: [Int16] = []
    private var musicFramePosition: AVAudioFramePosition = 0
    private var musicAnalyzerFailed = false
    /// 最近一次分类置信度（进入/退出屏蔽判定用）。
    private var lastMusicConfidence = 0.0
    private var lastSingingConfidence = 0.0
    private var lastSpeechSoundConfidence = 0.0
    /// 连续命中「纯音乐」窗口数：连中 2 个（约 1 秒）才屏蔽，防误杀。
    private var musicCandidateWindows = 0
    /// 最近一次可信说话时间：音乐+说话时不屏蔽，靠它判断。
    private var lastConfidentSpeechAt = Date.distantPast

    /// Speech 单次识别任务有约 1 分钟上限，到点主动重启，衔接不断句太久。
    private let maxRecognitionSeconds: TimeInterval = 50
    /// 共享已连接但超过这么久没听到声音，就提示检查。
    private let noAudioWarnSeconds: TimeInterval = 15
    /// 每梯队探测时长：到点比评分锁定或换下一梯队。
    private let probeSeconds: TimeInterval = 7
    /// 锁定后这么久没出字（但有声音）就自动重探。
    private let relockSilenceSeconds: TimeInterval = 15
    /// 单句翻译超时：6 秒（旧版 3 秒，主线程忙时误杀正常翻译，
    /// 真机显示「翻译失败：超时」大字）。超了换全新 session 重试。
    private let translateTimeoutSeconds: TimeInterval = 6
    // 自动换句/清空：partial 是整段累积文本，不分句就会越堆越长
    // （真机截图一长串英文不清掉）。显示和翻译只用当前这一句。
    /// 主播停顿这么久再开口，旧句清掉、新句单独显示。
    private let pauseSegmentSeconds: TimeInterval = 1.2
    /// 主播停说话后字幕保留时长见 subtitleRetentionSeconds
    /// （滑杆控制，默认约 4 秒），到点原文+中文自动清空。
    /// 单句显示上限（英文字符；中日韩泰等无空格文字用更小上限）。
    private let maxSentenceChars = 80
    private let maxSentenceCharsNoSpace = 48
    /// 最近一次识别全文（累积文本）和它最后变化的时间。
    /// 停顿/静默判定看「文本没再变」，不看回调次数——
    /// 静音时识别器可能反复回同一句 partial。
    private var lastFullRecognizedText = ""
    private var lastTextChangeAt = Date.distantPast
    /// 已消费掉的旧句前缀（停顿换句时记下当时的全文，
    /// 之后只显示它后面的新话）。绑定识别代次和语言：
    /// 任务重启或探测换路后全文重新累积，旧基线作废。
    private var consumedSentencePrefix = ""
    private var consumedGeneration = -1
    private var consumedLanguageID = ""
    /// 静默清空时记下被清掉的全文（绑定代次+语言）：识别器在
    /// 静音时反复回同一句 partial，若不拦，原文会被顶回来、
    /// 音频泵下一拍又清空并作废在途翻译，中文永远落不了地，
    /// 窗里就剩原文 +「正在听…」（真机截图）。同一代次同一句
    /// 清掉后不再复活；全文变化（主播新开口）或任务重启才放行。
    private var silenceClearedText = ""
    private var silenceClearedGeneration = -1
    private var silenceClearedLanguageID = ""
    /// 在途翻译的原文和开始时间：看门狗靠它判断「原文还在、
    /// 中文空着、却没在翻」，是就强制补翻，中文必须跟上。
    private var translateInFlightSource: String?
    private var translateInFlightSince = Date.distantPast
    private var lastTranslateAttemptAt = Date.distantPast
    /// 当前显示句的语言，看门狗补翻用。
    private var displayedLanguage: SourceLanguage = .fallback

    init() {
        if !speechTranslationEnabled {
            translatedText = "主播说话翻译已关闭"
        }
        // 冷启动立刻查一次：闪退/重启后扩展可能还在跑，
        // 第一眼就要显示对，不要等音频泵或下一轮轮询。
        refreshBroadcastState()
        startBroadcastMonitor()
        // 扩展每次写心跳都发 Darwin 通知，收到立刻刷新。
        // 旧版扩展发了通知但主 App 没人听，只能靠泵轮询。
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            Unmanaged.passUnretained(self).toOpaque(),
            { _, observer, _, _, _ in
                guard let observer else { return }
                let engine = Unmanaged<TranscriptionEngine>
                    .fromOpaque(observer).takeUnretainedValue()
                Task { @MainActor in engine.refreshBroadcastState() }
            },
            SharedConfig.broadcastStateNotification as CFString,
            nil,
            .deliverImmediately
        )
    }

    /// 每 0.5 秒查一次共享状态，与识别引擎是否运行无关。
    private func startBroadcastMonitor() {
        broadcastMonitorTimer?.invalidate()
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshBroadcastState() }
        }
        RunLoop.main.add(timer, forMode: .common)
        broadcastMonitorTimer = timer
    }

    /// 回前台/界面出现时立刻查，不等下一轮。
    func refreshBroadcastStateNow() {
        refreshBroadcastState()
    }

    /// 界面 .translationTask 准备好语言包后把系统会话交过来。
    /// 返回代次，旧任务取消时凭代次清掉，不误清新会话。
    func setTaskTranslationSession(_ session: TranslationSession,
                                   sourceCode: String) -> Int {
        taskSessionGeneration += 1
        taskTranslationSession = session
        taskTranslationSourceCode = sourceCode
        runTranslationSelfTest()
        return taskSessionGeneration
    }

    func clearTaskTranslationSession(generation: Int) {
        guard generation == taskSessionGeneration else { return }
        taskTranslationSession = nil
        taskTranslationSourceCode = ""
    }

    /// 翻译自检：翻一句固定英文，成功显示译文和耗时，
    /// 失败显示确切原因。启动和开始共享时自动跑，
    /// 不占用主播单飞队列（独立一句，翻完即走）。
    func runTranslationSelfTest() {
        guard !selfTestRunning else { return }
        selfTestRunning = true
        translationSelfTestText = "翻译自检：正在翻测试句…"
        let started = Date()
        // 自检源语言与实际翻译一致：锁定/手动用什么语言，
        // 自检就用什么语言翻测试句，文案写明实际源语言；
        // 与锁定不一致不算成功（旧版固定英文自检，锁定英文
        // 却在用马来文翻时自检照样绿，掩盖了不一致）。
        let testLanguage = effectiveTranslationLanguage
        let testCode = testLanguage.translationCode
        let testText = testCode == "en"
            ? "Hello, thank you so much" : "Hello"
        let session = taskTranslationSourceCode == testCode
            ? taskTranslationSession : nil
        Task { @MainActor [weak self] in
            guard let self else { return }
            var rerunning = false
            defer { if !rerunning { self.selfTestRunning = false } }
            do {
                let translated: String
                if let session {
                    translated = try await Self.translateOnce(
                        testText, session: session, timeout: 6)
                } else {
                    translated = try await Self.translateOnce(
                        testText, sourceCode: testCode, timeout: 6)
                }
                let elapsed = Date().timeIntervalSince(started)
                // 自检期间锁定语言变了：这次结果作废重跑，
                // 不拿旧语言的成功冒充当前语言正常。
                guard self.effectiveTranslationLanguage.id
                        == testLanguage.id else {
                    rerunning = true
                    self.selfTestRunning = false
                    self.runTranslationSelfTest()
                    return
                }
                self.translationSelfTestText =
                    "翻译自检成功（\(testLanguage.displayName)→中文）：Hello → \(translated)（\(String(format: "%.1f", elapsed)) 秒）"
            } catch {
                self.translationSelfTestText =
                    "翻译自检失败（\(testLanguage.displayName)→中文）：\(Self.translationErrorText(error))"
            }
        }
    }

    // MARK: - 模式切换

    /// 开/关自动识别。界面默认开；手动选语言时关。
    func setAutoMode(_ auto: Bool) {
        UserDefaults.standard.set(auto, forKey: "settings.autoLanguage")
        guard auto != isAutoMode else {
            if auto, lockedLanguage == nil {
                detectedLanguageText = "自动识别中…"
            }
            return
        }
        isAutoMode = auto
        lockedLanguage = nil
        provisionalLanguage = nil
        if auto {
            probeTier = 0
            detectedLanguageText = "自动识别中…"
        } else {
            detectedLanguageText = "手动：\(sourceLanguage.displayName)→中文"
        }
        refreshActiveLanguage()
        if isRunning { restartRecognition() }
    }

    /// 开/关背景音乐屏蔽。关掉立刻解除屏蔽恢复翻译。
    func setMusicShieldEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: "settings.blockMusic")
        musicShieldEnabled = enabled
        if !enabled {
            musicCandidateWindows = 0
            setMusicShielded(false)
        }
    }

    /// 开/关主播说话翻译。关掉立刻清掉排队待翻句，
    /// 原文继续识别显示；打开时立刻补翻当前句，不用重启。
    func setSpeechTranslationEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled,
                                  forKey: "settings.speechTranslation")
        guard enabled != speechTranslationEnabled else { return }
        speechTranslationEnabled = enabled
        if !enabled {
            narrator.stop(.speech)
            queuedTranslate = nil
            lastTranslatedSource = ""
            displayedTranslationSource = ""
            translatedText = "主播说话翻译已关闭"
            publishSubtitle()
            return
        }
        if translatedText == "主播说话翻译已关闭" {
            translatedText = ""
        }
        publishSubtitle()
        if isRunning, !isMusicShielded, !originalText.isEmpty,
           translateInFlightSource == nil {
            requestTranslation(originalText, isFinal: false,
                               language: displayedLanguage,
                               recordHistory: false)
        }
    }

    /// 开/关主播译文朗读。默认关；关掉立刻停读。
    func setSpeechNarrationEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled,
                                  forKey: "settings.narrateSpeech")
        speechNarrationEnabled = enabled
        if !enabled {
            narrator.stop(.speech)
        } else if speechTranslationEnabled, !isMusicShielded,
                  !translatedText.isEmpty,
                  !translatedText.hasPrefix("翻译失败"),
                  translatedText != "主播说话翻译已关闭" {
            // 刚打开就把当前这句读出来，让用户立刻知道生效了。
            narrator.speakSpeech(translatedText, rate: effectiveNarrationRate)
        }
    }

    /// 开/关评论朗读。默认关；关掉立刻停读评论那一路。
    func setCommentNarrationEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled,
                                  forKey: "settings.narrateComments")
        commentNarrationEnabled = enabled
        if !enabled { narrator.stop(.comment) }
    }

    /// 评论新一批到达时由界面调用：开关开着才读，
    /// 只读最新一条、不跟主播抢声（见 ChineseNarrator）。
    func narrateComments(lines: [String]) {
        guard commentNarrationEnabled, isRunning else { return }
        // 朗读异步触发：不占界面更新这一拍，绝不拖字幕上屏。
        let rate = effectiveNarrationRate
        Task { @MainActor [weak self] in
            guard let self, self.commentNarrationEnabled,
                  self.isRunning else { return }
            self.narrator.speakComment(lines: lines, rate: rate)
        }
    }

    /// 当前朗读声音（名字+品质），设置里显示。
    /// 缓存值，只在进设置/试听时刷新：旧版是计算属性，
    /// 界面每次重渲染都枚举全部系统语音，拖垮设置页滑动。
    @Published private(set) var narrationVoiceDescription = "系统默认中文声音"

    /// 进设置时刷新一次声音缓存（用户刚下载高品质语音能立刻用上）。
    func refreshNarrationVoiceDescription() {
        let description = ChineseNarrator.voiceDescription(forceRefresh: true)
        if description != narrationVoiceDescription {
            narrationVoiceDescription = description
        }
    }

    /// 试听朗读声音：开关关着也能点，读一句示例确认好不好听。
    func previewNarration() {
        activateAudioSession()
        narrator.preview(rate: effectiveNarrationRate)
        refreshNarrationVoiceDescription()
    }

    // MARK: - 启停

    func start() {
        userStoppedTranslation = false
        refreshBroadcastState()
        guard !isRunning else { return }
        isRunning = true
        runTranslationSelfTest()
        lastFullRecognizedText = ""
        consumedSentencePrefix = ""
        silenceClearedText = ""
        lastTextChangeAt = Date()
        statusText = "正在启动…"
        Task {
            let authorized = await requestSpeechAuthorization()
            guard authorized else {
                speechPermissionDenied = true
                statusText = "没拿到语音识别权限：去「设置 → 隐私与安全性 → 语音识别」打开「小蟹专属」"
                recognitionStateText = "识别没权限"
                isRunning = false
                return
            }
            speechPermissionDenied = false
            activateAudioSession()
            ring = AudioRingBuffer()
            if ring == nil {
                statusText = "共享容器拿不到，声音传不过来（看下面诊断行）"
            }
            ring?.skipToLatest()
            startMusicAnalyzer()
            startRecognition()
            startPump()
            if isBroadcastRunning {
                statusText = "正在听直播声音"
            } else {
                statusText = "还没开始共享：点大按钮开始共享"
            }
        }
    }

    func stop() {
        narrator.stopAll()
        userStoppedTranslation = true
        isRunning = false
        pumpTimer?.invalidate()
        pumpTimer = nil
        stopMusicAnalyzer()
        stopRecognition()
        recognitionGeneration += 1
        pendingSamples = []
        queuedTranslate = nil
        translateInFlightSource = nil
        audioLevel = 0
        recognitionStateText = "识别已停止"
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

    // MARK: - 音频泵：环形缓冲 -> 识别通道（20ms 一泵，压延迟）

    private func startPump() {
        pumpTimer?.invalidate()
        let timer = Timer(timeInterval: 0.02, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.pumpOnce() }
        }
        RunLoop.main.add(timer, forMode: .common)
        pumpTimer = timer
    }

    private var lastHousekeepingAt = Date.distantPast

    private func pumpOnce() {
        // 共享状态由独立监测（0.5 秒）+ Darwin 通知刷新，
        // 不要在 20ms 音频泵里反复 synchronize + 读心跳文件，
        // 那是主线程大户，会拖慢识别回调和字幕上屏。
        if Date().timeIntervalSince(lastHousekeepingAt) >= 0.1 {
            lastHousekeepingAt = Date()
            evaluateProbeIfNeeded()
            checkRelockIfNeeded()
            checkSentenceTiming()
            checkTranslationWatchdog()
            checkRecognitionWatchdog()
        }
        guard let ring else { return }
        var samples = ring.readAvailable()
        // 主线程卡过一拍时环里会积压旧声音：积压超过 1.5 秒才
        // 丢旧留新（保留最后 0.5 秒给识别上下文）。旧阈值 0.5 秒
        // 太狠，界面一卡就把主播的话丢光、原文停更。
        if samples.count > 24_000 {
            ring.skipToLatest()
            samples = Array(samples.suffix(8_000))
        }
        if samples.isEmpty {
            // 旧版这里每泵（50 次/秒）都给 @Published 赋值，
            // 哪怕值没变也触发整个界面重渲染，是卡顿主因。
            // 现在 0.1 秒最多发布一次、值真变了才发布。
            if Date().timeIntervalSince(lastLevelPublishAt) >= 0.1 {
                lastLevelPublishAt = Date()
                let decayed = max(0, audioLevel * 0.8)
                if abs(decayed - audioLevel) > 0.001 || decayed == 0 && audioLevel != 0 {
                    audioLevel = decayed
                }
            }
            checkNoAudioWarning()
            return
        }

        let level = Self.level(of: samples)
        // 电平只喂诊断条，0.1 秒发布一次够了，别让界面 50 次/秒重绘抢主线程。
        if Date().timeIntervalSince(lastLevelPublishAt) >= 0.1 {
            lastLevelPublishAt = Date()
            let next = max(level, audioLevel * 0.7)
            if abs(next - audioLevel) > 0.005 {
                audioLevel = next
            }
        }
        if level > 0.01 {
            lastAudibleAt = Date()
            if warnedNoAudio {
                warnedNoAudio = false
                statusText = "听到声音了，正在识别"
            }
        }
        checkNoAudioWarning()

        // 同一路音频分一份给背景音乐分类（攒 0.5 秒一次，独立队列）。
        feedMusicAnalyzer(samples)
        // 屏蔽期间别触发 15 秒无字重探：音乐不是主播换语言。
        if isMusicShielded { lastRecognizedAt = Date() }
        // 单路（锁定/手动）跑满 50 秒主动重启防任务上限断句。
        if lanes.count == 1,
           Date().timeIntervalSince(recognitionStartedAt) > maxRecognitionSeconds {
            restartRecognition()
        }
        // 识别通道还没建好（重启间隙）时音频先攒着，不丢。
        let activeLanes = lanes.filter { $0.request != nil }
        guard !activeLanes.isEmpty else {
            pendingSamples.append(contentsOf: samples)
            if pendingSamples.count > maxPendingSamples {
                pendingSamples.removeFirst(pendingSamples.count - maxPendingSamples)
            }
            return
        }
        // 同一份音频喂给每一路（探测时多路并行比，锁定后只有一路）。
        // 每路一个 buffer，避免同一 buffer 被多路 append 的不确定行为。
        for lane in activeLanes {
            if let buffer = makePCMBuffer(from: samples) {
                lane.request?.append(buffer)
            }
        }
    }

    /// 采样电平：均方根 / 满量程，0~1。
    private static func level(of samples: [Int16]) -> Double {
        guard !samples.isEmpty else { return 0 }
        var sum = 0.0
        for sample in samples {
            let value = Double(sample) / 32768.0
            sum += value * value
        }
        return min(1.0, (sum / Double(samples.count)).squareRoot() * 3)
    }

    private func checkNoAudioWarning() {
        guard isBroadcastRunning, !warnedNoAudio else { return }
        let reference = lastAudibleAt ?? broadcastAliveSince
        guard let reference,
              Date().timeIntervalSince(reference) > noAudioWarnSeconds
        else { return }
        warnedNoAudio = true
        statusText = "共享开着但 15 秒没听到声音：确认 TikTok 直播有声音、没静音，再不行停掉共享重开一次"
    }

    /// 环里是 Int16，喂识别器前转 Float32（Speech 官方示例和麦克风
    /// tap 都是 Float32；Int16 本身不一定报错，但转掉排除一个变量）。
    /// 顺带 1.5 倍增益帮主播声音偏小时识别，削顶钳在 ±1。
    private func makePCMBuffer(from samples: [Int16]) -> AVAudioPCMBuffer? {
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: SharedConfig.sampleRate,
            channels: 1,
            interleaved: false
        ) else { return nil }
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: format,
            frameCapacity: AVAudioFrameCount(samples.count)
        ) else { return nil }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        if let channel = buffer.floatChannelData?[0] {
            for index in samples.indices {
                let value = Float(samples[index]) / 32768.0 * 1.5
                channel[index] = max(-1.0, min(1.0, value))
            }
        }
        return buffer
    }

    private func refreshBroadcastState() {
        let now = Date()
        // 跨进程 UserDefaults 可能有缓存，每次刷新强制同步；
        // 文件心跳优先（无缓存），两边取时间戳更新的那个。
        SharedConfig.sharedDefaults?.synchronize()
        let defaults = SharedConfig.sharedDefaults

        var candidates: [(running: Bool, timestamp: Double)] = []
        if let file = SharedConfig.readBroadcastHeartbeat() {
            candidates.append(file)
        }
        let defaultsHeartbeat = defaults?.double(
            forKey: SharedConfig.broadcastHeartbeatKey) ?? 0
        if defaultsHeartbeat > 0 {
            candidates.append((
                running: defaults?.bool(
                    forKey: SharedConfig.broadcastRunningKey) ?? false,
                timestamp: defaultsHeartbeat
            ))
        }
        let latest = candidates.max(by: { $0.timestamp < $1.timestamp })
        let running = latest?.running ?? false
        let heartbeatAge = latest.map { now.timeIntervalSince1970 - $0.timestamp } ?? -1

        // 副证据：扩展最近写过音频电平/屏幕帧，也说明它还活着。
        let audioAge = (defaults?.double(forKey: SharedConfig.broadcastAudioAtKey) ?? 0)
        let frameAge = (defaults?.double(forKey: SharedConfig.screenFrameAtKey) ?? 0)
        let sideEvidenceFresh =
            (audioAge > 0 && now.timeIntervalSince1970 - audioAge < 6)
            || (frameAge > 0 && now.timeIntervalSince1970 - frameAge < 6)

        // 心跳每 2 秒一次：新鲜线 6 秒，容忍偶尔延迟两拍；
        // 已判活着时放宽到 7 秒防抖，共享正常停止时扩展会
        // 立刻写 running=false，不用等超时，所以停后马上变回。
        // 时间戳略在未来（时钟差）不误判死。
        let freshLimit: TimeInterval = isBroadcastRunning ? 7 : 6
        let heartbeatFresh = heartbeatAge > -5 && heartbeatAge < freshLimit
        let alive = running && (heartbeatFresh || sideEvidenceFresh)

        if isCheckingBroadcast { isCheckingBroadcast = false }

        // 心跳文案 0.5 秒发布一次即可（状态判定本身每次都做）。
        if now.timeIntervalSince(lastHeartbeatPublishAt) >= 1 {
            lastHeartbeatPublishAt = now
            let next: String
            if alive {
                next = "共享已连接（心跳 \(max(0, Int(heartbeatAge))) 秒前）"
            } else if running {
                next = "共享标记开着但心跳断了（\(heartbeatAge < 0 ? "无心跳" : "\(Int(heartbeatAge)) 秒前")）"
            } else if defaults == nil {
                next = "共享容器拿不到（看诊断行）"
            } else {
                next = "共享未连接"
            }
            // 同值不赋值：@Published 同值赋值也触发整界面重渲染。
            if next != heartbeatText { heartbeatText = next }
        }

        if alive != isBroadcastRunning {
            isBroadcastRunning = alive
            if alive {
                broadcastAliveSince = now
                lastAudibleAt = nil
                warnedNoAudio = false
                statusText = isRunning
                    ? "共享已连接，正在听直播声音"
                    : "共享已开始，点「重新开始」听声音"
                // 共享刚开始，环里可能有旧声音，跳到最新；自动模式重新探测。
                ring?.skipToLatest()
                if isAutoMode {
                    lockedLanguage = nil
                    provisionalLanguage = nil
                    refreshActiveLanguage()
                    probeTier = 0
                    detectedLanguageText = "自动识别中…"
                    if isRunning { restartRecognition() }
                }
            } else {
                broadcastAliveSince = nil
                // 区分真停与心跳抖动：最新标记 running=false 是
                // 扩展明确写的停止；标记还开着只是心跳过期，
                // 恢复时不算重新共享（见 lastBroadcastStopWasExplicit）。
                lastBroadcastStopWasExplicit = latest.map { !$0.running } ?? true
                statusText = "共享停了，点大按钮重新开始共享"
            }
        }
    }

    // MARK: - 背景音乐识别与屏蔽（SoundAnalysis，静默降级）

    private func startMusicAnalyzer() {
        stopMusicAnalyzer()
        guard !musicAnalyzerFailed,
              let format = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: SharedConfig.sampleRate,
                channels: 1,
                interleaved: false
              ) else { return }
        do {
            let request = try SNClassifySoundRequest(classifierIdentifier: .version1)
            // 2 秒窗口、50% 重叠：约每 1 秒出一次分类结果，省电省 CPU。
            request.windowDuration = CMTime(seconds: 2, preferredTimescale: 1000)
            request.overlapFactor = 0.5
            let observer = MusicClassifyObserver()
            observer.onResult = { [weak self] music, singing, speech in
                Task { @MainActor in
                    self?.handleMusicClassification(
                        music: music, singing: singing, speech: speech)
                }
            }
            let analyzer = SNAudioStreamAnalyzer(format: format)
            try analyzer.add(request, withObserver: observer)
            musicAnalyzer = analyzer
            musicObserver = observer
            musicFramePosition = 0
            musicSamples = []
        } catch {
            // 分类器建不起来就永久降级为不屏蔽，不影响识别。
            musicAnalyzerFailed = true
            musicAnalyzer = nil
            musicObserver = nil
        }
    }

    private func stopMusicAnalyzer() {
        musicAnalyzer?.removeAllRequests()
        musicAnalyzer = nil
        musicObserver = nil
        musicSamples = []
        musicCandidateWindows = 0
        setMusicShielded(false)
    }

    /// 攒够约 1 秒（16000 采样 @16k）就送分析队列一次。
    /// 主线程只做数组追加，分析在独立队列，不增加字幕延迟。
    private func feedMusicAnalyzer(_ samples: [Int16]) {
        guard musicShieldEnabled, let analyzer = musicAnalyzer else { return }
        musicSamples.append(contentsOf: samples)
        // 分析跟不上时丢旧的，绝不无限攒。
        if musicSamples.count > 48_000 {
            musicSamples.removeFirst(musicSamples.count - 48_000)
        }
        guard musicSamples.count >= 16_000,
              let buffer = makePCMBuffer(from: musicSamples) else { return }
        musicSamples = []
        let position = musicFramePosition
        musicFramePosition += AVAudioFramePosition(buffer.frameLength)
        musicQueue.async {
            analyzer.analyze(buffer, atAudioFramePosition: position)
        }
    }

    /// 屏蔽判定（说话永远优先，宁可漏一句歌词不可挡说话）：
    /// - 最近 1.5 秒有可信识别词：无论音乐/歌唱置信度多高都不
    ///   屏蔽，且立刻解除已有屏蔽（背景音乐下说话照常翻译）；
    /// - 纯音乐窗口：音乐或歌唱 >0.7、声音分类不像说话
    ///   （speech <0.5）、且最近 1.5 秒无可信识别词，三者全满足；
    /// - 连中 2 个纯音乐窗口（约 1 秒）才真正屏蔽；
    /// - 音乐和歌唱都降到 0.5 以下也解除。
    /// 主播开口的快速恢复在 handleResult 里，不等分类窗口。
    private func handleMusicClassification(music: Double, singing: Double,
                                           speech: Double) {
        guard isRunning, musicShieldEnabled else { return }
        lastMusicConfidence = music
        lastSingingConfidence = singing
        lastSpeechSoundConfidence = speech
        let spokeRecently = Date().timeIntervalSince(lastConfidentSpeechAt) < 1.5
        if spokeRecently {
            musicCandidateWindows = 0
            setMusicShielded(false)
            return
        }
        let pureMusic = (music > 0.7 || singing > 0.7) && speech < 0.5
        if pureMusic {
            musicCandidateWindows += 1
            if musicCandidateWindows >= 2 {
                setMusicShielded(true)
            }
        } else {
            musicCandidateWindows = 0
            if music < 0.5, singing < 0.5 {
                setMusicShielded(false)
            }
        }
    }

    private func setMusicShielded(_ shielded: Bool) {
        guard shielded != isMusicShielded else { return }
        isMusicShielded = shielded
        musicShieldedSince = shielded ? Date() : nil
        if shielded {
            narrator.stop(.speech)
            // 屏蔽期间排队的待翻句作废，免得解除后翻出歌词。
            queuedTranslate = nil
            recognitionStateText = "背景音乐，已屏蔽（主播开口自动恢复）"
        } else if isRunning {
            recognitionStateText = "识别中"
            // 探测期被音乐打断过：重新探测，别拿歌词锁语言。
            if isProbing { restartRecognition() }
        }
    }

    // MARK: - Speech 识别（探测 / 锁定 / 手动）

    private var isProbing: Bool {
        isAutoMode && lockedLanguage == nil
    }

    private func startRecognition() {
        stopRecognition()
        recognitionGeneration += 1
        let generation = recognitionGeneration
        recognitionStartedAt = Date()

        let languages: [SourceLanguage]
        if isProbing {
            languages = SourceLanguage.probeTier(probeTier)
            probeStartedAt = Date()
            detectedLanguageText = "自动识别中…"
            recognitionStateText = "自动探测中（\(languages.map(\.displayName).joined(separator: "/"))）"
        } else {
            let language = effectiveTranslationLanguage
            languages = [language]
            refreshActiveLanguage()
            recognitionStateText = useOnDeviceRecognition
                ? "识别中（本机 \(language.id)）"
                : "识别中（系统自动选 \(language.id)）"
        }

        var started: [RecognitionLane] = []
        for language in languages {
            let lane = RecognitionLane(language: language)
            lane.recognizer = SFSpeechRecognizer(locale: Locale(identifier: language.id))
            guard let recognizer = lane.recognizer, recognizer.isAvailable else {
                lane.dead = true
                continue
            }
            let request = SFSpeechAudioBufferRecognitionRequest()
            request.shouldReportPartialResults = true
            // 直播是连续说话，用听写模式而不是短句搜索模式。
            request.taskHint = .dictation
            // 自动加标点：帮识别断句，半句送翻译时语义更完整、译文更准。
            request.addsPunctuation = true
            // 直播常用词提示：主播高频说的关注/礼物/欢迎等词更容易识别对。
            request.contextualStrings = Self.contextualStrings(for: language)
            // 默认不强制本机（见 useOnDeviceRecognition 说明），
            // 让系统自己选本机或云端。
            if useOnDeviceRecognition, recognizer.supportsOnDeviceRecognition {
                request.requiresOnDeviceRecognition = true
            }
            lane.request = request
            lane.task = recognizer.recognitionTask(with: request) { [weak self, weak lane] result, error in
                Task { @MainActor in
                    // 旧任务的晚到回调（取消/错误）一律忽略，
                    // 否则会把刚启动的新任务又重启掉，连环重启出不了字。
                    guard let self, let lane, self.isRunning,
                          generation == self.recognitionGeneration,
                          self.lanes.contains(where: { $0 === lane }) else { return }
                    if let result {
                        self.handleResult(result, lane: lane)
                    }
                    if let error {
                        self.handleLaneError(error as NSError, lane: lane)
                    }
                }
            }
            started.append(lane)
        }
        lanes = started

        if lanes.isEmpty {
            // 这一梯队语言苹果识别全不支持（recognizer 建不出或不可用）：
            // 自动模式直接换下一梯队，不卡死、不刷屏报错。
            if isProbing {
                if probeTier < SourceLanguage.probeTierCount - 1 {
                    probeTier += 1
                    restartRecognition()
                } else {
                    // 各梯队全不支持（极少见）：回退英文锁定出字，
                    // 15 秒无字会自动重探，不会一直错下去。
                    lockLanguage(.fallback, provisionalText: "")
                }
            } else {
                let language = languages.first ?? sourceLanguage
                recognitionStateText = "此语言暂不支持识别（\(language.displayName)）"
                statusText = "「\(language.displayName)」暂不支持，换个语言或打开自动识别"
                detectedLanguageText = "此语言暂不支持：\(language.displayName)"
            }
            return
        }

        // 重启间隙攒下的音频立刻喂给新通道，不丢话。
        if !pendingSamples.isEmpty {
            let pending = pendingSamples
            pendingSamples = []
            for lane in lanes {
                if let buffer = makePCMBuffer(from: pending) {
                    lane.request?.append(buffer)
                }
            }
        }
    }

    /// 各语言直播常用词（每语言控制在约 30 个以内，符合 contextualStrings 限制）。
    private static func contextualStrings(for language: SourceLanguage) -> [String] {
        switch language.id {
        case "en-US":
            return ["TikTok", "live stream", "follow me", "thank you guys",
                    "welcome in", "let's go", "gift", "rose", "galaxy", "lion",
                    "tap the screen", "share the live", "comment", "subscribe",
                    "shout out", "love you guys", "good morning", "good night",
                    "what's up", "come on", "amazing", "beautiful", "battle",
                    "moderator"]
        case "ja-JP":
            return ["TikTok", "ライブ配信", "フォロー", "ありがとう",
                    "いらっしゃい", "ギフト", "バラ", "コメント", "シェア",
                    "いいね", "すごい", "かわいい", "おはよう", "こんばんは",
                    "みんな", "よろしく", "頑張って", "大好き", "バトル"]
        case "ko-KR":
            return ["틱톡", "라이브", "팔로우", "감사합니다", "환영합니다",
                    "선물", "장미", "댓글", "공유", "좋아요", "대박", "예뻐요",
                    "안녕하세요", "여러분", "사랑해요", "화이팅", "배틀",
                    "들어오세요"]
        case "es-ES":
            return ["TikTok", "en vivo", "sígueme", "gracias chicos",
                    "bienvenidos", "regalo", "rosa", "comenta", "comparte",
                    "me gusta", "vamos", "increíble", "hermosa",
                    "buenas noches", "batalla", "únete"]
        case "th-TH":
            return ["TikTok", "ไลฟ์สด", "ติดตาม", "ขอบคุณค่ะ",
                    "ยินดีต้อนรับ", "ของขวัญ", "กุหลาบ", "คอมเมนต์", "แชร์",
                    "กดไลค์", "สวัสดีค่ะ", "ทุกคน", "รักนะ", "สู้ๆ"]
        case "vi-VN":
            return ["TikTok", "livestream", "theo dõi", "cảm ơn mọi người",
                    "chào mừng", "quà tặng", "hoa hồng", "bình luận",
                    "chia sẻ", "thả tim", "xin chào", "mọi người ơi",
                    "yêu mọi người", "cố lên"]
        case "fr-FR":
            return ["TikTok", "en direct", "suivez-moi", "merci à tous",
                    "bienvenue", "cadeau", "rose", "commentez", "partagez",
                    "j'aime", "allons-y", "incroyable", "bonsoir", "bataille"]
        case "de-DE":
            return ["TikTok", "Livestream", "folgt mir", "danke Leute",
                    "willkommen", "Geschenk", "Rose", "kommentiert", "teilt",
                    "gefällt mir", "los geht's", "unglaublich", "guten Abend",
                    "Battle"]
        case "id-ID":
            return ["TikTok", "live", "ikuti saya", "terima kasih",
                    "selamat datang", "hadiah", "mawar", "komentar",
                    "bagikan", "suka", "ayo", "halo semuanya",
                    "sayang kalian", "semangat"]
        case "ms-MY":
            return ["TikTok", "live", "ikut saya", "terima kasih",
                    "selamat datang", "hadiah", "bunga ros", "komen",
                    "kongsi", "suka", "jom", "halo semua",
                    "sayang korang", "semangat"]
        case "pt-BR":
            return ["TikTok", "ao vivo", "me segue", "obrigado gente",
                    "bem-vindos", "presente", "rosa", "comenta",
                    "compartilha", "curte", "vamos", "boa noite",
                    "batalha", "amo vocês"]
        case "ru-RU":
            return ["TikTok", "прямой эфир", "подпишись", "спасибо ребята",
                    "добро пожаловать", "подарок", "роза", "комментируй",
                    "поделись", "лайк", "давай", "добрый вечер",
                    "батл", "люблю вас"]
        case "ar-SA":
            return ["TikTok", "بث مباشر", "تابعوني", "شكرا لكم",
                    "أهلا وسهلا", "هدية", "وردة", "علقوا", "شاركوا",
                    "لايك", "يلا", "مساء الخير", "معركة", "أحبكم"]
        case "hi-IN":
            return ["TikTok", "लाइव", "फॉलो करो", "धन्यवाद दोस्तों",
                    "स्वागत है", "गिफ्ट", "गुलाब", "कमेंट करो",
                    "शेयर करो", "लाइक करो", "चलो", "नमस्ते",
                    "बैटल", "आपसे प्यार है"]
        case "my-MM":
            return ["TikTok", "မင်္ဂလာပါ", "ကျေးဇူးတင်ပါတယ်"]
        case "km-KH":
            return ["TikTok", "សួស្តី", "អរគុណ"]
        case "lo-LA":
            return ["TikTok", "ສະບາຍດີ", "ຂອບໃຈ"]
        case "it-IT":
            return ["TikTok", "in diretta", "seguitemi", "grazie a tutti",
                    "benvenuti", "regalo", "rosa", "commentate", "condividete",
                    "mi piace", "andiamo", "buonasera", "battaglia"]
        case "nl-NL":
            return ["TikTok", "live", "volg mij", "bedankt iedereen",
                    "welkom", "cadeau", "roos", "reageer", "deel",
                    "leuk", "kom op", "goedenavond", "battle"]
        case "tr-TR":
            return ["TikTok", "canlı yayın", "beni takip edin",
                    "herkese teşekkürler", "hoş geldiniz", "hediye", "gül",
                    "yorum yapın", "paylaşın", "beğen", "hadi", "iyi akşamlar"]
        case "pl-PL":
            return ["TikTok", "na żywo", "obserwuj mnie", "dziękuję wszystkim",
                    "witajcie", "prezent", "róża", "komentujcie", "udostępnijcie",
                    "lubię to", "chodźmy", "dobry wieczór"]
        case "uk-UA":
            return ["TikTok", "прямий ефір", "підписуйтесь", "дякую всім",
                    "ласкаво просимо", "подарунок", "троянда", "коментуйте",
                    "діліться", "лайк", "давайте", "добрий вечір"]
        default:
            return ["TikTok"]
        }
    }

    private func handleResult(_ result: SFSpeechRecognitionResult, lane: RecognitionLane) {
        let text = result.bestTranscription.formattedString
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }

        // 评分：字数 × 语言权重 × 置信度修正。置信度为 0（中间结果常见）
        // 时不惩罚，按 0.6 算；有真实置信度时高置信加分、低置信减分。
        let segments = result.bestTranscription.segments
        let confidences = segments.map(\.confidence).filter { $0 > 0 }
        let avgConfidence = confidences.isEmpty
            ? 0.6
            : Double(confidences.reduce(0, +)) / Double(confidences.count)
        lane.bestText = text
        lane.score = Double(text.count) * lane.language.probeScoreWeight
            * (0.5 + avgConfidence)

        // 可信说话证据，说话永远优先：
        // - 真实置信度 ≥0.3 且 ≥2 字；或中间结果无置信度但已
        //   识别出 ≥8 字的完整短语（中间结果置信度常为 0，
        //   只认真实置信度会攒不出证据、把说话误杀在屏蔽里）。
        // 命中即刷新说话时间并无条件立刻解除屏蔽，这句直接
        // 接着往下翻译，不看音乐/歌唱置信度。
        // 唯一窄例外（防歌词漏翻）：歌唱 >0.9 且真实置信度
        // <0.4 的低置信词不解除——纯歌唱歌词通常如此；说话
        // 置信度正常或歌唱没到 0.9 时一律解除，宁可漏一句
        // 歌词，不可挡住说话。
        let hasRealConfidence = !confidences.isEmpty
        let credibleSpeech = text.count >= 2
            && ((hasRealConfidence && avgConfidence >= 0.3)
                || (!hasRealConfidence && text.count >= 8))
        if credibleSpeech {
            let likelyLyricsOnly = lastSingingConfidence > 0.9
                && hasRealConfidence && avgConfidence < 0.4
            if !likelyLyricsOnly {
                lastConfidentSpeechAt = Date()
                if isMusicShielded {
                    musicCandidateWindows = 0
                    setMusicShielded(false)
                }
            }
        }

        if isProbing {
            // 探测期间不干等锁定：最领先那路的半句立刻上字幕翻译。
            if let leader = lanes.max(by: { $0.score < $1.score }), leader === lane {
                // 暂定语言只记 provisional：已锁定时绝不覆盖锁定语言
                // （探测期 lockedLanguage 本为 nil，这里再加一道保险）。
                if lockedLanguage == nil {
                    provisionalLanguage = lane.language
                    refreshActiveLanguage()
                }
                detectedLanguageText = "自动识别中…（暂定\(lane.language.displayName)）"
                handleRecognized(text, isFinal: false, language: lane.language,
                                 recordHistory: false)
            }
            evaluateProbeIfNeeded()
            return
        }

        lastRecognizedAt = Date()
        if result.isFinal {
            if avgConfidence < 0.25 {
                lowConfidenceFinals += 1
            } else {
                lowConfidenceFinals = 0
            }
            handleRecognized(text, isFinal: true, language: lane.language,
                             recordHistory: true)
            restartRecognition()
        } else {
            handleRecognized(text, isFinal: false, language: lane.language,
                             recordHistory: false)
        }
    }

    /// 探测判定：够强提前锁定；到时比评分锁定/换梯队/回退。
    /// 防抖：锁定后不轻易切换，只靠 15 秒无字或连续低置信重探。
    private func evaluateProbeIfNeeded() {
        guard isRunning, isProbing, !lanes.isEmpty, !isMusicShielded else { return }
        let elapsed = Date().timeIntervalSince(probeStartedAt)
        let ranked = lanes.sorted { $0.score > $1.score }
        guard let best = ranked.first else { return }
        let secondScore = ranked.count > 1 ? ranked[1].score : 0

        // 提前锁定：探了 3.5 秒以上、领先明显，不等满 7 秒。
        if elapsed >= 3.5, best.score >= 18,
           best.score >= secondScore * 1.6 + 6 {
            lockLanguage(best.language, provisionalText: best.bestText)
            return
        }
        guard elapsed >= probeSeconds else { return }

        if best.score >= 8 {
            lockLanguage(best.language, provisionalText: best.bestText)
        } else if probeTier < SourceLanguage.probeTierCount - 1 {
            probeTier += 1
            switch probeTier {
            case 1:
                recognitionStateText = "自动探测中（换泰/越/印尼/马来）"
            case 2:
                recognitionStateText = "自动探测中（换法/德/葡/俄/阿/印地/缅/高棉/老挝）"
            case 3:
                recognitionStateText = "自动探测中（换意/荷/土/波兰/乌克兰/瑞典/挪威/丹麦）"
            default:
                recognitionStateText = "自动探测中（换芬兰/捷克/希腊/希伯来/波斯/乌尔都/孟加拉/泰米尔）"
            }
            restartRecognition()
        } else if lastAudibleAt != nil,
                  Date().timeIntervalSince(lastAudibleAt ?? .distantPast) < probeSeconds {
            // 各梯队都探不出但确实有声音：先按手动兜底语言锁定出字，
            // 15 秒无字会自动重探，不会一直错下去。
            lockLanguage(sourceLanguage, provisionalText: "")
        } else {
            // 没声音就别乱锁：回到第一梯队继续等主播开口。
            probeTier = 0
            restartRecognition()
        }
    }

    private func lockLanguage(_ language: SourceLanguage, provisionalText: String) {
        lockedLanguage = language
        provisionalLanguage = nil
        lockedAt = Date()
        lastRecognizedAt = Date()
        lowConfidenceFinals = 0
        refreshActiveLanguage()
        detectedLanguageText = "已锁定：\(language.displayName)→中文"
        recognitionStateText = "识别中（已锁定\(language.displayName) \(language.id)）"
        // 锁定瞬间把已识别的半句立刻翻出来，不等下一句。
        if !provisionalText.isEmpty {
            lastTranslatedSource = ""
            handleRecognized(provisionalText, isFinal: false,
                             language: language, recordHistory: false)
        }
        restartRecognition()
    }

    /// 锁定后重探条件：有声音但 15 秒没出字，或锁定满 30 秒后
    /// 连续 3 句低置信定稿（疑似主播换了语言）。
    private func checkRelockIfNeeded() {
        guard isRunning, isAutoMode, lockedLanguage != nil else { return }
        let now = Date()
        let audibleRecently = lastAudibleAt.map {
            now.timeIntervalSince($0) < 5
        } ?? false
        let silentTooLong = audibleRecently
            && now.timeIntervalSince(lastRecognizedAt) > relockSilenceSeconds
        let lowConfidence = lowConfidenceFinals >= 3
            && now.timeIntervalSince(lockedAt) > 30
        guard silentTooLong || lowConfidence else { return }
        lockedLanguage = nil
        provisionalLanguage = nil
        refreshActiveLanguage()
        probeTier = 0
        lowConfidenceFinals = 0
        detectedLanguageText = "自动识别中…"
        recognitionStateText = "没听清，重新自动识别语言"
        restartRecognition()
    }

    /// 单路错误分类。诊断行必须带 domain+code 原文，
    /// 1.1 只显示「识别出错」真机上根本定位不了。
    /// 常见码（Apple 文档/社区一致口径）：
    /// - 1110：没识别到说话（静音/噪音），不是故障，快速重启继续听；
    /// - 102/300：本机识别资源没装好，关本机强制；
    /// - 201：Siri/听写被关，明示去设置，慢速重试；
    /// - 301：请求被取消（多半是自己重启），忽略；
    /// - 1100：上一个实例还没结束，退避久一点。
    /// 探测时单路出错只废掉这一路，其余路继续比；全废才整体重启。
    private func handleLaneError(_ error: NSError, lane: RecognitionLane) {
        let tag = "\(error.domain) \(error.code)"
        if error.code == 301 { return }
        if isProbing {
            lane.dead = true
            lane.request = nil
            if error.code == 201 {
                recognitionStateText = "Siri/听写没开，识别用不了（\(tag)）：去设置打开 Siri 和听写"
            }
            if lanes.allSatisfy({ $0.dead }) {
                if error.code != 201, probeTier < SourceLanguage.probeTierCount - 1 {
                    // 这一梯队全废（多半语言不支持）：换下一梯队，
                    // 不在同一梯队连环重启刷屏。
                    probeTier += 1
                    restartRecognition()
                } else {
                    restartRecognitionThrottled(delay: error.code == 201 ? 5 : 0.5)
                }
            }
            return
        }
        switch error.code {
        case 1110:
            recognitionStateText = "正在听（暂时没识别到说话，\(tag)）"
            restartRecognitionThrottled(delay: 0.1)
        case 102, 300:
            useOnDeviceRecognition = false
            recognitionStateText = "本机识别资源没就绪，改系统自动选（\(tag)）"
            restartRecognitionThrottled(delay: 0.25)
        case 201:
            recognitionStateText = "Siri/听写没开，识别用不了（\(tag)）：去设置打开 Siri 和听写"
            restartRecognitionThrottled(delay: 5)
        case 1100:
            recognitionStateText = "识别重启中（上一个还没结束，\(tag)）"
            restartRecognitionThrottled(delay: 1.5)
        default:
            recognitionStateText = "识别出错，重启中（\(tag)）"
            restartRecognitionThrottled(delay: 0.5)
        }
    }

    private func restartRecognition() {
        guard isRunning else { return }
        lastRecognitionRestartAt = Date()
        startRecognition()
    }

    /// 出错重启退避：距上次重启太近就等够 delay 再重启（下限 0.25 秒，
    /// 旧版下限 1 秒，出错后字幕至少断 1 秒），避免连环重启撞 1100。
    /// 等待期间音频由 pump 攒进 pendingSamples，不丢。
    private func restartRecognitionThrottled(delay: TimeInterval) {
        guard isRunning else { return }
        // 先停掉出错的任务，pump 才会把音频攒起来而不是喂给死请求。
        stopRecognition()
        recognitionGeneration += 1
        let elapsed = Date().timeIntervalSince(lastRecognitionRestartAt)
        let wait = max(delay, 0.25 - elapsed)
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            guard let self, self.isRunning, self.lanes.isEmpty else { return }
            self.restartRecognition()
        }
    }

    private func stopRecognition() {
        for lane in lanes {
            lane.request?.endAudio()
            lane.task?.cancel()
            lane.request = nil
            lane.task = nil
        }
        lanes = []
    }

    // MARK: - 自动换句与自动清空

    /// 停顿换句 + 静默清空，音频泵每 20ms 检查一次。
    /// 屏蔽背景音乐时不跑：窗里是「背景音乐，已屏蔽」提示，
    /// 清空字幕会把提示顶掉。
    private func checkSentenceTiming() {
        guard isRunning, !isMusicShielded,
              !lastFullRecognizedText.isEmpty else { return }
        let silence = Date().timeIntervalSince(lastTextChangeAt)
        if silence >= subtitleRetentionSeconds {
            // 停说话超过保留时长（默认约 4 秒）：原文+中文自动清空（窗里显示淡字
            // 「正在听…」），评论区不受影响。在途翻译作废，
            // 免得清空后旧译文又冒出来。
            guard !originalText.isEmpty
                || (speechTranslationEnabled && !translatedText.isEmpty)
            else { return }
            // 记下被清掉的全文：同一代次同一句 partial 再回来
            // 不许复活（见 silenceClearedText 说明），原文中文同清。
            silenceClearedText = lastFullRecognizedText
            silenceClearedGeneration = recognitionGeneration
            silenceClearedLanguageID = activeLanguage.id
            originalText = ""
            translatedText = speechTranslationEnabled
                ? "" : "主播说话翻译已关闭"
            lastTranslatedSource = ""
            displayedTranslationSource = ""
            queuedTranslate = nil
            translationHintText = ""
            // 在途翻译不取消（取消会毒化 session），回来后因
            // 原文已清空会被判过期丢弃，不盖「正在听…」。
            publishSubtitle()
        } else if silence >= pauseSegmentSeconds,
                  consumedSentencePrefix != lastFullRecognizedText {
            // 停顿约 1.2 秒：记下旧句为已消费基线。旧句先留着
            // 给用户看完，主播再开口时只显示基线后面的新话。
            consumedSentencePrefix = lastFullRecognizedText
            consumedGeneration = recognitionGeneration
            consumedLanguageID = activeLanguage.id
        }
    }

    /// 翻译看门狗（10Hz 检查）：原文还在、中文空着、没在途也没
    /// 排队，就补翻当前句。单飞队列正常时很少触发，只兜底。
    private func checkTranslationWatchdog() {
        // 在途卡死兜底：超时竞速正常 6 秒一轮、最多三轮兜底，
        // 超过 25 秒还没回来就是真卡死，强清标记立刻重翻当前句。
        if let inFlight = translateInFlightSource,
           Date().timeIntervalSince(translateInFlightSince) > 25 {
            translationGeneration += 1
            translateInFlightSource = nil
            queuedTranslate = nil
            lastTranslationError = "翻译失败：在途卡死已强清（\(inFlight.prefix(20))…）"
            translationDiagnosticText = lastTranslationError
            if isRunning, speechTranslationEnabled, !originalText.isEmpty {
                requestTranslation(originalText, isFinal: false,
                                   language: displayedLanguage,
                                   recordHistory: false)
            }
            return
        }
        guard isRunning, speechTranslationEnabled, !isMusicShielded,
              !originalText.isEmpty,
              translatedText.isEmpty || displayedTranslationSource != originalText,
              translateInFlightSource == nil, queuedTranslate == nil,
              // 只留一个极短的防打满间隔：失败后约半秒内自动重试，
              // 没有 3 秒冷却；主播说新话走识别回调立刻送翻，
              // 不经过这里、不用等。
              Date().timeIntervalSince(lastTranslateAttemptAt) >= 0.5
        else { return }
        requestTranslation(originalText, isFinal: false,
                           language: displayedLanguage, recordHistory: false)
    }

    /// 识别停滞看门狗（10Hz 检查，动作有冷却）：
    /// - 通道全没了/全是死请求超过 2.5 秒：立刻重建；
    /// - 共享有声音、主播在说，但原文 9 秒没更新：识别器
    ///   大概率死了（任务上限/静默结束没回调），自动重启，
    ///   重启间隙音频攒着不丢；
    /// - 背景音乐屏蔽超过 20 秒：强制放行一轮重新判定，
    ///   防误判一直不抓主播说话（纯音乐会很快重新屏蔽）。
    private func checkRecognitionWatchdog() {
        guard isRunning else { return }
        let now = Date()
        if isMusicShielded, let since = musicShieldedSince,
           now.timeIntervalSince(since) > 20 {
            musicCandidateWindows = 0
            setMusicShielded(false)
            recognitionStateText = "屏蔽太久，已放行重新判定"
        }
        let hasLiveLane = lanes.contains { $0.request != nil && !$0.dead }
        if !hasLiveLane {
            if lanesEmptySince == nil { lanesEmptySince = now }
            if let since = lanesEmptySince,
               now.timeIntervalSince(since) > 2.5,
               now.timeIntervalSince(lastRecognitionWatchdogAt) > 5 {
                lastRecognitionWatchdogAt = now
                lanesEmptySince = nil
                recognitionStateText = "识别通道没了，自动重建"
                restartRecognition()
            }
            return
        }
        lanesEmptySince = nil
        guard !isMusicShielded, isBroadcastRunning,
              let audibleAt = lastAudibleAt,
              now.timeIntervalSince(audibleAt) < 3,
              now.timeIntervalSince(lastTextChangeAt) > 9,
              now.timeIntervalSince(recognitionStartedAt) > 9,
              now.timeIntervalSince(lastRecognitionWatchdogAt) > 10
        else { return }
        lastRecognitionWatchdogAt = now
        // 重置计时，重启后给新识别器一个完整窗口再判定。
        lastTextChangeAt = now
        recognitionStateText = "原文停更，自动重启识别"
        restartRecognition()
    }

    /// 从累积全文切出当前句：先去掉停顿基线之前的旧句，
    /// 再按句末标点切最后一句，最后超长只留尾部。
    private func currentSentence(from rawText: String,
                                 language: SourceLanguage) -> String {
        var text = rawText
        if consumedGeneration != recognitionGeneration
            || consumedLanguageID != language.id {
            // 识别任务重启/探测换路：全文重新累积，旧基线作废。
            consumedSentencePrefix = ""
            consumedGeneration = recognitionGeneration
            consumedLanguageID = language.id
        }
        if !consumedSentencePrefix.isEmpty {
            if text.hasPrefix(consumedSentencePrefix) {
                text = String(text.dropFirst(consumedSentencePrefix.count))
            } else if text.count > consumedSentencePrefix.count,
                      Self.commonPrefixLength(text, consumedSentencePrefix)
                          >= consumedSentencePrefix.count * 3 / 5 {
                // 旧句尾部被 partial 修正过、前缀对不齐：
                // 按基线长度切，再跳到下一个词界，避免半个词开头。
                let cut = text.index(text.startIndex,
                                     offsetBy: consumedSentencePrefix.count)
                var suffix = String(text[cut...])
                if let space = suffix.firstIndex(of: " "),
                   suffix.distance(from: suffix.startIndex, to: space) <= 12 {
                    suffix = String(suffix[suffix.index(after: space)...])
                }
                text = suffix
            } else {
                // 全文比基线还短或面目全非：识别器已重新开始，
                // 整段就是新句。
                consumedSentencePrefix = ""
            }
        }
        text = Self.afterLastSentenceTerminator(text)
        text = Self.tailAtWordBoundary(
            text,
            maxChars: Self.usesNoSpaceScript(text)
                ? maxSentenceCharsNoSpace : maxSentenceChars)
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 取最后一个句末标点之后的新句。标点在句尾（后面没新话）
    /// 时整句保留，等下一句开始再换。缩写（Mr. 等）和小数
    /// （3.5）不算句末；英文句号后须跟空格+大写/数字才切，
    /// 防 e.g. 这类误切——没切到的靠停顿和超长兜底。
    private static func afterLastSentenceTerminator(_ text: String) -> String {
        let terminators: Set<Character> = [".", "!", "?", "。", "！", "？", "…"]
        let abbreviations: Set<String> = [
            "mr", "mrs", "ms", "dr", "st", "vs", "etc", "prof", "sr", "jr",
        ]
        var cutIndex: String.Index?
        var index = text.startIndex
        while index < text.endIndex {
            let char = text[index]
            let next = text.index(after: index)
            if terminators.contains(char), next < text.endIndex {
                let rest = text[next...]
                    .trimmingCharacters(in: .whitespaces)
                if rest.count >= 2 {
                    let isCJKTerminator = char == "。" || char == "！" || char == "？"
                    let first = rest.first!
                    let prevIsDigit = index > text.startIndex
                        && text[text.index(before: index)].isNumber
                    let wordBefore = text[..<index]
                        .split(separator: " ").last.map(String.init) ?? ""
                    let isAbbreviation = char == "."
                        && abbreviations.contains(wordBefore.lowercased())
                    let boundaryOK = isCJKTerminator
                        || first.isUppercase || first.isNumber
                        || usesNoSpaceScript(String(first))
                    if boundaryOK, !isAbbreviation,
                       !(prevIsDigit && first.isNumber) {
                        cutIndex = next
                    }
                }
            }
            index = next
        }
        guard let cutIndex else { return text }
        return String(text[cutIndex...])
            .trimmingCharacters(in: .whitespaces)
    }

    /// 超长只显示最后部分，在词界断开不切半个词。
    /// 不重启识别任务强制新句：重启有丢话和撞错风险，
    /// 显示/翻译都已只用尾部，累积全文不再影响字幕。
    private static func tailAtWordBoundary(_ text: String,
                                           maxChars: Int) -> String {
        guard text.count > maxChars else { return text }
        var tail = String(text.suffix(maxChars))
        if let space = tail.firstIndex(of: " "),
           tail.distance(from: tail.startIndex, to: space) <= 20 {
            tail = String(tail[tail.index(after: space)...])
        }
        return tail.trimmingCharacters(in: .whitespaces)
    }

    /// 中日韩/泰/老挝/高棉/缅甸等无空格文字判定（超长上限更小）。
    private static func usesNoSpaceScript(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            (0x4E00...0x9FFF).contains(scalar.value)   // 汉字
                || (0x3040...0x30FF).contains(scalar.value) // 日文假名
                || (0xAC00...0xD7AF).contains(scalar.value) // 韩文
                || (0x0E00...0x0E7F).contains(scalar.value) // 泰文
                || (0x0E80...0x0EFF).contains(scalar.value) // 老挝文
                || (0x1780...0x17FF).contains(scalar.value) // 高棉文
                || (0x1000...0x109F).contains(scalar.value) // 缅甸文
        }
    }

    private static func commonPrefixLength(_ a: String, _ b: String) -> Int {
        var count = 0
        for (x, y) in zip(a, b) {
            guard x == y else { break }
            count += 1
        }
        return count
    }

    private func handleRecognized(
        _ text: String,
        isFinal: Bool,
        language: SourceLanguage,
        recordHistory: Bool
    ) {
        // 背景音乐屏蔽中：不更新字幕、不翻译、不记历史。
        // 识别本身照常跑，主播开口靠 handleResult 立刻解除。
        guard !isMusicShielded else { return }
        // 静默清空过的同一句（同代次同语言）不许复活：识别器
        // 静音时反复回同一 partial，顶回来只会被泵立刻再清掉
        // 并作废翻译，中文永远出不来。任务重启后同文是新话，
        // 按新开口处理并刷新静默计时。
        let isSilenceClearedText = !silenceClearedText.isEmpty
            && text == silenceClearedText
        if isSilenceClearedText,
           silenceClearedGeneration == recognitionGeneration,
           silenceClearedLanguageID == language.id {
            return
        }
        // 自动换句：入参是整段累积文本，先切出当前这一句，
        // 显示和翻译都只用它，旧句不再堆着、也不反复重翻长串。
        if text != lastFullRecognizedText || isSilenceClearedText {
            lastFullRecognizedText = text
            lastTextChangeAt = Date()
            silenceClearedText = ""
        }
        // 锁定后源语言以锁定为准：旧通道/暂定路的晚到回调
        // 不许把送翻语言带偏（锁定英文却用马来文翻的根源之一）。
        let language = isAutoMode && lockedLanguage != nil
            ? effectiveTranslationLanguage : language
        let sentence = currentSentence(from: text, language: language)
        guard !sentence.isEmpty else { return }
        // 换新句绝不先清旧中文：旧译文留到新译文到达再直接替换。
        // 旧版这里清成空白等翻译，连续说话就是字-空-字闪烁。
        if sentence != originalText {
            originalText = sentence
        }
        displayedLanguage = language
        let nextRecognitionState = isProbing
            ? "自动探测中（已出字）"
            : "识别中（已出字）"
        if nextRecognitionState != recognitionStateText {
            recognitionStateText = nextRecognitionState
        }
        // 2.9 退回 2.6：半句一出立刻送翻，不等滑杆、不攒句。
        // 单飞队列保证同一时刻只翻一句、期间只留最新一句排队，
        // 绝不取消在途翻译——取消在途翻译正是中文不落地的根因。
        if sentence == displayedTranslationSource, !translatedText.isEmpty {
            return
        }
        // 主播翻译关掉时只保留原文，不送翻、不排队。
        guard speechTranslationEnabled else { return }
        requestTranslation(sentence, isFinal: isFinal,
                           language: language,
                           recordHistory: recordHistory)
    }

    /// 译文上屏（2.9 退回 2.6）：新译文一到立刻替换当前一句，
    /// 没有最短显示稳定器、没有额外等待。防闪靠的是「保留当前
    /// 一句、下一句接上再换」：换句时绝不先清成空白，旧译文
    /// 一直留到新译文到达这一刻才被换掉。
    private func showTranslation(source: String, translated: String, isFinal: Bool = false) {
        guard translated != translatedText || source != displayedTranslationSource else {
            return
        }
        // 朗读只读真正的新句或定稿句：半句修正不反复读，
        // 同一句去重在朗读器里。开关关着什么都不读。
        let isNextSentence = displayedTranslationSource.isEmpty
            || (!source.hasPrefix(displayedTranslationSource)
                && !displayedTranslationSource.hasPrefix(source))
        let shouldNarrate = speechNarrationEnabled
            && speechTranslationEnabled && !isMusicShielded
            && (isNextSentence || isFinal)
        translatedText = translated
        displayedTranslationSource = source
        publishSubtitle()
        if shouldNarrate {
            // 朗读异步触发：先上屏，下一拍再读，朗读的文本清理/
            // 选音再慢也不拖字幕。触发时再核一遍开关状态。
            let rate = effectiveNarrationRate
            Task { @MainActor [weak self] in
                guard let self, self.speechNarrationEnabled,
                      self.speechTranslationEnabled,
                      !self.isMusicShielded else { return }
                self.narrator.speakSpeech(translated, rate: rate)
            }
        }
    }

    // MARK: - Translation 翻译（iOS 26 本机翻译，单飞队列）

    /// 送翻入口：缓存命中直接上屏；在途就只留最新一句排队；
    /// 空闲立刻开翻。任何情况都不取消在途翻译、不复用 session。
    private func requestTranslation(
        _ text: String,
        isFinal: Bool,
        language: SourceLanguage,
        recordHistory: Bool
    ) {
        guard speechTranslationEnabled else { return }
        // 入口再统一一次：排队/看门狗带进来的旧语言一律纠正为
        // 当前生效语言（锁定优先），送翻、缓存、诊断同源。
        let language = effectiveTranslationLanguage
        let cacheKey = "\(language.translationCode)|\(text)"
        if let cached = translationCache[cacheKey] {
            if text == originalText || originalText.hasPrefix(text) {
                showTranslation(source: text, translated: cached, isFinal: isFinal)
                lastTranslatedSource = text
                lastTranslationError = ""
                translationDiagnosticText =
                    "主播翻译正常（\(language.displayName)→中文）"
                if isFinal, recordHistory {
                    appendHistory(original: text, translated: cached)
                }
                publishSubtitle()
            }
            return
        }
        // 2.9 退回 2.6：无失败冷却、无送翻节流。空闲立刻开翻；
        // 在途时只留最新一句排队，在途一完成立刻翻它。
        guard translateInFlightSource == nil else {
            queuedTranslate = (text, language, isFinal, recordHistory)
            return
        }
        startTranslation(text, isFinal: isFinal,
                         language: language, recordHistory: recordHistory)
    }

    private func startTranslation(
        _ text: String,
        isFinal: Bool,
        language: SourceLanguage,
        recordHistory: Bool
    ) {
        translateInFlightSource = text
        translateInFlightSince = Date()
        translationDiagnosticText =
            "主播翻译中…（\(language.displayName)→中文）"
        lastTranslateAttemptAt = Date()
        lastTranslatedSource = text
        translationGeneration += 1
        let generation = translationGeneration
        Task { @MainActor [weak self] in
            guard let self else { return }
            var lastError: Error?
            var gaveUpForNewer = false
            _ = gaveUpForNewer
            // 三级兜底（真机：识别出英文/法文原文、中文完全空白，
            // 评论却偶尔能译——指定源语言那条路失败了）：
            // 1. 锁定/暂定语言；2. 系统自动检测原文语言
            //    （NLLanguageRecognizer，等价 source=nil 的判定，
            //    installedSource 初始化不接受 nil 源）；
            // 3. 英文。每级全新 session，绝不取消、绝不复用。
            // 语言包没下载/配对不支持会立刻失败，兜底马上接上；
            // 超时才等满时限，且有更新排队句就让位不堵最新字幕。
            var codes: [String] = [language.translationCode]
            if let detected = Self.detectedTranslationCode(of: text),
               !codes.contains(detected) {
                codes.append(detected)
            }
            if !codes.contains("en") { codes.append("en") }
            for (index, code) in codes.enumerated() {
                do {
                    // 优先用界面 .translationTask 的系统会话
                    // （语言包已 prepare），没有/语言对不上才
                    // 新建 installedSource 会话兜底。
                    let translated: String
                    if code == self.taskTranslationSourceCode,
                       let session = self.taskTranslationSession {
                        translated = try await Self.translateOnce(
                            text, session: session,
                            timeout: index == 0
                                ? self.translateTimeoutSeconds : 4)
                    } else {
                        translated = try await Self.translateOnce(
                            text, sourceCode: code,
                            timeout: index == 0
                                ? self.translateTimeoutSeconds : 4)
                    }
                    guard generation == self.translationGeneration else { return }
                    self.finishTranslation(
                        text: text, translated: translated, error: nil,
                        language: language, isFinal: isFinal,
                        recordHistory: recordHistory)
                    return
                } catch {
                    lastError = error
                    if let queued = self.queuedTranslate,
                       queued.text != text {
                        gaveUpForNewer = true
                        break
                    }
                }
            }
            guard generation == self.translationGeneration else { return }
            self.finishTranslation(
                text: text, translated: nil, error: lastError,
                language: language, isFinal: isFinal,
                recordHistory: recordHistory,
                // 让位给新句也算失败证据：旧版不计数，
                // 连续说话时每轮超时都被新句让位吞掉，
                // 连败永远不累积、重试小字永远不出现（真机空白无提示）。
                countFailure: true)
        }
    }

    /// 自动检测原文语言码（兜底用）：判不出或判成中文返回 nil。
    private static func detectedTranslationCode(of text: String) -> String? {
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        guard var code = recognizer.dominantLanguage?.rawValue else {
            return nil
        }
        if code == "tl" { code = "fil" }
        if code.hasPrefix("zh") { return nil }
        // 只保留语言主码（en-US -> en），Translation 按语言配对。
        code = String(code.split(separator: "-").first ?? Substring(code))
        return code.isEmpty ? nil : code
    }

    private func finishTranslation(
        text: String,
        translated: String?,
        error: Error?,
        language: SourceLanguage,
        isFinal: Bool,
        recordHistory: Bool,
        countFailure: Bool = true
    ) {
        translateInFlightSource = nil
        // 翻译途中用户关掉主播翻译：结果直接丢弃，不盖关闭提示，
        // 也不再接着翻排队句。
        guard speechTranslationEnabled else {
            queuedTranslate = nil
            return
        }
        // 这句还相关吗：原文没变、或原文是它的后续半句（主播还在
        // 说同一句）都上屏——译文比原文旧半个词也比没有强，
        // 排队句马上会刷新。原文已换新句/已清空则丢弃不盖字幕。
        // 原文已换新句时，这句译文仍比更旧的显示译文新，
        // 可以先上屏等排队的新句译文替换；只有静默清空
        // （原文为空）才丢弃，防旧译文复活。
        let stillRelevant = !originalText.isEmpty
        if let translated {
            if translationCache.count > 200 { translationCache.removeAll() }
            translationCache["\(language.translationCode)|\(text)"] = translated
            lastTranslationError = ""
            consecutiveTranslationFailures = 0
            translationHintText = ""
            translationDiagnosticText =
                "主播翻译正常（\(language.displayName)→中文）"
            // 缓存命中已把更新的译文上屏时，旧在途结果不许盖回去。
            if stillRelevant,
               text == originalText || lastTranslatedSource == text
                || displayedTranslationSource != originalText {
                showTranslation(source: text, translated: translated, isFinal: isFinal)
                if isFinal, recordHistory {
                    appendHistory(original: text, translated: translated)
                }
                publishSubtitle()
            }
        } else if stillRelevant, countFailure {
            // 失败绝不把失败文案当大字译文上屏（真机：
            // 「翻译失败：超时」顶掉中文大字）。保留上一句中文，
            // 没上一句就留空，原因只进诊断/检查小字，自动重试。
            let reason = Self.translationErrorText(error)
            consecutiveTranslationFailures += 1
            let lockDesc = isAutoMode
                ? (lockedLanguage.map { "已锁定\($0.displayName)" }
                   ?? "自动探测中（暂定\(language.displayName)）")
                : "手动\(language.displayName)"
            lastTranslationError =
                "\(reason)（\(lockDesc)，连续失败 \(consecutiveTranslationFailures) 次）"
            translationDiagnosticText = lastTranslationError
            languagePackText = reason
            // 中文还空着且连败：小字提示原因，不无限空白无声。
            if translatedText.isEmpty, consecutiveTranslationFailures >= 1 {
                translationHintText = "翻译重试中：\(reason.replacingOccurrences(of: "翻译失败：", with: ""))"
            }
            // 连败 3 次：锁定语言/语言包大概率错了，解锁重探自愈，
            // 不要死锁在错语言上。20 秒冷却防连环重启识别。
            if consecutiveTranslationFailures >= 3, isAutoMode,
               Date().timeIntervalSince(lastLanguageResetAt) > 20 {
                lastLanguageResetAt = Date()
                consecutiveTranslationFailures = 0
                lockedLanguage = nil
                provisionalLanguage = nil
                refreshActiveLanguage()
                probeTier = 0
                lowConfidenceFinals = 0
                detectedLanguageText = "自动识别中…"
                recognitionStateText = "翻译连败，重新自动识别语言"
                if isRunning { restartRecognition() }
            }
            // 失败句不算已送翻、无冷却：新半句立刻送，
            // 同一句看门狗约半秒内自动重试。
            if lastTranslatedSource == text { lastTranslatedSource = "" }
        }
        // 接着翻排队句（只翻最新一句）；排队句已被更新的原文
        // 超过、或没排队但原文已长过刚翻完这句，就直接翻当前
        // 原文，保证主播停顿时最后一句中文是完整的。
        let queued = queuedTranslate
        queuedTranslate = nil
        guard isRunning, !isMusicShielded, !originalText.isEmpty,
              originalText != text else { return }
        if let queued, queued.text == originalText {
            requestTranslation(queued.text, isFinal: queued.isFinal,
                               language: queued.language,
                               recordHistory: queued.recordHistory)
        } else if translated != nil || queued != nil {
            requestTranslation(originalText, isFinal: false,
                               language: displayedLanguage,
                               recordHistory: false)
        }
    }

    /// 一次翻译：全新 session，源语言用语言码（en 不是 en-US，
    /// Translation 框架按语言配对，地区码反而可能配不上），
    /// 目标简体中文。语言包下载由界面 translationTask 的
    /// prepareTranslation 负责，这里只用已下载的包。
    /// 超时用竞速实现：超时直接放弃这一轮（不取消 session 任务，
    /// 它自己结束即可），上层换全新 session 重试。
    private nonisolated static func translateOnce(
        _ text: String, sourceCode: String, timeout: TimeInterval
    ) async throws -> String {
        let session = TranslationSession(
            installedSource: Locale.Language(identifier: sourceCode),
            target: Locale.Language(identifier: "zh-Hans")
        )
        return try await translateOnce(text, session: session,
                                       timeout: timeout)
    }

    private nonisolated static func translateOnce(
        _ text: String, session: TranslationSession,
        timeout: TimeInterval
    ) async throws -> String {
        return try await withCheckedThrowingContinuation { continuation in
            let box = ResumeOnce(continuation)
            Task {
                do {
                    let response = try await session.translate(text)
                    box.resume(returning: response.targetText)
                } catch {
                    box.resume(throwing: error)
                }
            }
            Task {
                try? await Task.sleep(
                    nanoseconds: UInt64(timeout * 1_000_000_000))
                box.resume(throwing: TranslationTimeoutError())
            }
        }
    }

    private struct TranslationTimeoutError: Error {}

    /// continuation 只许 resume 一次的竞速盒子。
    private final class ResumeOnce: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<String, Error>?
        init(_ continuation: CheckedContinuation<String, Error>) {
            self.continuation = continuation
        }
        func resume(returning value: String) {
            lock.lock(); let cont = continuation; continuation = nil; lock.unlock()
            cont?.resume(returning: value)
        }
        func resume(throwing error: Error) {
            lock.lock(); let cont = continuation; continuation = nil; lock.unlock()
            cont?.resume(throwing: error)
        }
    }

    private static func translationErrorText(_ error: Error?) -> String {
        guard let error else { return "翻译失败：未知原因" }
        if error is TranslationTimeoutError {
            return "翻译失败：超时（语言包可能没下载好）"
        }
        if TranslationError.notInstalled ~= error {
            return "翻译失败：语言包未下载（联网等它下完再试）"
        }
        if TranslationError.unsupportedLanguagePairing ~= error
            || TranslationError.unsupportedSourceLanguage ~= error
            || TranslationError.unsupportedTargetLanguage ~= error {
            return "翻译失败：这个语言暂不支持翻中文"
        }
        if TranslationError.alreadyCancelled ~= error {
            return "翻译失败：会话被取消（已自动换新重试）"
        }
        let ns = error as NSError
        return "翻译失败：\(ns.domain) \(ns.code)"
    }

    private func appendHistory(original: String, translated: String) {
        if history.first?.original == original { return }
        history.insert(
            SubtitleEntry(original: original, translated: translated, date: Date()),
            at: 0
        )
        if history.count > 20 {
            history.removeLast(history.count - 20)
        }
    }

    private var lastPublishedOriginal: String?
    private var lastPublishedTranslated: String?
    private func publishSubtitle() {
        // 同值不重复写共享 defaults，减主线程写盘。
        guard originalText != lastPublishedOriginal
                || translatedText != lastPublishedTranslated else { return }
        lastPublishedOriginal = originalText
        lastPublishedTranslated = translatedText
        let defaults = SharedConfig.sharedDefaults
        defaults?.set(originalText, forKey: SharedConfig.subtitleOriginalKey)
        defaults?.set(translatedText, forKey: SharedConfig.subtitleTranslatedKey)
        defaults?.set(Date().timeIntervalSince1970, forKey: SharedConfig.subtitleUpdatedAtKey)
    }
}
