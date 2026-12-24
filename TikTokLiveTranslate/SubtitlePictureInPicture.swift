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

    /// 画在字幕帧上的中文基准字号（中档窗 720x432），
    /// 长句在此基础上自动缩小，窗大小档位再乘缩放系数。
    var translatedPointSize: CGFloat {
        switch self {
        case .small: return 40
        case .medium: return 48
        case .large: return 56
        }
    }
}

/// 字幕窗大小四档（设置里选，记住上次选择）。
/// 改的是字幕帧宽高比：小档是矮条横窗、更不挡画面，
/// 特大档接近方形、字最大。飘在 TikTok 上还能双指捏合缩放，
/// 系统画中画本身支持，没有代码拦它（requiresLinearPlayback
/// 只隐藏快进快退控件，不影响缩放）。
enum SubtitleWindowSize: String, CaseIterable, Identifiable {
    case small = "小"
    case medium = "中"
    case large = "大"
    case extraLarge = "特大"

    var id: String { rawValue }

    /// 字幕帧尺寸：宽固定 720，靠高度改窗的形状和占屏面积。
    var frameSize: CGSize {
        switch self {
        case .small: return CGSize(width: 720, height: 288)       // 2.5:1 矮条
        case .medium: return CGSize(width: 720, height: 432)      // 5:3 现状
        case .large: return CGSize(width: 720, height: 540)       // 4:3
        case .extraLarge: return CGSize(width: 720, height: 720)  // 1:1
        }
    }

    /// 主 App 右下角源窗预览尺寸，和帧同比例，避免黑边。
    var sourceViewSize: CGSize {
        switch self {
        case .small: return CGSize(width: 180, height: 72)
        case .medium: return CGSize(width: 180, height: 108)
        case .large: return CGSize(width: 180, height: 135)
        case .extraLarge: return CGSize(width: 160, height: 160)
        }
    }

    /// 帧内字号缩放：小档字相应小但仍可读，大档字更大。
    var fontScale: CGFloat {
        switch self {
        case .small: return 0.82
        case .medium: return 1.0
        case .large: return 1.12
        case .extraLarge: return 1.25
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
/// 2026-12-24 03:49 真机（2.0 build5）：共享、自动跳 TikTok、PiP 窗飘出
/// 都正常，主 App 内中文字幕/原文/屏幕评论翻译全正常，唯独 PiP 窗内
/// 全黑无字（源窗预览同样是黑的）。2.1 针对黑窗逐项修：
/// 1. timebase 必须先赋给 displayLayer，再设时间和速率。旧版赋值前
///    设好，赋值后可能被系统重置/暂停，timebase 停在原地，而帧 PTS
///    用主机时钟不断变大，帧被判成“未来帧”永远不显示，只剩黑底。
///    新版 PTS 直接取 timebase 当前时间，并给每帧加 DisplayImmediately
///    附件，绕过按时间戳排期，喂进去立刻显示。
/// 2. 像素缓冲改走 CVPixelBufferPool，带 IOSurface + Metal 兼容属性。
///    PiP 窗由系统进程合成，没有 IOSurface 的缓冲跨进程传不过去，
///    窗里就是黑的。背景改不透明（旧版 alpha 0.95）。
/// 3. enqueue 前查 isReadyForMoreMediaData。旧版启动时连喂三帧、
///    字幕更新又高频直喂，层没准备好时喂帧会把层打进 failed，
///    之后喂什么都不显示。新版没准备好就合并待喂、稍后补喂，
///    文字更新限频约 10 帧/秒并带尾帧补喂。
/// 4. 每帧从池里取新缓冲，不再重复 enqueue 同一个缓存 buffer
///    （同一 buffer 反复呈现可能被合成器当成同一帧不刷新）。
/// 5. 心跳帧 0.5 秒一帧（旧版 1 秒），文本没变也喂新帧保活。
/// 6. 窗改宽屏矮条 720x288（2.5:1），旧版 640x360 窗占半屏。
/// 8. 2.3 真机（build7）：中文只有一行被省略号截断、后面出不来。
///    帧高加到 720x432（5:3），中文最多 3 行换行完整显示、长句
///    自动缩小字号、实在超长显示尾部；原文最多 2 行、评论每条
///    最多 2 行，全部不用省略号截断。
/// 7. 诊断加帧计数/最后一帧时间/层状态/丢帧数，收在诊断小字区。
@MainActor
final class SubtitlePictureInPicture: NSObject, ObservableObject {
    @Published private(set) var isActive = false
    /// 用户亲手点小窗左上 × 关掉后为 true（真机 2026-12-24：
    /// 点「重新开始」小窗自动打开，手动关掉后切桌面/其他软件
    /// 又自己跳出来）。手动关了就保持关：切桌面、切其他 App、
    /// 回前台、共享心跳恢复都不许自动再飘；只有用户点
    /// 「飘出字幕窗」/「打开 TikTok」/「重新开始」、重新开始
    /// 共享或冷启动（共享+翻译都在跑）才清掉。不持久化，
    /// App 重启后不挡窗。
    /// 程序自己关的（停止翻译/共享断开/改尺寸重启）不设它。
    @Published private(set) var userClosedWindow = false
    /// 字幕窗状态一句话：未启动/启动中/已飘出/启动失败+原因。
    @Published private(set) var stateText = "字幕窗未启动"
    /// 帧诊断一句话：已喂帧数、最后一帧时间、显示层状态、丢帧数。
    /// 只在心跳时刷新（0.5 秒一次），避免高频触发界面重绘。
    @Published private(set) var frameDiagnosticText = "字幕窗帧：还没喂过"
    /// 音频会话诊断：类别 + 激活是否成功，诊断行显示。
    @Published private(set) var audioSessionText = "音频会话未激活"
    /// 主播说话翻译是否显示。关掉时保留原文和固定布局，
    /// 中文区只显示关闭提示；评论区不受影响。
    @Published private(set) var speechTranslationEnabled: Bool =
        UserDefaults.standard.object(forKey: "settings.speechTranslation")
            as? Bool ?? true
    /// 屏幕评论翻译是否显示。关掉时整区（分隔线/标签/评论）
    /// 都不画，但保留原高度，说话区不上下跳。
    @Published private(set) var screenTranslationEnabled: Bool =
        UserDefaults.standard.object(forKey: "settings.screenText")
            as? Bool ?? true

    /// 字号三档和双语开关，记住上次选择。
    @Published var fontSize: SubtitleFontSize {
        didSet {
            UserDefaults.standard.set(fontSize.rawValue, forKey: "settings.subtitleFontSize")
            enqueueFrame()
        }
    }
    @Published var bilingual: Bool {
        didSet {
            UserDefaults.standard.set(bilingual, forKey: "settings.bilingual")
            enqueueFrame()
        }
    }
    /// 小窗背景不透明度 0.35~1：往左更透、少挡直播画面，
    /// 往右更实、字更清楚。拖动立刻重渲染并记住。
    @Published var backgroundOpacity: Double {
        didSet {
            let clamped = min(max(backgroundOpacity, 0.35), 1)
            if clamped != backgroundOpacity {
                backgroundOpacity = clamped
                return
            }
            // 拖滑杆每帧写盘+强制渲染整帧会卡：写盘防抖，
            // 渲染走 20 帧/秒限频+尾帧，停手画面必达最新透明度。
            scheduleOpacityPersist(clamped)
            displayLayer.backgroundColor = UIColor.clear.cgColor
            enqueueFrame()
        }
    }
    private var opacityPersistTask: Task<Void, Never>?
    private func scheduleOpacityPersist(_ value: Double) {
        opacityPersistTask?.cancel()
        opacityPersistTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled else { return }
            UserDefaults.standard.set(
                value, forKey: "settings.subtitleBackgroundOpacity")
        }
    }

    /// 评论显示条数 1/2/3，默认 2。改完立刻按新条数显示；
    /// 评论引擎保留最多 3 条，调大时已有第三条能马上出来。
    @Published var commentLineLimit: Int {
        didSet {
            let clamped = min(max(commentLineLimit, 1), 3)
            if clamped != commentLineLimit {
                commentLineLimit = clamped
                return
            }
            UserDefaults.standard.set(clamped,
                                      forKey: "settings.commentLineLimit")
            currentScreenLines = Array(currentScreenLines.prefix(clamped))
            enqueueFrame(force: true)
        }
    }
    /// 字幕窗大小四档，记住上次选择。改档立刻生效：
    /// 重建像素缓冲池、按新尺寸重渲染；小窗正飘着且软件在前台
    /// （在设置里调档时必然前台）就自动重启一次小窗换新比例，
    /// 不用用户手动关开。后台不重启，免得启动被系统拒，
    /// 新尺寸帧照常喂，下次飘出就是新大小。
    @Published var windowSize: SubtitleWindowSize {
        didSet {
            guard windowSize != oldValue else { return }
            UserDefaults.standard.set(windowSize.rawValue, forKey: "settings.subtitleWindowSize")
            if !isCustomWindowSize { applyWindowSize() }
        }
    }
    /// 自定义小窗宽高（帧像素）：设置里两个滑杆独立连续调整，
    /// 宽度 480~900、高度 240~900。滑杆一动就切到自定义，
    /// 停手约 0.5 秒后才真正换帧尺寸并重启小窗（防抖，
    /// 不拖一下重启一下）。数值持久保存，下次记住。
    @Published var windowWidth: Double {
        didSet { customWindowSizeChanged() }
    }
    @Published var windowHeight: Double {
        didSet { customWindowSizeChanged() }
    }
    /// 当前是不是自定义宽高（false 时用四档预设）。
    @Published private(set) var isCustomWindowSize: Bool
    /// 同步预设数值到滑杆时抑制自定义切换。
    private var suppressCustomSwitch = false
    /// 防重入：customWindowSizeChanged 里钳制宽高会给
    /// windowWidth/windowHeight 赋值，赋值又触发各自 didSet
    /// 再进本函数，宽高互相触发无限递归爆栈闪退
    /// （2.4 真机拖滑杆闪退根因）。重入时直接返回。
    private var isHandlingCustomSizeChange = false

    /// 目标帧尺寸（滑杆/预设当前指向的尺寸，预览按它显示比例）。
    var targetFrameSize: CGSize {
        guard isCustomWindowSize else { return windowSize.frameSize }
        // 钳制+取整+防非有限值，帧尺寸永远合法整数。
        let width = windowWidth.isFinite ? windowWidth : 720
        let height = windowHeight.isFinite ? windowHeight : 432
        return CGSize(
            width: min(max(width.rounded(), 480), 900),
            height: min(max(height.rounded(), 240), 900)
        )
    }
    /// 源窗预览尺寸：和目标帧同比例，装进 180x160 框内。
    var sourceViewSize: CGSize {
        let target = targetFrameSize
        let scale = min(180 / target.width, 160 / target.height)
        return CGSize(
            width: max(60, target.width * scale),
            height: max(36, target.height * scale)
        )
    }
    /// 当前尺寸说明，设置里预览框下显示。
    var windowSizeText: String {
        let target = targetFrameSize
        let name = isCustomWindowSize ? "自定义" : windowSize.rawValue
        return "\(name) \(Int(target.width))×\(Int(target.height))"
    }

    /// 选四档预设快捷：退出自定义，滑杆数值同步到预设，立刻生效。
    func selectWindowPreset(_ preset: SubtitleWindowSize) {
        let wasCustom = isCustomWindowSize
        isCustomWindowSize = false
        UserDefaults.standard.set(false, forKey: "settings.subtitleWindowCustom")
        suppressCustomSwitch = true
        windowWidth = Double(preset.frameSize.width)
        windowHeight = Double(preset.frameSize.height)
        suppressCustomSwitch = false
        if windowSize != preset {
            windowSize = preset // didSet 里 applyWindowSize
        } else if wasCustom {
            applyWindowSize()
        }
    }

    private func customWindowSizeChanged() {
        guard !suppressCustomSwitch, !isHandlingCustomSizeChange else { return }
        isHandlingCustomSizeChange = true
        defer { isHandlingCustomSizeChange = false }
        // 钳制+取整；只在数值真变了才赋值，避免无谓触发 didSet。
        // 拖滑杆时这里只更新数值/预览/持久化，真正换帧尺寸
        // 等停手防抖后 applyWindowSize，拖动过程绝不重建缓冲池。
        let clampedWidth = min(max(windowWidth.rounded(), 480), 900)
        let clampedHeight = min(max(windowHeight.rounded(), 240), 900)
        if windowWidth != clampedWidth { windowWidth = clampedWidth }
        if windowHeight != clampedHeight { windowHeight = clampedHeight }
        if !isCustomWindowSize { isCustomWindowSize = true }
        // 拖宽高滑杆每帧写 3 次 UserDefaults 会卡：
        // 数值/预览立刻更新，写盘合并到停手防抖时一次写完。
        scheduleCustomWindowApply()
    }

    /// 滑杆防抖：停手 0.5 秒后换新帧尺寸并重启小窗换比例。
    private func scheduleCustomWindowApply() {
        customApplyTask?.cancel()
        customApplyTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard let self, !Task.isCancelled else { return }
            self.customApplyTask = nil
            UserDefaults.standard.set(true, forKey: "settings.subtitleWindowCustom")
            UserDefaults.standard.set(self.windowWidth,
                                      forKey: "settings.subtitleWindowWidth")
            UserDefaults.standard.set(self.windowHeight,
                                      forKey: "settings.subtitleWindowHeight")
            self.applyWindowSize()
        }
    }
    /// 字幕窗角落显示的语言标签，如「自动→中文」「已锁定英文→中文」。
    var languageLabel: String = "自动→中文" {
        didSet {
            if languageLabel != oldValue { enqueueFrame() }
        }
    }

    private let displayLayer = AVSampleBufferDisplayLayer()
    private var pipController: AVPictureInPictureController?
    private var heartbeatTimer: Timer?
    private var currentOriginal = ""
    private var currentTranslated = ""
    /// 翻译连败小字提示：中文还空着时在中文区小字显示原因，
    /// 不无限空白；译文一到自动不显示。
    private var translationHint = ""

    func setTranslationHint(_ hint: String) {
        guard hint != translationHint else { return }
        translationHint = hint
        enqueueFrame()
    }
    /// 屏幕评论翻译，最新在前最多 2 条，只显示在下区「屏幕评论」小字区。
    private var currentScreenLines: [String] = []
    private var startRetryCount = 0
    /// 是否有一次启动请求还没成功（失败后靠它继续重试，
    /// 不再靠 stateText 前缀判断——delegate 失败回调会覆盖 stateText）。
    private var pendingStart = false
    /// 这次关闭是我们主动停的（停止翻译/共享断开），
    /// delegate 回调时不要误报「被 TikTok 小窗顶掉」。
    private var expectedStop = false
    private var retryTask: Task<Void, Never>?
    private var possibleObservation: NSKeyValueObservation?
    /// 最近一次启动失败的错误原文（domain+code），诊断行显示。
    private var lastStartError = ""
    /// 帧时间戳必须单调递增，记上一个防系统判不可播放。
    private var lastFramePTS = CMTime.invalid
    /// 显示层的时间基准，赋值给 layer 后再设时间/速率（见文件头说明）。
    private var timebase: CMTimebase?
    /// 像素缓冲池：IOSurface 背书，PiP 跨进程合成才拿得到画面。
    private var pixelBufferPool: CVPixelBufferPool?
    /// 帧计数与丢帧计数，诊断用。
    private var enqueuedFrameCount = 0
    private var droppedFrameCount = 0
    private var lastFrameDate: Date?
    /// 系统给 PiP 窗的实际渲染尺寸，诊断用。
    private var renderSizeText = "未知"
    /// 文字更新限频：距上次喂帧太近时合并，稍后补喂尾帧。
    private var lastEnqueueDate = Date.distantPast
    private var trailingEnqueueTask: Task<Void, Never>?
    /// 上一帧内容签名：心跳/重复更新内容没变就不重喂同画面，
    /// 防同帧反复喂入造成一闪一闪。force 只绕限频，不绕去重；
    /// 启动/改尺寸/层失败恢复时清签名强制补帧。
    private var lastFrameSignature = ""

    /// 已生效的字幕帧尺寸。滑杆拖动时先只改目标尺寸，
    /// 防抖到期 applyWindowSize 才把 applied 切过去，
    /// 避免缓冲池和帧尺寸对不上。
    private var appliedFrameSize: CGSize
    private var frameSize: CGSize { appliedFrameSize }
    private var customApplyTask: Task<Void, Never>?
    /// 帧内字号缩放：预设用档位系数，自定义按面积比开方，
    /// 窄矮窗字小一点塞得下，宽高窗字更大，上下限防极端。
    private var frameFontScale: CGFloat {
        if !isCustomWindowSize { return windowSize.fontScale }
        let ratio = (appliedFrameSize.width * appliedFrameSize.height) / (720 * 432)
        return min(max(sqrt(ratio), 0.72), 1.3)
    }
    /// 改档自动重启小窗的延迟任务；停止翻译时取消，免得关了又飘出来。
    private var resizeRestartTask: Task<Void, Never>?

    override init() {
        let savedSize = UserDefaults.standard.string(forKey: "settings.subtitleFontSize")
        fontSize = SubtitleFontSize(rawValue: savedSize ?? "") ?? .medium
        bilingual = UserDefaults.standard.object(forKey: "settings.bilingual") as? Bool ?? true
        backgroundOpacity = min(max(
            UserDefaults.standard.object(
                forKey: "settings.subtitleBackgroundOpacity") as? Double ?? 1,
            0.35), 1)
        commentLineLimit = min(max(
            UserDefaults.standard.object(
                forKey: "settings.commentLineLimit") as? Int ?? 2,
            1), 3)
        let savedWindow = UserDefaults.standard.string(forKey: "settings.subtitleWindowSize")
        let preset = SubtitleWindowSize(rawValue: savedWindow ?? "") ?? .medium
        windowSize = preset
        let savedWidth = UserDefaults.standard.object(
            forKey: "settings.subtitleWindowWidth") as? Double
        let savedHeight = UserDefaults.standard.object(
            forKey: "settings.subtitleWindowHeight") as? Double
        let initialWidth = min(max(savedWidth ?? Double(preset.frameSize.width), 480), 900)
        let initialHeight = min(max(savedHeight ?? Double(preset.frameSize.height), 240), 900)
        let initialCustom = UserDefaults.standard.bool(
            forKey: "settings.subtitleWindowCustom")
        windowWidth = initialWidth
        windowHeight = initialHeight
        isCustomWindowSize = initialCustom
        appliedFrameSize = initialCustom
            ? CGSize(width: initialWidth, height: initialHeight)
            : preset.frameSize
        super.init()
        displayLayer.videoGravity = .resizeAspect
        // 背景透明度由帧本身的 alpha 决定，层底必须透明，
        // 否则不透明层底会把半透明字幕窗重新垫成黑窗。
        displayLayer.backgroundColor = UIColor.clear.cgColor
        displayLayer.isOpaque = false
        displayLayer.contentsScale = UIScreen.main.scale
        // 必须给 displayLayer 一个 timebase，画中画才认它在“播放”。
        // 顺序不能错：先把 timebase 赋给 layer，再设时间和速率。
        // 旧版赋值前设好，赋值后被系统重置，帧全成了未来帧（黑窗根因）。
        var created: CMTimebase?
        CMTimebaseCreateWithSourceClock(
            allocator: kCFAllocatorDefault,
            sourceClock: CMClockGetHostTimeClock(),
            timebaseOut: &created
        )
        if let created {
            timebase = created
            displayLayer.controlTimebase = created
            syncTimebase()
        }
        makePixelBufferPool()
    }

    /// 把 timebase 时间对齐主机时钟并以 1 倍速走。
    /// 启动、系统恢复播放、层失败重置后都要重新对齐，
    /// 防止 timebase 被系统暂停后帧又变成未来帧。
    private func syncTimebase() {
        guard let timebase else { return }
        CMTimebaseSetTime(timebase, time: CMClockGetTime(CMClockGetHostTimeClock()))
        CMTimebaseSetRate(timebase, rate: 1.0)
        // 时间基准跳变后旧 PTS 作废，下一帧重新起算（仍保持单调由
        // DisplayImmediately 兜底，不靠 PTS 排期）。
        lastFramePTS = .invalid
    }

    private func makePixelBufferPool() {
        let poolAttrs: [String: Any] = [
            kCVPixelBufferPoolMinimumBufferCountKey as String: 4,
        ]
        let bufferAttrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: Int(frameSize.width),
            kCVPixelBufferHeightKey as String: Int(frameSize.height),
            // IOSurface 是关键：PiP 窗在系统进程里合成，
            // 没有 IOSurface 的缓冲传不过去，窗内全黑。
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
        ]
        var pool: CVPixelBufferPool?
        CVPixelBufferPoolCreate(
            kCFAllocatorDefault,
            poolAttrs as CFDictionary,
            bufferAttrs as CFDictionary,
            &pool
        )
        pixelBufferPool = pool
    }

    /// 把 displayLayer 挂到界面上（画中画要求源 layer 在视图层级里）。
    func attach(to view: UIView) {
        if displayLayer.superlayer !== view.layer {
            displayLayer.removeFromSuperlayer()
            // makeUIView 时 view 尺寸常为零，零尺寸源层会让
            // isPictureInPicturePossible 一直为 false、启动直接失败。
            displayLayer.frame = view.bounds.isEmpty
                ? CGRect(origin: .zero, size: sourceViewSize)
                : view.bounds
            view.layer.addSublayer(displayLayer)
        }
        prepareController()
        lastFrameSignature = ""
        enqueueFrame(force: true)
    }

    func layout(in view: UIView) {
        guard !view.bounds.isEmpty else { return }
        // 源层必须和源视图同尺寸且完整可见，不能为零、不能被裁掉。
        if displayLayer.frame != view.bounds {
            displayLayer.frame = view.bounds
        }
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
        // 但手动关过小窗后必须关掉这个自动开关：手动关只是把窗
        // 收回内嵌源窗，开关还开着的话一切到桌面/其他软件，
        // 系统就把内嵌播放自动转成画中画，窗又自己跳出来
        // （真机视频根因）。明确点飘出/重新开始时 start() 再打开。
        controller.canStartPictureInPictureAutomaticallyFromInline = !userClosedWindow
        // 直播式字幕没有快进快退，线性播放隐藏多余控件。
        controller.requiresLinearPlayback = true
        pipController = controller
        // possible 一变 true（源层可见、帧就绪、别的画中画让位），
        // 有待启动请求就立刻启动，不用干等重试定时器。
        possibleObservation = controller.observe(
            \.isPictureInPicturePossible, options: [.new]
        ) { [weak self] _, change in
            guard change.newValue == true else { return }
            Task { @MainActor in
                guard let self, self.pendingStart, !self.isActive,
                      !self.userClosedWindow else { return }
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
    /// clearManualClose=true 只给明确操作用：用户点「飘出字幕窗」/
    /// 「打开 TikTok」/「重新开始」、重新开始共享（停→开边沿）、
    /// 冷启动第一次检查、改尺寸程序重启。其余自动调用（回前台、
    /// 心跳恢复、切桌面/其他软件）一律默认 false，手动关过就
    /// 直接返回，绝不自己再飘。
    func start(clearManualClose: Bool = false) {
        guard isSupported else {
            stateText = "这台手机不支持画中画字幕窗"
            return
        }
        if clearManualClose { userClosedWindow = false }
        guard !userClosedWindow else {
            pendingStart = false
            retryTask?.cancel()
            retryTask = nil
            pipController?.canStartPictureInPictureAutomaticallyFromInline = false
            stateText = "字幕窗已手动关闭，点「飘出字幕窗」或「打开 TikTok」带窗过去"
            return
        }
        // 明确要飘了，把切后台自动进画中画打开（手动关时关掉过）。
        pipController?.canStartPictureInPictureAutomaticallyFromInline = true
        pendingStart = true
        expectedStop = false
        startRetryCount = 0
        lastStartError = ""
        startHeartbeat()
        if isActive {
            pendingStart = false
            stateText = "字幕窗已飘出"
            lastFrameSignature = ""
            enqueueFrame(force: true)
            return
        }
        attemptStart()
    }

    /// 真正尝试启动一次：音频会话激活、timebase 对齐、喂一帧、
    /// 查 possible 和前台状态，都满足才 start；不满足隔 1 秒重试
    /// （最多约 20 次，覆盖关 TikTok 小窗、共享弹窗刚关 scene
    /// 还没活跃等情况）。旧版这里连喂三帧，容易把层打进 failed。
    private func attemptStart() {
        // 重试链也要过手动关闭门控：启动重试期间用户关了窗，
        // 不许重试把窗又飘出来。
        guard pendingStart, !isActive, !userClosedWindow else { return }
        activateAudioSession()
        prepareController()
        syncTimebase()
        lastFrameSignature = ""
        enqueueFrame(force: true)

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

    /// 关闭字幕窗：停止翻译、共享断开时自动调用，
    /// 小窗立刻消失，不留空窗。启动重试/心跳一并停掉，
    /// 免得关了又被重试链重新飘出来。
    /// 改档生效：新尺寸帧立刻喂；小窗正飘着且在前台就自动
    /// 重启一次换新宽高比（系统对已飘出窗口的比例变更不保证
    /// 立刻跟随，重启最稳）。重启走正常 start 链路，
    /// 停止翻译会取消这个任务，不会关了又自己飘出来。
    private func applyWindowSize() {
        let target = targetFrameSize
        // 尺寸不合法就保持旧尺寸，绝不带着坏尺寸重建缓冲池。
        guard target.width >= 480, target.width <= 900,
              target.height >= 240, target.height <= 900 else { return }
        appliedFrameSize = target
        makePixelBufferPool()
        lastFrameSignature = ""
        enqueueFrame(force: true)
        guard isActive,
              UIApplication.shared.applicationState == .active else { return }
        expectedStop = true
        pipController?.stopPictureInPicture()
        resizeRestartTask?.cancel()
        resizeRestartTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 700_000_000)
            guard let self, !Task.isCancelled else { return }
            self.resizeRestartTask = nil
            // 改尺寸是程序重启（重启前窗正飘着），不是手动关闭，
            // 必须恢复飘出，不受手动关闭门控影响。
            self.start(clearManualClose: true)
        }
    }

    func stop() {
        customApplyTask?.cancel()
        customApplyTask = nil
        resizeRestartTask?.cancel()
        resizeRestartTask = nil
        pendingStart = false
        expectedStop = true
        retryTask?.cancel()
        retryTask = nil
        trailingEnqueueTask?.cancel()
        trailingEnqueueTask = nil
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil
        // 程序关窗（停止翻译/共享断开）：不设手动关闭标记，
        // 下次明确开始/重新共享照常飘；但关掉切后台自动开关，
        // 免得停了之后切走又被系统自动转成画中画飘出来。
        pipController?.canStartPictureInPictureAutomaticallyFromInline = false
        pipController?.stopPictureInPicture()
        stateText = userClosedWindow
            ? "字幕窗已手动关闭，点「飘出字幕窗」或「打开 TikTok」带窗过去"
            : "字幕窗已关闭"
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

    /// 设置开关立刻同步到小窗，不用重启或重新飘窗。
    func setSpeechTranslationEnabled(_ enabled: Bool) {
        guard enabled != speechTranslationEnabled else { return }
        speechTranslationEnabled = enabled
        enqueueFrame(force: true)
    }

    func setScreenTranslationEnabled(_ enabled: Bool) {
        guard enabled != screenTranslationEnabled else { return }
        screenTranslationEnabled = enabled
        if !enabled { currentScreenLines = [] }
        enqueueFrame(force: true)
    }

    /// 新字幕到了就立刻刷一帧（限频合并，尾帧不丢）。
    func update(original: String, translated: String) {
        // 不显示任何占位字（用户要求删掉「正在听/翻译中」）：
        // 没译文中文区留空，译文到了直接显示；失败原因照常显示。
        let next = translated
        // 文字没变就不渲染新帧（原文/译文两个 onChange 会重复触发）。
        guard original != currentOriginal || next != currentTranslated else { return }
        currentOriginal = original
        currentTranslated = next
        enqueueFrame()
    }

    /// 屏幕文字翻译更新（评论/标题），显示在字幕窗下区小字。
    func updateScreen(lines: [String]) {
        let trimmed = screenTranslationEnabled
            ? Array(lines.prefix(commentLineLimit)) : []
        guard trimmed != currentScreenLines else { return }
        currentScreenLines = trimmed
        enqueueFrame()
    }

    /// 每 0.5 秒补一帧心跳帧，防止系统觉得“视频停了”把画中画收掉，
    /// 也保证窗内始终有最新画面。文本没变也渲染新帧喂进去。
    private func startHeartbeat() {
        heartbeatTimer?.invalidate()
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.enqueueFrame(force: true)
                self.refreshFrameDiagnostic()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        heartbeatTimer = timer
    }

    private func refreshFrameDiagnostic() {
        let statusText: String
        switch displayLayer.status {
        case .unknown: statusText = "未知"
        case .rendering: statusText = "正常显示中"
        case .failed:
            if let error = displayLayer.error {
                let nsError = error as NSError
                statusText = "失败（\(nsError.domain) \(nsError.code)）"
            } else {
                statusText = "失败"
            }
        @unknown default: statusText = "未知状态"
        }
        let lastText: String
        if let lastFrameDate {
            let formatter = DateFormatter()
            formatter.dateFormat = "HH:mm:ss"
            lastText = formatter.string(from: lastFrameDate)
        } else {
            lastText = "无"
        }
        let next = "字幕窗帧：已喂 \(enqueuedFrameCount) 帧 · 最后一帧 \(lastText) · 显示层\(statusText) · 丢帧 \(droppedFrameCount) · 窗渲染尺寸 \(renderSizeText)"
        // 同值不赋值，防心跳每 0.5 秒触发整界面重渲染。
        if next != frameDiagnosticText { frameDiagnosticText = next }
    }

    /// 喂一帧字幕画面。force=true 时无视限频（心跳、启动、设置变更）；
    /// 普通文字更新限频约 20 帧/秒，太密的合并成尾帧补喂，不丢最新字。
    private func enqueueFrame(force: Bool = false) {
        let signature = [
            bilingual ? currentOriginal : "",
            currentTranslated,
            translationHint,
            currentScreenLines.joined(separator: "\u{1}"),
            languageLabel,
            speechTranslationEnabled ? "speech-on" : "speech-off",
            screenTranslationEnabled ? "screen-on" : "screen-off",
            fontSize.rawValue,
            "\(Int((backgroundOpacity * 100).rounded()))",
            "\(commentLineLimit)",
            "\(Int(frameSize.width))x\(Int(frameSize.height))",
            "\(frameFontScale)",
        ].joined(separator: "\u{2}")
        // 内容完全相同（心跳帧/重复 onChange）不重渲染不重喂。
        if signature == lastFrameSignature,
           displayLayer.status != .failed {
            return
        }
        let now = Date()
        if !force, now.timeIntervalSince(lastEnqueueDate) < 0.05 {
            scheduleTrailingEnqueue()
            return
        }
        lastEnqueueDate = now

        // 层进 failed 后喂什么都白喂：先记错误，再 flush 重置，
        // timebase 重新对齐，然后继续喂这一帧。
        if displayLayer.status == .failed {
            if let error = displayLayer.error {
                let nsError = error as NSError
                lastStartError = "显示层失败 \(nsError.domain) \(nsError.code)"
            }
            // 只 flush 不移除当前画面：flushAndRemoveImage 会先
            // 变空白再等下一帧，本身就是一次闪烁。
            displayLayer.flush()
            syncTimebase()
            lastFrameSignature = ""
        }

        // 层没准备好时硬喂会把层打进 failed（黑窗帮凶）。
        // 没准备好就合并待喂，0.05 秒后补喂最新画面。
        guard displayLayer.isReadyForMoreMediaData else {
            droppedFrameCount += 1
            scheduleTrailingEnqueue()
            return
        }

        guard let pixelBuffer = SubtitleRenderer.render(
            original: bilingual ? currentOriginal : "",
            translated: currentTranslated,
            translationHint: translationHint,
            screenLines: currentScreenLines,
            speechTranslationEnabled: speechTranslationEnabled,
            screenTranslationEnabled: screenTranslationEnabled,
            languageLabel: speechTranslationEnabled ? languageLabel : "翻译已关闭",
            backgroundOpacity: CGFloat(backgroundOpacity),
            commentLineLimit: commentLineLimit,
            fontSize: fontSize,
            fontScale: frameFontScale,
            size: frameSize,
            pool: pixelBufferPool
        ) else {
            droppedFrameCount += 1
            return
        }

        var formatDescription: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescriptionOut: &formatDescription
        )
        guard let formatDescription else {
            droppedFrameCount += 1
            return
        }

        // PTS 取 timebase 当前时间（和 layer 同一基准），且单调递增。
        // 旧版 PTS 用主机时钟、timebase 又可能被赋值重置，两边对不上，
        // 帧被判未来帧不显示。再加 DisplayImmediately 附件双保险：
        // 不按时间戳排期，喂进去立刻上屏。
        var pts = timebase.map { CMTimebaseGetTime($0) }
            ?? CMClockGetTime(CMClockGetHostTimeClock())
        if lastFramePTS.isValid, CMTimeCompare(pts, lastFramePTS) <= 0 {
            pts = CMTimeAdd(lastFramePTS, CMTime(value: 1, timescale: 30))
        }
        lastFramePTS = pts
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 2),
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
        guard status == noErr, let sampleBuffer else {
            droppedFrameCount += 1
            return
        }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(
            sampleBuffer, createIfNecessary: true
        ) as? [NSMutableDictionary], let first = attachments.first {
            first.setObject(
                true as NSNumber,
                forKey: kCMSampleAttachmentKey_DisplayImmediately as NSString
            )
        }

        displayLayer.enqueue(sampleBuffer)
        lastFrameSignature = signature
        enqueuedFrameCount += 1
        lastFrameDate = Date()
    }

    /// 合并待喂：0.05 秒后喂最新画面（限频尾帧 / 层未就绪补喂共用）。
    private func scheduleTrailingEnqueue() {
        guard trailingEnqueueTask == nil else { return }
        trailingEnqueueTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 50_000_000)
            guard let self, !Task.isCancelled else { return }
            self.trailingEnqueueTask = nil
            lastFrameSignature = ""
            self.enqueueFrame(force: true)
        }
    }
}

extension SubtitlePictureInPicture: AVPictureInPictureControllerDelegate {
    nonisolated func pictureInPictureControllerDidStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        Task { @MainActor in
            self.isActive = true
            self.userClosedWindow = false
            self.pendingStart = false
            self.retryTask?.cancel()
            self.stateText = "字幕窗已飘出"
            // 窗刚飘出立刻补一帧，窗里马上是最新字幕而不是占位黑。
            self.syncTimebase()
            lastFrameSignature = ""
            self.enqueueFrame(force: true)
            self.refreshFrameDiagnostic()
        }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        Task { @MainActor in
            // 被 TikTok 小窗顶掉或手动关掉都要明示，给一键恢复入口；
            // 我们主动停的（停止翻译/共享断开）只报已关闭，不误报。
            let wasActive = self.isActive
            self.isActive = false
            if self.expectedStop {
                // 程序自己关的（停止翻译/共享断开/改尺寸重启）：
                // 不设手动关闭标记，该恢复时照常恢复。
                self.expectedStop = false
                self.stateText = "字幕窗已关闭"
            } else if wasActive {
                // 窗正飘着、没有程序关闭标记却停了 = 用户点 ×
                // 手动关闭（或被系统/TikTok 小窗顶掉，同等对待）。
                // 记住手动关闭：停掉一切自动恢复链，并关掉切后台
                // 自动进画中画，否则切桌面/其他软件窗又跳出来。
                // 只有点「飘出字幕窗」/「重新开始」/重新共享才再飘。
                self.userClosedWindow = true
                self.pendingStart = false
                self.retryTask?.cancel()
                self.retryTask = nil
                self.resizeRestartTask?.cancel()
                self.resizeRestartTask = nil
                self.pipController?
                    .canStartPictureInPictureAutomaticallyFromInline = false
                self.stateText = "字幕窗已手动关闭，点「飘出字幕窗」或「打开 TikTok」带窗过去"
            }
            self.refreshFrameDiagnostic()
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
            self.refreshFrameDiagnostic()
            if self.pendingStart, !self.userClosedWindow {
                self.scheduleStartRetry()
            }
        }
    }
}

extension SubtitlePictureInPicture: AVPictureInPictureSampleBufferPlaybackDelegate {
    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        setPlaying playing: Bool
    ) {
        // 系统恢复播放时 timebase 可能被暂停过，重新对齐并补帧。
        guard playing else { return }
        Task { @MainActor in
            self.syncTimebase()
            lastFrameSignature = ""
            self.enqueueFrame(force: true)
        }
    }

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
    ) {
        let text = "\(newRenderSize.width)x\(newRenderSize.height)"
        Task { @MainActor in
            self.renderSizeText = text
            self.refreshFrameDiagnostic()
        }
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        skipByInterval skipInterval: CMTime,
        completion completionHandler: @escaping () -> Void
    ) {
        completionHandler()
    }
}

/// 把字幕画成一帧图片：不透明深色底，上区标「主播说的话」大号中文
/// + 原文小字，细线分隔，下区标「屏幕评论」小字淡字最多 2 条，
/// 两区彻底分开不混排（没有评论时下区不占地方）。
/// 帧尺寸随大小档位变（中档 720x432），排版按尺寸缩放。
/// 所有文字换行显示完整、长句自动
/// 缩小字号、实在超长显示尾部，绝不省略号截断（2.3 修）。
enum SubtitleRenderer {
    static func render(
        original: String,
        translated: String,
        translationHint: String = "",
        screenLines: [String],
        speechTranslationEnabled: Bool,
        screenTranslationEnabled: Bool,
        languageLabel: String,
        backgroundOpacity: CGFloat,
        commentLineLimit: Int,
        fontSize: SubtitleFontSize,
        fontScale: CGFloat,
        size: CGSize,
        pool: CVPixelBufferPool?
    ) -> CVPixelBuffer? {
        // 尺寸守卫：非有限/太小直接放弃这一帧，不崩。
        guard size.width.isFinite, size.height.isFinite,
              size.width >= 320, size.height >= 180 else { return nil }
        // 优先从池里取 IOSurface 缓冲；池不可用时直创同属性缓冲。
        var pixelBuffer: CVPixelBuffer?
        if let pool {
            CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pixelBuffer)
        }
        if pixelBuffer == nil {
            let attrs: [String: Any] = [
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
                kCVPixelBufferMetalCompatibilityKey as String: true,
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
            guard status == kCVReturnSuccess else { return nil }
        }
        guard let pixelBuffer else { return nil }
        // 缓冲实际尺寸和目标帧尺寸对不上（池还是旧尺寸）就放弃
        // 这一帧，等新池建好心跳帧补上，避免按错尺寸写内存。
        guard CVPixelBufferGetWidth(pixelBuffer) == Int(size.width),
              CVPixelBufferGetHeight(pixelBuffer) == Int(size.height)
        else { return nil }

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

        // 先清掉缓冲池旧帧：背景半透明时不清会透出上一帧残影。
        context.clear(CGRect(origin: .zero, size: size))
        // 背景：深灰，透明度按设置（默认不透明），
        // 克制纯色加顶部一条极细高光，像一块高级玻璃屏，不发光。
        UIColor(red: 0.055, green: 0.055, blue: 0.065,
                alpha: min(max(backgroundOpacity, 0.35), 1)).setFill()
        UIBezierPath(rect: CGRect(origin: .zero, size: size)).fill()
        UIColor(white: 1, alpha: 0.10 * min(max(backgroundOpacity, 0.35), 1)).setFill()
        UIBezierPath(rect: CGRect(x: 0, y: 0, width: size.width, height: 1)).fill()

        // 窄窗边距收一点，给文字多留宽度。
        let padding: CGFloat = min(28, max(16, size.width * 0.04))
        let textWidth = size.width - padding * 2
        // 布局随窗高缩放（中档 432 为基准 1.0），极端高矮钳住，
        // 免得标签区被压没或撑太开；字号缩放由调用方按面积给。
        let layoutScale = min(max(size.height / 432, 0.55), 1.6)

        // 上区标签「主播说的话」左对齐，语言标签靠右，都是小字灰色。
        // 一眼分清：大字是主播说的话，下区小字才是屏幕评论。
        let labelAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: 19 * fontScale, weight: .semibold),
            .foregroundColor: UIColor(white: 0.55, alpha: 1),
        ]
        ((speechTranslationEnabled ? "主播说的话" : "主播原文") as NSString).draw(
            at: CGPoint(x: padding, y: 14 * layoutScale),
            withAttributes: labelAttrs
        )
        let langStyle = NSMutableParagraphStyle()
        langStyle.alignment = .right
        let langAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: 19 * fontScale, weight: .medium),
            .foregroundColor: UIColor(white: 0.40, alpha: 1),
            .paragraphStyle: langStyle,
        ]
        (languageLabel as NSString).draw(
            with: CGRect(x: padding, y: 14 * layoutScale, width: textWidth, height: 26 * layoutScale),
            options: [.usesLineFragmentOrigin],
            attributes: langAttrs,
            context: nil
        )

        // 布局（以中档帧高 432 为基准缩放）：标签在顶；原文在上最多 2 行、
        // 中文大字在下最多 3 行（小谢定版顺序）；有评论时底部留
        // 144 给分隔线+标签+评论（每条最多 2 行、最多 2 条）。
        // 全部换行完整显示：长句先自动缩小字号，实在超长显示尾部，
        // 绝不省略号截断（build7 真机中文一行截断的修法）。
        // 窄窗原文换行更多，给高一点；太矮时原文区让位给中文。
        let originalBase: CGFloat = size.width < 560 ? 72 : 56
        // 原文区高度固定保留：原文出现/消失时中文不上下跳。
        let originalHeight: CGFloat = originalBase * min(layoutScale, 1)
        let translatedY: CGFloat = 44 * layoutScale + originalHeight
            + 4 * layoutScale
        // 评论区随窗高缩放但设上下限：小档别挤没、大档别占太满。
        // 太矮（<340）优先保中文区：评论区压到约三成高、只显示 1 条。
        // 评论区高度同样固定保留：评论来/走时中文区不缩放跳动。
        let commentAreaHeight: CGFloat = size.height < 340
            ? min(88, max(58, size.height * 0.30))
            : min(max(144 * layoutScale, 110), 210)
        let translatedHeight = max(
            40,
            size.height - translatedY - commentAreaHeight
                - 12 * layoutScale
        )

        // 原文：小字灰色居中，在中文上面（双语开关关掉时 original 传空），
        // 最多 2 行，长了缩字号/显示尾部，不截断。
        if !original.isEmpty {
            let fitted = fitText(
                original, baseSize: 21 * fontScale, minSize: 17 * fontScale,
                weight: .regular, width: textWidth,
                maxLines: size.width < 560 ? 3 : 2,
                maxHeight: originalHeight, lineSpacing: 3 * fontScale
            )
            let originalStyle = NSMutableParagraphStyle()
            originalStyle.alignment = .center
            originalStyle.lineSpacing = 3 * fontScale
            originalStyle.lineBreakMode = .byWordWrapping
            let originalAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: fitted.size),
                .foregroundColor: UIColor(white: 0.52, alpha: 1),
                .paragraphStyle: originalStyle,
            ]
            (fitted.text as NSString).draw(
                with: CGRect(
                    x: padding,
                    y: 44 * layoutScale + max(0, (originalHeight - fitted.height) / 2),
                    width: textWidth,
                    height: originalHeight
                ),
                options: [.usesLineFragmentOrigin],
                attributes: originalAttrs,
                context: nil
            )
        }

        // 中文译文：大字居中，在原文下面，最多 3 行换行完整显示；
        // 在三档基准字号基础上按长度自动缩小（下限 30），
        // 实在超长显示最后部分（尾部），不出现省略号。
        let fittedTranslated = fitText(
            translated,
            baseSize: fontSize.translatedPointSize * fontScale,
            minSize: 30 * fontScale, weight: .semibold, width: textWidth,
            maxLines: size.width < 560 ? 4 : 3,
            maxHeight: max(translatedHeight, 40),
            lineSpacing: 5 * fontScale
        )
        let translatedStyle = NSMutableParagraphStyle()
        translatedStyle.alignment = .center
        translatedStyle.lineSpacing = 5 * fontScale
        translatedStyle.lineBreakMode = .byWordWrapping
        let translatedAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: fittedTranslated.size, weight: .semibold),
            .foregroundColor: UIColor.white,
            .paragraphStyle: translatedStyle,
        ]
        (fittedTranslated.text as NSString).draw(
            with: CGRect(
                x: padding,
                y: translatedY + max(0, (translatedHeight - fittedTranslated.height) / 2),
                width: textWidth,
                height: translatedHeight
            ),
            options: [.usesLineFragmentOrigin],
            attributes: translatedAttrs,
            context: nil
        )

        // 中文还空着但翻译连败：小字提示原因，不无限空白无声。
        if translated.isEmpty, !translationHint.isEmpty {
            let hintStyle = NSMutableParagraphStyle()
            hintStyle.alignment = .center
            hintStyle.lineBreakMode = .byWordWrapping
            let hintAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 20 * fontScale),
                .foregroundColor: UIColor(white: 0.55, alpha: 1),
                .paragraphStyle: hintStyle,
            ]
            (translationHint as NSString).draw(
                with: CGRect(x: padding, y: translatedY,
                             width: textWidth, height: translatedHeight),
                options: [.usesLineFragmentOrigin],
                attributes: hintAttrs,
                context: nil
            )
        }

        // 下区「屏幕评论」：细线分隔 + 标签一行 + 评论小字淡字最多 2 条，
        // 每条单独排版、最多 2 行换行完整显示（长了缩字号/显示尾部），
        // 字号明显小于上区说话大字，绝不和说话混排、不截断。
        if screenTranslationEnabled {
            let dividerY = size.height - commentAreaHeight
            UIColor(white: 1, alpha: 0.10).setFill()
            UIBezierPath(
                rect: CGRect(x: padding, y: dividerY, width: textWidth, height: 1)
            ).fill()
            let tagAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 18 * fontScale, weight: .semibold),
                .foregroundColor: UIColor(white: 0.45, alpha: 1),
            ]
            ("屏幕评论" as NSString).draw(
                at: CGPoint(x: padding, y: dividerY + 8 * layoutScale),
                withAttributes: tagAttrs
            )
            let lines = Array(screenLines.prefix(min(max(commentLineLimit, 1), 3)))
            let commentsY = dividerY + max(24, 36 * layoutScale)
            let commentsHeight = size.height - commentsY - 10 * layoutScale
            let perLineHeight = lines.count > 1
                ? (commentsHeight - CGFloat(lines.count - 1) * 4)
                    / CGFloat(lines.count)
                : commentsHeight
            var lineY = commentsY
            for line in lines {
                let fitted = fitText(
                    line, baseSize: 20 * fontScale, minSize: 17 * fontScale,
                    weight: .regular, width: textWidth, maxLines: 2,
                    maxHeight: perLineHeight, lineSpacing: 2 * fontScale
                )
                let screenStyle = NSMutableParagraphStyle()
                screenStyle.alignment = .left
                screenStyle.lineSpacing = 2 * fontScale
                screenStyle.lineBreakMode = .byWordWrapping
                let screenAttrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.systemFont(ofSize: fitted.size),
                    .foregroundColor: UIColor(white: 0.62, alpha: 1),
                    .paragraphStyle: screenStyle,
                ]
                (fitted.text as NSString).draw(
                    with: CGRect(
                        x: padding, y: lineY,
                        width: textWidth, height: perLineHeight
                    ),
                    options: [.usesLineFragmentOrigin],
                    attributes: screenAttrs,
                    context: nil
                )
                lineY += perLineHeight + 4
            }
        }

        return pixelBuffer
    }

    /// 把文字塞进给定宽高：从基准字号起逐步缩小（下限 minSize），
    /// 找到能完整显示（行数和高度都不超）的最大字号；
    /// 最小字号还塞不下时，只保留能塞下的尾部文字（显示最后部分，
    /// 不加省略号）。返回要画的文字、字号和实际占用高度。
    private static func fitText(
        _ text: String,
        baseSize: CGFloat,
        minSize: CGFloat,
        weight: UIFont.Weight,
        width: CGFloat,
        maxLines: Int,
        maxHeight: CGFloat,
        lineSpacing: CGFloat
    ) -> (text: String, size: CGFloat, height: CGFloat) {
        // 参数守卫：宽高/字号不合法时返回空，不进死循环。
        guard width > 0, maxHeight > 0, maxLines > 0,
              baseSize > 0, minSize > 0 else {
            return ("", max(minSize, 1), 0)
        }
        func measure(_ value: String, size: CGFloat) -> CGFloat {
            let style = NSMutableParagraphStyle()
            style.lineSpacing = lineSpacing
            style.lineBreakMode = .byWordWrapping
            let attrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: size, weight: weight),
                .paragraphStyle: style,
            ]
            let rect = (value as NSString).boundingRect(
                with: CGSize(width: width, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin],
                attributes: attrs,
                context: nil
            )
            return ceil(rect.height)
        }
        func fits(_ value: String, size: CGFloat) -> CGFloat? {
            let height = measure(value, size: size)
            let lineHeight = UIFont.systemFont(ofSize: size, weight: weight).lineHeight
            let lines = Int(ceil((height + lineSpacing) / (lineHeight + lineSpacing)))
            return (height <= maxHeight + 1 && lines <= maxLines) ? height : nil
        }

        var size = baseSize
        while size > minSize {
            if let height = fits(text, size: size) {
                return (text, size, height)
            }
            size = max(minSize, size - 2)
        }
        if let height = fits(text, size: minSize) {
            return (text, minSize, height)
        }

        // 超长：二分找能塞下的最长尾部，显示最后部分而不是开头。
        let chars = Array(text)
        var low = 0
        var high = chars.count
        while low < high {
            let mid = (low + high + 1) / 2
            let suffix = String(chars.suffix(mid))
            if fits(suffix, size: minSize) != nil {
                low = mid
            } else {
                high = mid - 1
            }
        }
        var tail = String(chars.suffix(low))
        // 尾部若从英文单词中间开始，丢掉残缺的半个词再显示。
        if low < chars.count, let first = tail.first,
           first.isASCII, first.isLetter || first.isNumber {
            let before = chars[chars.count - low - 1]
            if before.isASCII, before.isLetter || before.isNumber,
               let space = tail.firstIndex(of: " ") {
                tail = String(tail[tail.index(after: space)...])
            }
        }
        return (tail, minSize, measure(tail, size: minSize))
    }
}
