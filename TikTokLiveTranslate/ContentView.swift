import ReplayKit
import SwiftUI
import Translation
import UIKit

/// 主界面（2.2 极简高级版）：近黑底、白主按钮、细线分隔、大留白，
/// 单一克制青绿只点状态/勾选。第一屏只有标题、状态一行、一个主按钮、
/// 两区字幕预览（上「主播说的话」大字、下「屏幕评论」小字，彻底分开）；
/// 字号/双语/自动打开/屏幕文字/手动语言/检查/诊断全收进「设置」第二层，
/// 主屏不堆设置行、不放大段说明。点主按钮开始共享（弹窗选「小蟹专属」）
/// 后自动跳 TikTok，字幕窗飘在画面上，语言自动识别不用选。
///
/// 说明：iOS 不允许把字幕注入 TikTok 内部，能做到最接近自动的是：
/// 共享一确认连接，字幕窗自动飘出，并自动打开 TikTok。
struct ContentView: View {
    @StateObject private var engine = TranscriptionEngine()
    @StateObject private var screenEngine = ScreenTextEngine()
    @StateObject private var pip = SubtitlePictureInPicture()
    @State private var selectedLanguageID: String =
        SharedConfig.sharedDefaults?.string(forKey: SharedConfig.sourceLanguageKey)
        ?? SourceLanguage.fallback.id
    /// 最近用过的语言排前面。
    @State private var recentLanguageIDs: [String] =
        UserDefaults.standard.stringArray(forKey: "settings.recentLanguages") ?? []
    @State private var translationConfig: TranslationSession.Configuration?
    @State private var preparedSourceCode = ""
    @State private var preparePackTask: Task<Void, Never>?
    /// 冷启动只强制触发一次语言包下载检查，之后靠按钮/智能体，
    /// 不许每次回前台都弹下载确认烦用户。
    @State private var didForcePackOnLaunch = false
    @State private var broadcastWasRunning = false
    @State private var autoOpenedThisBroadcast = false
    /// 冷启动只认第一次 onAppear：共享+翻译都在跑就自动飘窗，
    /// 不被上次手动关闭挡住（手动关闭标记本来就不持久化，
    /// 这里再清一次双保险）。之后 onAppear 重入走门控。
    @State private var didColdStartPipCheck = false
    /// 设置第二层（sheet）：所有开关/手动语言/检查/诊断都在里面。
    @State private var showSettings = false
    @State private var copiedHint = ""
    @State private var copiedCurrentHint = ""
    /// 点开始共享后自动打开 TikTok，默认开。
    @AppStorage("settings.autoOpenTikTok") private var autoOpenTikTok = true
    /// 自动识别主播语言，默认开（全自动不用手动选）。
    @AppStorage("settings.autoLanguage") private var autoLanguage = true
    /// 屏幕评论翻译（评论/标题），默认开。
    @AppStorage("settings.screenText") private var screenTextEnabled = true
    /// 屏蔽背景音乐（歌词不翻译），默认开。
    @AppStorage("settings.blockMusic") private var blockMusicEnabled = true
    /// 手动选语言兜底区是否展开（第二层，一般不用）。
    @State private var showManualLanguages = false
    /// 诊断小字区默认收起（第二层），出问题时点开定位。
    @State private var showDiagnostics = false
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        NavigationStack {
            ZStack(alignment: .bottomTrailing) {
                // 深灰层次底：不是纯黑，带一点冷灰蓝的纵深。
                LinearGradient(
                    colors: [Theme.backgroundTop, Theme.backgroundBottom],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .ignoresSafeArea()

                ScrollView {
                    // 第一屏极简：标题、状态一行、主按钮、两区预览、一行小按键。
                    // 设置/检查/诊断/历史全在「设置」第二层，主屏不堆东西。
                    VStack(spacing: 30) {
                        header
                        statusCard
                        if engine.speechPermissionDenied {
                            permissionBanner
                        }
                        mainShareButton
                        subtitlePreview
                        VStack(spacing: 10) {
                            actionRow
                            Text("字幕小窗可双指缩放 · 大小在设置里调")
                                .font(.system(size: 12))
                                .foregroundStyle(Theme.textTertiary)
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 8)
                    .padding(.bottom, 120)
                }
                .scrollIndicators(.hidden)

                // 画中画源窗必须常驻可见：原来埋在滚动区中段，
                // 点共享按钮时它多半已滚出屏幕，系统判源层不在屏上，
                // 启动直接失败（1.1 真机 Failed to start）。固定右下角
                // 小窗既是源层，也能当字幕预览看。
                PiPSourceView(pip: pip)
                    .frame(
                        width: pip.sourceViewSize.width,
                        height: pip.sourceViewSize.height
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .stroke(Color.white.opacity(0.12), lineWidth: 1)
                    )
                    .padding(.trailing, 16)
                    .padding(.bottom, 16)
            }
            .navigationTitle("小蟹专属")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            .sheet(isPresented: $showSettings) {
                settingsSheet
                    .onAppear {
                        // 进设置才刷新一次朗读声音缓存，
                        // 平时渲染绝不枚举系统语音。
                        engine.refreshNarrationVoiceDescription()
                    }
            }
        }
        .preferredColorScheme(.dark)
        .tint(Theme.accent)
        .onAppear {
            engine.sourceLanguage = SourceLanguage.by(id: selectedLanguageID)
            engine.setAutoMode(autoLanguage)
            updateLanguageLabel()
            // 智能体自动修的两个出口：触发语言包下载、飘出字幕窗。
            engine.onRequestLanguagePackDownload = {
                scheduleForcePackDownload(delayNanoseconds: 700_000_000)
            }
            engine.onRequestPipStart = {
                if !pip.userClosedWindow { pip.start() }
            }
            syncAgentExternalState()
            prepareLanguagePack()
            if !didForcePackOnLaunch {
                didForcePackOnLaunch = true
                // 等根视图真上屏再触发，下载确认弹窗才弹得出来；
                // 挂在常驻根视图上，不挂设置 sheet。
                scheduleForcePackDownload(delayNanoseconds: 900_000_000)
            }
            engine.start()
            engine.setMusicShieldEnabled(blockMusicEnabled)
            screenEngine.setEnabled(screenTextEnabled)
            screenEngine.start()
            pip.setSpeechTranslationEnabled(engine.speechTranslationEnabled)
            pip.setScreenTranslationEnabled(screenTextEnabled)
            pip.update(
                original: engine.originalText,
                translated: engine.speechTranslationEnabled
                    ? engine.translatedText : ""
            )
            if !screenTextEnabled { pip.updateScreen(lines: []) }
            // 冷启动/闪退重启后扩展可能还在跑：立刻查一次并同步界面，
            // 不要显示「还没开始」让用户重复点。共享在跑就飘窗。
            engine.refreshBroadcastStateNow()
            if engine.isBroadcastRunning {
                broadcastWasRunning = true
                // 冷启动（第一次出现）共享+翻译都在跑：自动飘窗，
                // 清手动关闭，不让上次的手动关闭跨启动挡住。
                // 之后重入 onAppear 走门控，手动关过保持关。
                pip.start(clearManualClose: !didColdStartPipCheck)
            }
            didColdStartPipCheck = true
        }
        .onChange(of: scenePhase) { _, phase in
            // 回前台立刻查共享状态，不等下一轮轮询。
            if phase == .active {
                engine.refreshBroadcastStateNow()
                if engine.isBroadcastRunning {
                    broadcastWasRunning = true
                    if !engine.isRunning, !engine.userStoppedTranslation {
                        engine.start()
                        screenEngine.start()
                    }
                }
            }
        }
        .onChange(of: autoLanguage) { _, auto in
            engine.setAutoMode(auto)
            updateLanguageLabel()
            prepareLanguagePack()
        }
        .onChange(of: blockMusicEnabled) { _, enabled in
            engine.setMusicShieldEnabled(enabled)
        }
        .onChange(of: engine.isMusicShielded) { _, shielded in
            // 屏蔽生效时字幕窗给小提示，免得以为坏了；
            // 解除后等下一句新字幕自然覆盖，不恢复旧句。
            if shielded, engine.speechTranslationEnabled {
                pip.update(original: "", translated: "♪ 背景音乐，已屏蔽")
            } else if !shielded {
                pip.update(original: engine.originalText,
                           translated: engine.translatedText)
            }
        }
        .onChange(of: screenTextEnabled) { _, enabled in
            screenEngine.setEnabled(enabled)
            pip.setScreenTranslationEnabled(enabled)
            if enabled {
                // 翻译正在跑时立刻恢复读屏，不用重启软件。
                if engine.isRunning { screenEngine.start() }
            } else {
                pip.updateScreen(lines: [])
            }
        }
        .onChange(of: engine.activeLanguage) { _, _ in
            updateLanguageLabel()
            prepareLanguagePack()
        }
        .onChange(of: engine.isLanguageLocked) { _, locked in
            // 一锁定立刻准备锁定语言的包，不等防抖，
            // 防系统会话还停在暂定语言（如马来文）上。
            if locked { prepareLanguagePack() }
        }
        .onChange(of: screenEngine.statusText) { _, _ in
            syncAgentExternalState()
        }
        .onChange(of: pip.isActive) { _, _ in
            syncAgentExternalState()
        }
        .onChange(of: pip.userClosedWindow) { _, _ in
            syncAgentExternalState()
        }
        .onChange(of: screenEngine.lines) { _, lines in
            pip.updateScreen(lines: screenTextEnabled ? lines : [])
            // 评论朗读默认关；开着且评论翻译没关才读最新一条。
            if screenTextEnabled {
                engine.narrateComments(lines: lines)
            }
        }
        .onChange(of: pip.commentLineLimit) { _, _ in
            // 调大条数时把引擎保留的第三条立刻送进小窗。
            pip.updateScreen(lines: screenTextEnabled ? screenEngine.lines : [])
        }
        // 语言包下载/准备：挂在常驻根视图上，configuration 失效
        // 就重跑，prepareTranslation 真弹系统下载确认弹窗。
        // 状态按 LanguageAvailability 如实回填：已下载/下载中/没下好。
        .translationTask(translationConfig) { session in
            let sourceCode = preparedSourceCode
            let displayName = SourceLanguage.all
                .first { $0.translationCode == sourceCode }?.displayName
                ?? sourceCode
            let target = Locale.Language(identifier: "zh-Hans")
            let source = Locale.Language(identifier: sourceCode)
            await MainActor.run {
                engine.languagePackDownloading = true
                engine.languagePackReady = false
                engine.languagePackText =
                    "语言包检查中…（\(displayName)→中文）"
            }
            let availability = LanguageAvailability()
            let status = await availability.status(from: source, to: target)
            if status == .unsupported {
                await MainActor.run {
                    engine.languagePackDownloading = false
                    engine.languagePackReady = false
                    engine.languagePackText =
                        "苹果本机不支持\(displayName)→中文，走在线翻译"
                }
            } else {
                if status == .supported {
                    await MainActor.run {
                        engine.languagePackText =
                            "语言包下载中…（\(displayName)→中文，弹窗出现时点下载）"
                    }
                }
                do {
                    try await session.prepareTranslation()
                    let after = await availability.status(
                        from: source, to: target)
                    await MainActor.run {
                        engine.languagePackDownloading = false
                        engine.languagePackReady = after == .installed
                        engine.languagePackText = after == .installed
                            ? "翻译语言包已就绪（\(displayName)→中文，已下载）"
                            : "语言包还没下载好（\(displayName)→中文），点检查里的「下载语言包」；现在先走在线翻译"
                    }
                } catch {
                    await MainActor.run {
                        engine.languagePackDownloading = false
                        engine.languagePackReady = false
                        engine.languagePackText =
                            "语言包还没下载好（\(displayName)→中文），点检查里的「下载语言包」，弹窗出现时点下载；现在先走在线翻译"
                    }
                }
            }
            // 把系统会话交给引擎主播翻译直接用，并保持任务存活：
            // 任务一结束会话就失效。配置变化时旧任务被取消，
            // 凭代次清掉旧会话，新任务交新会话。全软件只留这一条。
            let generation = await MainActor.run {
                engine.setTaskTranslationSession(session,
                                                 sourceCode: sourceCode)
            }
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            await MainActor.run {
                engine.clearTaskTranslationSession(generation: generation)
            }
        }
        .onChange(of: engine.translatedText) { _, _ in
            pip.update(original: engine.originalText, translated: engine.translatedText)
            syncSpeechEcho()
        }
        .onChange(of: engine.translationHintText) { _, hint in
            pip.setTranslationHint(hint)
        }
        .onChange(of: engine.originalText) { _, _ in
            pip.update(original: engine.originalText, translated: engine.translatedText)
            syncSpeechEcho()
        }
        .onChange(of: engine.isBroadcastRunning) { _, running in
            if running {
                broadcastWasRunning = true
                engine.runTranslationSelfTest()
                // 闪退/重启后共享还在跑、引擎没启动：自动恢复听声音
                // （用户亲手停过翻译则不自动开，状态行会提示点重新开始）。
                if !engine.isRunning, !engine.userStoppedTranslation {
                    engine.start()
                    screenEngine.start()
                }
                // 共享确认连接：先把字幕窗飘出来，再自动跳 TikTok。
                // 只有真重新开始共享（上次是明确停止）才清手动关闭；
                // 心跳抖动恢复走门控，用户手动关过就保持关。
                pip.start(clearManualClose: engine.lastBroadcastStopWasExplicit)
                if autoOpenTikTok, !autoOpenedThisBroadcast {
                    autoOpenedThisBroadcast = true
                    openTikTokAfterDelay()
                }
            } else {
                autoOpenedThisBroadcast = false
                // 共享被系统停掉/断开：小窗自动关闭，不留空窗飘着。
                // 之后重新开始共享会走上面的分支，小窗自动再飘出。
                pip.stop()
            }
        }
    }

    // MARK: - 顶部标题

    private var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 6) {
                Text("小蟹专属")
                    .font(.system(size: 34, weight: .semibold))
                    .foregroundStyle(.white)
                Text("自动识别语言 · 实时中文字幕")
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.textSecondary)
            }
            Spacer()
            Button {
                showSettings = true
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "gearshape")
                        .font(.system(size: 14, weight: .medium))
                    Text("设置")
                        .font(.system(size: 14, weight: .medium))
                }
                .foregroundStyle(Theme.textSecondary)
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(Color.white.opacity(0.06))
                .clipShape(Capsule())
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .padding(.top, 6)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, 12)
    }

    /// 把主播当前说话同步给屏幕文字引擎，OCR 读回自己字幕时过滤掉。
    private func syncSpeechEcho() {
        screenEngine.speechEchoTexts = [engine.translatedText, engine.originalText]
            .filter { !$0.isEmpty }
    }

    // MARK: - 顶部状态：四态大字

    private var statusTitle: String {
        if engine.speechPermissionDenied {
            return "语音识别没权限，去设置打开"
        }
        // 共享状态优先于引擎状态：共享开着就明说已开始，
        // 哪怕翻译引擎停了（闪退重启/亲手停止），也不误报没开始。
        if engine.isBroadcastRunning {
            if !engine.isRunning {
                return "共享已开始，点「重新开始」听声音"
            }
            if pip.userClosedWindow, !pip.isActive {
                return "字幕窗已手动关闭，点「飘出字幕窗」或「打开 TikTok」带窗过去"
            }
            if engine.isMusicShielded {
                return "♪ 背景音乐，已屏蔽"
            }
            if !engine.speechTranslationEnabled, !screenTextEnabled {
                return "共享已开始，主播和评论翻译都已关闭"
            }
            if !engine.speechTranslationEnabled {
                return "共享已开始，只翻译屏幕评论"
            }
            if !screenTextEnabled, !engine.originalText.isEmpty {
                return "只翻译主播说话，窗飘在 TikTok 上"
            }
            return engine.originalText.isEmpty
                ? "共享已开始，正在听，自动识别语言中"
                : "翻译中，窗飘在 TikTok 上"
        }
        if engine.isCheckingBroadcast {
            return "正在检测共享状态…"
        }
        if broadcastWasRunning {
            return "共享停了，点开始重新来"
        }
        return "还没开始，点大按钮开始共享"
    }

    private var statusColor: Color {
        if engine.speechPermissionDenied { return Theme.danger }
        if engine.isBroadcastRunning {
            if !engine.isRunning { return Theme.warning }
            return engine.originalText.isEmpty ? Theme.warning : Theme.success
        }
        if engine.isCheckingBroadcast { return Theme.warning }
        return broadcastWasRunning ? Theme.danger : Color.white.opacity(0.35)
    }

    /// 智能体状态颜色：正常绿、注意/正在修复黄、需要你操作红。
    private var agentColor: Color {
        switch engine.agentHealthStateText {
        case "正常": return Theme.success
        case "需要你操作": return Theme.danger
        default: return Theme.warning
        }
    }

    private var statusCard: some View {
        // 状态一行 + 智能体一行：健康分、状态和一句话同步显示。
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 9) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 8, height: 8)
                Text(statusTitle)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Spacer()
            }
            HStack(alignment: .top, spacing: 9) {
                Circle()
                    .fill(agentColor)
                    .frame(width: 6, height: 6)
                    .padding(.top, 5)
                Text("智能体 \(engine.agentHealthScore) 分 · \(engine.agentHealthStateText)：\(engine.agentStatusText)")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(2)
                Spacer()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var permissionBanner: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("语音识别权限没打开，字幕出不来。")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.white)
            Text("点下面按钮去设置，在「隐私与安全性 → 语音识别」里打开「小蟹专属」。")
                .font(.system(size: 13))
                .foregroundStyle(Theme.textSecondary)
                .lineSpacing(3)
            Button {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            } label: {
                Text("去设置打开语音识别")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.black)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 13)
                    .background(Color.white)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(.plain)
        }
        .padding(20)
        .cardStyle(borderColor: Theme.danger.opacity(0.35))
    }

    // MARK: - 设置第二层：自动识别语言（默认开；手动只是兜底）

    // 固定顺序：英文第一，常用语言在前。不按最近使用重排，
    // 免得按钮位置每次都变、找不到英文。
    private var orderedLanguages: [SourceLanguage] {
        SourceLanguage.all
    }

    private var step1Language: some View {
        VStack(alignment: .leading, spacing: 14) {
            sectionHeading("语言")
            Button {
                autoLanguage = true
                showManualLanguages = false
            } label: {
                HStack(spacing: 14) {
                    Image(systemName: autoLanguage ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 24))
                        .foregroundStyle(autoLanguage ? Theme.accent : Theme.textTertiary)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(autoLanguage ? "自动识别，不用选语言" : "点这里恢复自动识别")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(.white)
                        Text(engine.detectedLanguageText)
                            .font(.system(size: 13))
                            .foregroundStyle(Theme.textSecondary)
                        Text("支持英/日/韩/泰/越/印尼/马来等33种语言，自己听、自己切、翻成中文")
                            .font(.system(size: 12))
                            .foregroundStyle(Theme.textTertiary)
                    }
                    Spacer()
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(18)
                .background(Color.white.opacity(0.04))
                .overlay(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .stroke(Color.white.opacity(0.08), lineWidth: 1)
                )
                .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            // 手动选语言只作兜底，收在第二层，一般不用打开。
            Button {
                withAnimation(.easeInOut(duration: 0.25)) {
                    showManualLanguages.toggle()
                }
            } label: {
                HStack {
                    Text(autoLanguage
                         ? "手动选语言（兜底，一般不用）"
                         : "手动：\(SourceLanguage.by(id: selectedLanguageID).displayName)（点开可换）")
                        .font(.system(size: 13, weight: .medium))
                    Spacer()
                    Image(systemName: showManualLanguages ? "chevron.up" : "chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                }
                .foregroundStyle(Theme.textSecondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if showManualLanguages {
                LazyVGrid(
                    columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 4),
                    spacing: 10
                ) {
                    ForEach(orderedLanguages) { language in
                        let selected = !autoLanguage && selectedLanguageID == language.id
                        Button {
                            selectLanguage(language)
                        } label: {
                            Text(language.displayName)
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(selected ? Color.black : Theme.textSecondary)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 11)
                                .background {
                                    if selected {
                                        Color.white
                                    } else {
                                        Color.white.opacity(0.05)
                                    }
                                }
                                .overlay(
                                    Capsule()
                                        .stroke(
                                            selected
                                                ? Color.white.opacity(0.18)
                                                : Color.white.opacity(0.09),
                                            lineWidth: 1
                                        )
                                )
                                .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                Text("手动选了就不再自动切；想恢复自动，点上面大按钮。")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.textTertiary)
            }
        }
    }

    private func selectLanguage(_ language: SourceLanguage) {
        selectedLanguageID = language.id
        recentLanguageIDs.removeAll { $0 == language.id }
        recentLanguageIDs.insert(language.id, at: 0)
        UserDefaults.standard.set(recentLanguageIDs, forKey: "settings.recentLanguages")
        engine.sourceLanguage = language
        autoLanguage = false
        updateLanguageLabel()
        prepareLanguagePack()
        if !engine.isRunning {
            engine.start()
        }
    }

    private func updateLanguageLabel() {
        if autoLanguage {
            pip.languageLabel = engine.detectedLanguageText.contains("已锁定")
                ? "\(engine.activeLanguage.displayName)→中文"
                : "自动→中文"
        } else {
            pip.languageLabel = "\(SourceLanguage.by(id: selectedLanguageID).displayName)→中文"
        }
    }

    // MARK: - 主按钮：开始共享（第一屏唯一大按钮）

    private var mainShareButton: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .fill(Color.white)
            VStack(spacing: 5) {
                Text(engine.isBroadcastRunning ? "共享已开始 ✓" : "点这里开始共享")
                    .font(.system(size: 21, weight: .semibold))
                    .foregroundStyle(.black)
                Text(engine.isBroadcastRunning
                     ? (engine.isRunning
                        ? (pip.userClosedWindow && !pip.isActive
                           ? "字幕窗已手动关闭，点「飘出字幕窗」或「打开 TikTok」带窗过去"
                           : (!engine.speechTranslationEnabled && !screenTextEnabled
                              ? "字幕窗飘在 TikTok 上，翻译都已关闭"
                              : !engine.speechTranslationEnabled
                                  ? "字幕窗飘在 TikTok 上，只翻评论"
                                  : screenTextEnabled
                                      ? "字幕窗飘在 TikTok 上，评论在下区"
                                      : "字幕窗飘在 TikTok 上，只翻主播"))
                        : "共享已开始，点下面「重新开始」听声音")
                     : "弹窗选「小蟹专属」，再点「开始录制」")
                    .font(.system(size: 13))
                    .foregroundStyle(.black.opacity(0.55))
            }
            .padding(.vertical, 20)
            // 系统共享按钮覆盖在整个大按钮上，点哪里都算点它。
            // 原来只有一个看不见的小图标，用户找不到（2026-12-24 真机）。
            BroadcastPickerView(
                preferredExtension: SharedConfig.broadcastExtensionBundleID
            )
            .opacity(0.06)
        }
        .frame(height: 96)
    }

    // MARK: - 打开 TikTok

    private func openTikTokAfterDelay(maxWaitAttempts: Int = 16) {
        // 必须在前台先把字幕窗启动占位再跳 TikTok：切后台后手动
        // 启动会被系统拒。等窗飘出再跳，最多等约 4 秒（等不到也跳，
        // 回来点「飘出字幕窗」可恢复，诊断行会写失败原因）。
        Task { @MainActor in
            for _ in 0..<maxWaitAttempts {
                if pip.isActive { break }
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            guard engine.isBroadcastRunning else { return }
            openTikTok()
        }
    }

    private func openTikTok() {
        let candidates = ["tiktok://", "snssdk1233://", "https://www.tiktok.com"]
        openFirstAvailable(candidates)
    }

    private func openFirstAvailable(_ candidates: [String]) {
        guard let first = candidates.first, let url = URL(string: first) else { return }
        DispatchQueue.main.async {
            UIApplication.shared.open(url, options: [:]) { success in
                if !success, candidates.count > 1 {
                    DispatchQueue.main.async {
                        openFirstAvailable(Array(candidates.dropFirst()))
                    }
                }
            }
        }
    }

    // MARK: - 字幕预览：上区主播说的话 / 下区屏幕评论，彻底分开

    private var subtitlePreview: some View {
        VStack(alignment: .leading, spacing: 0) {
            // 上区：主播说的话，原文（英文等）在上、中文大字在下（小谢定版顺序）。
            Text(engine.speechTranslationEnabled ? "主播说的话" : "主播原文")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Theme.textTertiary)
            if pip.bilingual {
                // 原文区固定保留高度、字号固定：原文出现/变长时
                // 中文不上下跳、不因字号档位切换一闪一闪。
                Text(engine.originalText.isEmpty ? " " : engine.originalText)
                    .font(.system(size: 15))
                    .foregroundStyle(Theme.textSecondary)
                    .lineSpacing(4)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, minHeight: 42,
                           alignment: .topLeading)
                    .padding(.top, 10)
            }
            // 中文多行完整显示（不设行数上限），长句按长度自动缩小
            // 字号（27→23→20），绝不省略号截断、后面出不来。
            // 不显示占位字：没译文留空，译文到了直接显示。
            Text(engine.translatedText.isEmpty ? " " : engine.translatedText)
                // 字号固定并允许自动缩小到 70%，长度变化不跳档闪烁。
                .font(.system(size: 27, weight: .semibold))
                .minimumScaleFactor(0.7)
                .foregroundStyle(.white)
                .lineSpacing(6)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, minHeight: 72,
                       alignment: .topLeading)
                .padding(.top, 6)
            // 翻译连败且中文还空着：小字提示原因，不无限空白。
            if engine.translatedText.isEmpty,
               !engine.translationHintText.isEmpty {
                Text(engine.translationHintText)
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.warning)
                    .padding(.top, 2)
            }

            // 评论翻译关掉时整区隐藏；说话区在上面不跳。
            if screenTextEnabled {
            // 细分隔线：说话和评论一眼分清，绝不混排。
            Rectangle()
                .fill(Color.white.opacity(0.10))
                .frame(height: 1)
                .padding(.vertical, 20)

            // 下区：屏幕评论，字明显更小更淡，条数按设置 1/2/3；
            // 没有评论时只一行淡字，不占大块空白。
            Text("屏幕评论")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Theme.textTertiary)
            if screenEngine.lines.isEmpty {
                Text("暂无评论翻译")
                    .font(.system(size: 14))
                    .foregroundStyle(Theme.textTertiary)
                    .frame(maxWidth: .infinity, minHeight: 48,
                           alignment: .topLeading)
                    .padding(.top, 8)
            } else {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(Array(screenEngine.lines.prefix(pip.commentLineLimit).enumerated()), id: \.offset) { _, line in
                        // 评论多行完整显示，不再单行截断成省略号。
                        Text(line)
                            .font(.system(size: 15))
                            .foregroundStyle(Color.white.opacity(0.62))
                            .lineSpacing(3)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 48,
                       alignment: .topLeading)
                .padding(.top, 8)
            }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(22)
        .background(Color.white.opacity(0.03))
        .overlay(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .stroke(Color.white.opacity(0.08), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
    }

    // MARK: - 一行小按键：打开 TikTok / 飘出字幕窗 / 停止

    private func smallButtonLabel(_ title: String, danger: Bool = false) -> some View {
        Text(title)
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(danger ? Theme.danger : .white)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .background(danger ? Theme.danger.opacity(0.10) : Color.white.opacity(0.06))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(
                        danger ? Theme.danger.opacity(0.25) : Color.white.opacity(0.09),
                        lineWidth: 1
                    )
            )
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    /// 当前中文能不能复制：主播翻译开着、已有真译文时才行，
    /// 关闭提示/失败原因/初始提示不复制。
    private var canCopyCurrentTranslation: Bool {
        engine.speechTranslationEnabled
            && !engine.translatedText.isEmpty
            && engine.translatedText != "还没听到声音，去直播间试试"
            && !engine.translatedText.hasPrefix("翻译失败")
            && !engine.translatedText.hasPrefix("♪")
    }

    private var actionRow: some View {
        VStack(spacing: 10) {
        HStack(spacing: 10) {
            Button {
                // 点「打开 TikTok」= 明确要去看直播带字幕（2.6 真机：
                // 手动关过后开着翻译去 TikTok 没窗，用户不满意）：
                // 清手动关闭，先飘出小窗再打开 TikTok。
                // 只是切桌面/其他软件没点这个按键，仍保持关不跳。
                pip.start(clearManualClose: true)
                if engine.isBroadcastRunning {
                    openTikTokAfterDelay(maxWaitAttempts: 12)
                } else {
                    openTikTok()
                }
            } label: {
                smallButtonLabel("打开 TikTok")
            }
            .buttonStyle(.plain)

            Button {
                // 明确操作：清手动关闭标记，窗重新飘出。
                pip.start(clearManualClose: true)
            } label: {
                smallButtonLabel("飘出字幕窗")
            }
            .buttonStyle(.plain)

            if engine.isRunning {
                Button(role: .destructive) {
                    stopAll()
                } label: {
                    smallButtonLabel("停止翻译", danger: true)
                }
                .buttonStyle(.plain)
            } else {
                Button {
                    engine.start()
                    screenEngine.start()
                    pip.update(
                        original: "",
                        translated: engine.speechTranslationEnabled
                            ? engine.translatedText : ""
                    )
                    // 重新开翻译小窗自动打开（停过再开也要飘，
                    // 不只第一次共享时飘）。明确操作，清手动关闭。
                    pip.start(clearManualClose: true)
                } label: {
                    smallButtonLabel("重新开始")
                }
                .buttonStyle(.plain)
            }
        }
        Button {
            guard canCopyCurrentTranslation else { return }
            UIPasteboard.general.string = engine.translatedText
            copiedCurrentHint = "已复制当前译文"
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                copiedCurrentHint = ""
            }
        } label: {
            smallButtonLabel(
                copiedCurrentHint.isEmpty ? "复制当前译文" : copiedCurrentHint
            )
            .opacity(canCopyCurrentTranslation ? 1 : 0.45)
        }
        .buttonStyle(.plain)
        .disabled(!canCopyCurrentTranslation)
        }
    }

    // MARK: - 设置第二层（sheet）：开关/手动语言/检查/历史/诊断全在这里

    private func sectionHeading(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(Theme.textTertiary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var settingsSheet: some View {
        NavigationStack {
            ZStack {
                LinearGradient(
                    colors: [Theme.backgroundTop, Theme.backgroundBottom],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .ignoresSafeArea()
                ScrollView {
                    // 懒加载：设置内容长，滑动时只建可见行，
                    // 不整页逐帧重排（卡顿重影修复）。
                    LazyVStack(spacing: 28) {
                        step1Language
                        VStack(alignment: .leading, spacing: 14) {
                            sectionHeading("字幕与屏幕")
                            settingsRow
                        }
                        agentCard
                        selfCheckCard
                        if !engine.history.isEmpty {
                            historyCard
                        }
                        diagnostics
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 16)
                    .padding(.bottom, 40)
                }
                .scrollIndicators(.hidden)
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { showSettings = false }
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                }
            }
        }
        .preferredColorScheme(.dark)
        .tint(Theme.accent)
    }

    private func stopAll() {
        engine.stop()
        screenEngine.stop()
        pip.stop()
    }

    // MARK: - 常用设置：字号 / 双语 / 自动打开 TikTok / 屏幕文字

    private func settingLabel(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(.white)
            Text(detail)
                .font(.system(size: 12))
                .foregroundStyle(Theme.textTertiary)
                .lineSpacing(3)
        }
    }

    private var rowDivider: some View {
        Rectangle()
            .fill(Color.white.opacity(0.07))
            .frame(height: 1)
    }

    private var settingsRow: some View {
        VStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top) {
                    settingLabel(
                        "翻译速度",
                        "翻译本身永远立刻翻，这个滑杆只管显示节奏：往左字幕停顿后保留久一点、评论换得慢一点；往右保留短一点、评论跟得紧。中间是推荐位置，拖动立刻生效。"
                    )
                    Spacer()
                    Text(engine.translationSpeedLabel)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Theme.accent)
                }
                HStack(spacing: 10) {
                    Text("慢 · 稳")
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.textTertiary)
                    Slider(value: $engine.translationSpeed, in: 0...1)
                    Text("快 · 跟得紧")
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.textTertiary)
                }
            }
            rowDivider
            Toggle(isOn: Binding(
                get: { engine.speechTranslationEnabled },
                set: { enabled in
                    engine.setSpeechTranslationEnabled(enabled)
                    pip.setSpeechTranslationEnabled(enabled)
                    pip.update(original: engine.originalText,
                               translated: engine.translatedText)
                }
            )) {
                settingLabel(
                    "主播说话翻译",
                    "关掉后只显示主播原文，不显示中文译文；屏幕评论不受影响。重新打开立刻翻译当前句。"
                )
            }
            rowDivider
            Toggle(isOn: $screenTextEnabled) {
                settingLabel(
                    "屏幕评论翻译",
                    "自动读评论、标题翻成中文，显示在「屏幕评论」区。关掉后整区隐藏并停止读屏省电；主播说话不受影响。"
                )
            }
            rowDivider
            settingLabel(
                "在线翻译兜底",
                "苹果本机翻译没回时自动在线翻译，只发送要翻译的文字，不发送画面和声音；语言包下好后优先本机翻译。"
            )
            rowDivider
            Toggle(isOn: Binding(
                get: { engine.speechNarrationEnabled },
                set: { engine.setSpeechNarrationEnabled($0) }
            )) {
                settingLabel(
                    "中文朗读 · 主播译文",
                    "默认关闭，打开才把主播的中文译文读出来，新一句接上再读、同一句不重复。系统语音合成，不需要额外权限；不打断直播声音，戴耳机也能听。"
                )
            }
            rowDivider
            Toggle(isOn: Binding(
                get: { engine.commentNarrationEnabled },
                set: { engine.setCommentNarrationEnabled($0) }
            )) {
                settingLabel(
                    "中文朗读 · 屏幕评论",
                    "默认关闭，避免吵。打开后只在没读主播时读最新一条评论，不跟主播抢声。"
                )
            }
            rowDivider
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top) {
                    settingLabel(
                        "朗读声音",
                        "已经自动用手机里最好的中文女声，甜美自然、像人说话。当前声音：\(engine.narrationVoiceDescription)。如果还不够好听，去 iPhone「设置 → 辅助功能 → 朗读内容 → 声音 → 中文」，下载增强版或高级版，下载完软件会自动用最好的，不用重启。"
                    )
                    Spacer()
                    Button {
                        engine.previewNarration()
                    } label: {
                        Text("试听声音")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(Theme.accent)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(
                                Capsule().fill(Color.white.opacity(0.08))
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
            if engine.speechNarrationEnabled || engine.commentNarrationEnabled {
                rowDivider
                VStack(alignment: .leading, spacing: 10) {
                    settingLabel(
                        "朗读语速",
                        "往左读慢一点，往右读快一点。拖动立刻生效。"
                    )
                    HStack(spacing: 10) {
                        Text("慢")
                            .font(.system(size: 12))
                            .foregroundStyle(Theme.textTertiary)
                        Slider(value: $engine.narrationRate, in: 0.35...0.65)
                        Text("快")
                            .font(.system(size: 12))
                            .foregroundStyle(Theme.textTertiary)
                    }
                }
            }
            rowDivider
            VStack(alignment: .leading, spacing: 10) {
                settingLabel(
                    "字幕窗大小",
                    "四档快捷选，或下面两个滑杆自己调长宽高；飘在 TikTok 上还能双指捏合缩放，想多小就多小"
                )
                Picker(
                    "字幕窗大小",
                    selection: Binding(
                        get: { pip.windowSize },
                        set: { pip.selectWindowPreset($0) }
                    )
                ) {
                    ForEach(SubtitleWindowSize.allCases) { size in
                        Text(size.rawValue).tag(size)
                    }
                }
                .pickerStyle(.segmented)
                // 自定义长宽高：两个滑杆独立连续调整，停手约0.5秒生效。
                HStack(spacing: 10) {
                    Text("小窗宽度")
                        .font(.system(size: 13))
                        .foregroundStyle(.white)
                        .frame(width: 56, alignment: .leading)
                    Slider(value: $pip.windowWidth, in: 480...900, step: 10)
                    Text("\(Int(pip.windowWidth))")
                        .font(.system(size: 13))
                        .foregroundStyle(Theme.textTertiary)
                        .frame(width: 36, alignment: .trailing)
                }
                HStack(spacing: 10) {
                    Text("小窗高度")
                        .font(.system(size: 13))
                        .foregroundStyle(.white)
                        .frame(width: 56, alignment: .leading)
                    Slider(value: $pip.windowHeight, in: 240...900, step: 10)
                    Text("\(Int(pip.windowHeight))")
                        .font(.system(size: 13))
                        .foregroundStyle(Theme.textTertiary)
                        .frame(width: 36, alignment: .trailing)
                }
                // 比例预览：矩形按当前宽高比缩放，下面标尺寸。
                HStack(spacing: 12) {
                    let target = pip.targetFrameSize
                    let previewScale = min(150 / target.width, 84 / target.height)
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.white.opacity(0.08))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .stroke(Theme.accent.opacity(0.6), lineWidth: 1)
                        )
                        .frame(
                            width: max(36, target.width * previewScale),
                            height: max(22, target.height * previewScale)
                        )
                    Text(pip.windowSizeText)
                        .font(.system(size: 13))
                        .foregroundStyle(Theme.textTertiary)
                    Spacer()
                }
            }
            rowDivider
            HStack {
                Text("字幕字号")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.white)
                Spacer()
                Picker("字幕字号", selection: $pip.fontSize) {
                    ForEach(SubtitleFontSize.allCases) { size in
                        Text(size.rawValue).tag(size)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 170)
            }
            rowDivider
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top) {
                    settingLabel(
                        "小窗背景透明度",
                        "往左更透、少挡直播画面；往右更实、字更清楚。拖动立刻生效。"
                    )
                    Spacer()
                    Text("\(Int((pip.backgroundOpacity * 100).rounded()))%")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Theme.accent)
                }
                HStack(spacing: 10) {
                    Text("透")
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.textTertiary)
                    Slider(value: $pip.backgroundOpacity, in: 0.35...1)
                    Text("不透")
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.textTertiary)
                }
            }
            rowDivider
            HStack {
                settingLabel("评论显示条数", "屏幕评论区显示几条；主播说话不受影响")
                Spacer()
                Picker("评论显示条数", selection: $pip.commentLineLimit) {
                    Text("1条").tag(1)
                    Text("2条").tag(2)
                    Text("3条").tag(3)
                }
                .pickerStyle(.segmented)
                .frame(width: 170)
            }
            rowDivider
            Toggle(isOn: $pip.bilingual) {
                settingLabel("原文+中文", "打开：原文在上、中文在下；关掉只看中文，原文区隐藏")
            }
            rowDivider
            Toggle(isOn: $autoOpenTikTok) {
                settingLabel("自动打开 TikTok", "点开始共享后，字幕窗飘出并自动跳到 TikTok")
            }
            rowDivider
            Toggle(isOn: $blockMusicEnabled) {
                settingLabel(
                    "屏蔽背景音乐（默认开）",
                    "自动识别背景音乐和唱歌，这段时间不翻译歌词；主播一开口立刻恢复。背景音乐下说话照常翻。"
                )
            }
        }
        .padding(20)
        .cardStyle()
    }

    // MARK: - 一键检查：逐项打勾，卡哪显示哪（第二层）

    private struct CheckItem: Identifiable {
        // 稳定 id 用标题：旧版每次渲染新 UUID，
        // ForEach 把整卡当新行重建，滑动时逐帧重排。
        var id: String { title }
        let title: String
        let ok: Bool
        let hint: String
    }

    private var checkItems: [CheckItem] {
        [
            CheckItem(
                title: "语音识别权限",
                ok: !engine.speechPermissionDenied,
                hint: engine.speechPermissionDenied
                    ? "去设置 → 隐私与安全性 → 语音识别，打开小蟹专属"
                    : "已允许"
            ),
            CheckItem(
                title: "翻译语言包",
                // 语言包没下好但在线通：字幕不受影响，不打红叉，
                // 但文案如实写明没下好和怎么下。
                ok: engine.languagePackReady || engine.onlineTranslationOK,
                hint: engine.languagePackReady || !engine.onlineTranslationOK
                    ? engine.languagePackText
                    : "\(engine.languagePackText)；在线翻译通，字幕不受影响"
            ),
            CheckItem(
                title: "翻译自检",
                ok: engine.translationSelfTestText.contains("成功")
                    || engine.translationSelfTestText.contains("翻译通"),
                hint: engine.translationSelfTestText
            ),
            CheckItem(
                title: "主播翻译",
                // 红叉与文案必须一致：有错误就显示错误原因，
                // 绝不红叉配「主播翻译正常」旧文案（真机截图）。
                ok: engine.lastTranslationError.isEmpty,
                hint: engine.lastTranslationError.isEmpty
                    ? engine.translationDiagnosticText
                    : engine.lastTranslationError
            ),
            CheckItem(
                title: "共享连接（扩展心跳）",
                ok: engine.isBroadcastRunning,
                hint: engine.isBroadcastRunning
                    ? engine.heartbeatText
                    : "点大按钮开始共享，弹窗选小蟹专属"
            ),
            CheckItem(
                title: "听到直播声音",
                ok: engine.audioLevel > 0.01 || !engine.originalText.isEmpty,
                hint: engine.audioLevel > 0.01 || !engine.originalText.isEmpty
                    ? "有声音进来"
                    : "进 TikTok 直播间确认有声音、没静音，等几秒再看"
            ),
            CheckItem(
                title: "字幕窗飘出",
                ok: pip.isActive,
                hint: pip.isActive ? "已飘出 · \(pip.frameDiagnosticText)" : "\(pip.stateText) · \(pip.frameDiagnosticText)"
            ),
            CheckItem(
                title: "共享通道（App Group）",
                ok: SharedConfig.sharedContainerURL != nil,
                hint: SharedConfig.diagnosticText
            ),
            CheckItem(
                title: "自动识别语言",
                ok: autoLanguage,
                hint: autoLanguage
                    ? engine.detectedLanguageText
                    : "现在是手动模式，点上面自动识别按钮恢复自动"
            ),
            CheckItem(
                title: "屏幕评论翻译（评论/标题）",
                // 状态说语言包没就绪/超时就不能打绿勾自相矛盾。
                ok: screenTextEnabled
                    && (screenEngine.lastLineCount > 0 || !screenEngine.lines.isEmpty)
                    && !screenEngine.statusText.contains("没就绪")
                    && !screenEngine.statusText.contains("没通")
                    && !screenEngine.statusText.contains("超时"),
                hint: screenTextEnabled
                    ? screenEngine.statusText
                    : "已关闭，在上面开关里打开（默认开）"
            ),
        ]
    }

    /// 软件内智能体：健康评分、原因链、分级自修、长期记忆和预判。
    private var agentCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Circle()
                    .fill(agentColor)
                    .frame(width: 8, height: 8)
                Text("智能体")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                Spacer()
                Text("\(engine.agentHealthScore) 分 · \(engine.agentHealthStateText)")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(agentColor)
            }
            // 健康分进度条：一眼看清整体状态。
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.white.opacity(0.10))
                    Capsule()
                        .fill(agentColor)
                        .frame(width: geometry.size.width
                               * CGFloat(engine.agentHealthScore) / 100)
                }
            }
            .frame(height: 6)
            Text(engine.agentStatusText)
                .font(.system(size: 13))
                .foregroundStyle(.white.opacity(0.88))
                .lineSpacing(3)
            VStack(alignment: .leading, spacing: 3) {
                Text("原因链")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Theme.textTertiary)
                Text(engine.agentReasonChainText)
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.textSecondary)
                    .lineSpacing(3)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text("需要你做什么")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Theme.textTertiary)
                Text(engine.agentUserActionText)
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.textSecondary)
                    .lineSpacing(3)
            }
            if !engine.agentLog.isEmpty {
                rowDivider
                Text("最近记录（已记住有效的修法）")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Theme.textTertiary)
                ForEach(Array(engine.agentLog.prefix(6)), id: \.self) { line in
                    Text(line)
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.textSecondary)
                        .lineSpacing(3)
                }
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardStyle()
    }

    private var selfCheckCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("检查一下")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.white)
            ForEach(checkItems) { item in
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: item.ok ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .font(.system(size: 16))
                        .foregroundStyle(item.ok ? Theme.success : Theme.danger)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.title)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.white)
                        Text(item.hint)
                            .font(.system(size: 12))
                            .foregroundStyle(Theme.textSecondary)
                            .lineSpacing(3)
                    }
                    Spacer()
                }
            }
            rowDivider
            Button {
                downloadLanguagePack()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.down.circle")
                    Text(engine.languagePackDownloading
                         ? "语言包下载中…"
                         : "下载语言包（\(engine.effectiveTranslationLanguage.displayName)→中文）")
                        .font(.system(size: 14, weight: .semibold))
                    Spacer()
                }
                .foregroundStyle(Theme.accent)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(engine.languagePackDownloading)
            Text("苹果本机翻译要先下载语言包，点了会弹系统下载确认；没下好时智能体自动切在线翻译，只发送要翻译的文字，不发送画面和声音。")
                .font(.system(size: 12))
                .foregroundStyle(Theme.textTertiary)
                .lineSpacing(3)
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardStyle()
    }

    // MARK: - 最近字幕：回看 + 复制

    private var historyCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("最近字幕")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                Spacer()
                Button {
                    let text = engine.history.reversed()
                        .map { "\($0.translated)\n\($0.original)" }
                        .joined(separator: "\n")
                    UIPasteboard.general.string = text
                    copiedHint = "已复制"
                } label: {
                    Text(copiedHint.isEmpty ? "复制最近字幕" : copiedHint)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Theme.textSecondary)
                }
                .buttonStyle(.plain)
            }
            ForEach(engine.history.prefix(5)) { entry in
                Button {
                    UIPasteboard.general.string = entry.translated
                    copiedHint = "已复制一句"
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(entry.translated)
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.leading)
                            .lineSpacing(3)
                        Text(entry.original)
                            .font(.system(size: 12))
                            .foregroundStyle(Theme.textTertiary)
                            .multilineTextAlignment(.leading)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            Text("点一句复制中文，点右上复制全部")
                .font(.system(size: 12))
                .foregroundStyle(Theme.textTertiary)
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardStyle()
    }

    // MARK: - 诊断（第二层小字区：出问题一眼定位，错误码都在）

    private var diagnostics: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                withAnimation(.easeInOut(duration: 0.25)) {
                    showDiagnostics.toggle()
                }
            } label: {
                HStack {
                    Text("诊断（出问题时点开）")
                        .font(.system(size: 13, weight: .medium))
                    Spacer()
                    Image(systemName: showDiagnostics ? "chevron.up" : "chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                }
                .foregroundStyle(Theme.textTertiary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if showDiagnostics {
            HStack(spacing: 10) {
                Text("声音")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.textTertiary)
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(Color.white.opacity(0.08))
                        Capsule()
                            .fill(Theme.accent)
                            .frame(width: geo.size.width * CGFloat(min(1, engine.audioLevel)))
                    }
                }
                .frame(width: 140, height: 6)
                Text(engine.audioLevel > 0.01 ? "有声音" : "没声音")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.textTertiary)
                Spacer()
            }
            diagnosticLine("\(engine.heartbeatText) · \(engine.recognitionStateText) · \(pip.stateText)")
            diagnosticLine("\(pip.possibleText) · \(pip.audioSessionText)")
            diagnosticLine(pip.frameDiagnosticText)
            diagnosticLine("\(engine.languagePackText)\(engine.lastTranslationError.isEmpty ? "" : " · \(engine.lastTranslationError)") · \(SharedConfig.diagnosticText)")
            diagnosticLine("\(engine.detectedLanguageText) · \(screenEngine.statusText)（最近识别 \(screenEngine.lastLineCount) 行）")
            Text("戴耳机也能用，不用开外放。只听直播/视频声音，不录你说话；屏幕画面只在本机识别，不存不上传。在线翻译兜底只发送要翻译的文字，不发送画面和声音。字幕目标说完约1~2秒出中文，要先听到词才能识别，不是零延迟。")
                .font(.system(size: 12))
                .foregroundStyle(Theme.textTertiary)
                .lineSpacing(4)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func diagnosticLine(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11.5, design: .monospaced))
            .foregroundStyle(Theme.textSecondary)
            .lineSpacing(3)
            .textSelection(.enabled)
    }

    private func prepareLanguagePack() {
        // 自动模式准备当前锁定/暂定语言的包，手动模式准备手动语言的包。
        // 去重+防抖：探测期暂定语言来回跳时不反复重置配置——
        // 每重置一次 .translationTask 就取消重跑、prepareTranslation
        // 重新来，语言包永远准备不完、会话反复失效（翻译空白帮凶）。
        // 单一事实源：永远准备引擎当前生效语言的包
        // （自动=锁定优先、手动=手动语言），不另算一份。
        let language = engine.effectiveTranslationLanguage
        let code = language.translationCode
        guard code != preparedSourceCode || translationConfig == nil else { return }
        preparePackTask?.cancel()
        // 已锁定/手动：立刻准备，不防抖；探测暂定才防抖防跳。
        let delay: UInt64 = (engine.isLanguageLocked || !autoLanguage)
            ? 0 : 1_500_000_000
        preparePackTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: delay)
            guard !Task.isCancelled, code != preparedSourceCode
                    || translationConfig == nil else { return }
            preparedSourceCode = code
            translationConfig = TranslationSession.Configuration(
                source: Locale.Language(identifier: code),
                target: Locale.Language(identifier: "zh-Hans")
            )
        }
    }

    /// 强制触发语言包下载：同语言对就 invalidate 配置重跑
    /// translationTask（旧版同码直接 return，下载弹窗永远不弹），
    /// 不同语言对就换新配置。prepareTranslation 负责真弹确认弹窗。
    private func forcePrepareLanguagePack() {
        preparePackTask?.cancel()
        let code = engine.effectiveTranslationLanguage.translationCode
        let sameCode = preparedSourceCode == code
            && translationConfig != nil
        preparedSourceCode = code
        engine.languagePackDownloading = true
        engine.languagePackText =
            "语言包下载中…（\(engine.effectiveTranslationLanguage.displayName)→中文，弹窗出现时点下载）"
        if sameCode {
            translationConfig?.invalidate()
        } else {
            translationConfig = TranslationSession.Configuration(
                source: Locale.Language(identifier: code),
                target: Locale.Language(identifier: "zh-Hans")
            )
        }
    }

    /// 延迟强制触发：等根视图上屏/设置 sheet 关掉再触发，
    /// 下载确认弹窗才弹得出来（挂在 sheet 上会被挡）。
    private func scheduleForcePackDownload(delayNanoseconds: UInt64) {
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: delayNanoseconds)
            guard scenePhase == .active else { return }
            forcePrepareLanguagePack()
        }
    }

    /// 检查页「下载语言包」按钮：先关设置，再触发系统下载当前语言对。
    private func downloadLanguagePack() {
        showSettings = false
        scheduleForcePackDownload(delayNanoseconds: 700_000_000)
    }

    /// 把评论/字幕窗状态同步给智能体巡查。
    private func syncAgentExternalState() {
        engine.agentScreenStatusText = screenEngine.statusText
        engine.agentPipActive = pip.isActive
        engine.agentPipUserClosed = pip.userClosedWindow
    }

}

// MARK: - 高级版视觉主题（只管样式，不碰逻辑）

private enum Theme {
    /// 近黑底，几乎纯黑，只留一点纵深。
    static let backgroundTop = Color(red: 0.045, green: 0.045, blue: 0.052)
    static let backgroundBottom = Color(red: 0.012, green: 0.012, blue: 0.016)
    /// 唯一主色：克制的青绿，只用在勾选、状态点、开关等小处。
    /// 主按钮用白底黑字，不用彩色大板。
    static let accent = Color(red: 0.36, green: 0.82, blue: 0.74)
    static let textSecondary = Color.white.opacity(0.55)
    static let textTertiary = Color.white.opacity(0.34)
    static let success = Color(red: 0.36, green: 0.82, blue: 0.55)
    static let warning = Color(red: 0.94, green: 0.70, blue: 0.30)
    static let danger = Color(red: 0.94, green: 0.44, blue: 0.44)
}

private extension View {
    /// 克制卡片：大圆角 + 极细描边，无阴影不发光（只剩设置/检查/历史用）。
    func cardStyle(borderColor: Color = Color.white.opacity(0.07)) -> some View {
        self
            .background(Color.white.opacity(0.03))
            .overlay(
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .stroke(borderColor, lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
    }
}

/// 画中画源视图：displayLayer 必须挂在真实视图层级里。
struct PiPSourceView: UIViewRepresentable {
    let pip: SubtitlePictureInPicture

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = UIColor(
            red: 0.055, green: 0.055, blue: 0.065,
            alpha: CGFloat(pip.backgroundOpacity)
        )
        pip.attach(to: view)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        uiView.backgroundColor = UIColor(
            red: 0.055, green: 0.055, blue: 0.065,
            alpha: CGFloat(pip.backgroundOpacity)
        )
        pip.layout(in: uiView)
    }
}

/// 系统广播选择按钮（RPSystemBroadcastPickerView 的 SwiftUI 包装）。
/// 覆盖在整个大按钮上：把内部按钮撑满整个区域，点大按钮哪里都触发；
/// 图标调成白色并由外层降透明度，中文标注在下层看得清。
struct BroadcastPickerView: UIViewRepresentable {
    let preferredExtension: String

    final class Coordinator {
        var lastStretchedBounds: CGRect = .zero
    }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> RPSystemBroadcastPickerView {
        let picker = RPSystemBroadcastPickerView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 104)
        )
        picker.preferredExtension = preferredExtension
        // 不显示麦克风开关：我们只抓系统声音，不录小谢的声音。
        picker.showsMicrophoneButton = false
        picker.tintColor = .white
        picker.backgroundColor = .clear
        stretchInnerButton(of: picker)
        return picker
    }

    func updateUIView(_ uiView: RPSystemBroadcastPickerView, context: Context) {
        uiView.preferredExtension = preferredExtension
        // 旧版每次界面重渲染都异步遍历子视图撑按钮，
        // 高频重渲染时主线程被反复占。只在尺寸真变时撑。
        guard context.coordinator.lastStretchedBounds != uiView.bounds else {
            return
        }
        context.coordinator.lastStretchedBounds = uiView.bounds
        stretchInnerButton(of: uiView)
    }

    /// 系统 picker 内部是一个居中的小按钮，把它撑满整个大按钮区域，
    /// 这样点大按钮的任何位置都能弹出共享窗口。
    private func stretchInnerButton(of picker: RPSystemBroadcastPickerView) {
        DispatchQueue.main.async {
            for button in Self.allButtons(in: picker) {
                button.frame = picker.bounds
                button.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                button.tintColor = .white
            }
        }
    }

    private static func allButtons(in view: UIView) -> [UIButton] {
        var result: [UIButton] = []
        for subview in view.subviews {
            if let button = subview as? UIButton {
                result.append(button)
            }
            result.append(contentsOf: allButtons(in: subview))
        }
        return result
    }
}
