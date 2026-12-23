import ReplayKit
import SwiftUI
import Translation
import UIKit

/// 主界面（高级版视觉）：复杂中透露简单——第一屏只看三步，
/// 诊断/检查/手动语言都收在第二层。深灰层次底、一个克制的蓝青主色、
/// 大圆角细描边卡片、字号层级拉开，不用霓虹发光。
/// ① 自动识别语言（默认，不用选）→ ② 点大按钮开始共享
/// （弹窗选「直播翻译」）→ ③ 自动跳到 TikTok，字幕小窗飘在画面上，
/// 声音字幕 + 屏幕评论/标题翻译全自动。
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
    @State private var broadcastWasRunning = false
    @State private var autoOpenedThisBroadcast = false
    @State private var showSelfCheck = false
    @State private var copiedHint = ""
    /// 点开始共享后自动打开 TikTok，默认开。
    @AppStorage("settings.autoOpenTikTok") private var autoOpenTikTok = true
    /// 自动识别主播语言，默认开（全自动不用手动选）。
    @AppStorage("settings.autoLanguage") private var autoLanguage = true
    /// 屏幕文字翻译（评论/标题），默认开。
    @AppStorage("settings.screenText") private var screenTextEnabled = true
    /// 手动选语言兜底区是否展开（第二层，一般不用）。
    @State private var showManualLanguages = false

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
                    VStack(spacing: 18) {
                        header
                        statusCard
                        if engine.speechPermissionDenied {
                            permissionBanner
                        }
                        step1Language
                        step2Share
                        step3TikTok
                        subtitlePreview
                        bottomButtons
                        settingsRow
                        if showSelfCheck {
                            selfCheckCard
                        }
                        if !engine.history.isEmpty {
                            historyCard
                        }
                        diagnostics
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
                    .frame(width: 168, height: 95)
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .stroke(Color.white.opacity(0.14), lineWidth: 1)
                    )
                    .shadow(color: .black.opacity(0.45), radius: 16, x: 0, y: 8)
                    .padding(.trailing, 16)
                    .padding(.bottom, 16)
            }
            .navigationTitle("直播翻译")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
        }
        .preferredColorScheme(.dark)
        .tint(Theme.accent)
        .onAppear {
            engine.sourceLanguage = SourceLanguage.by(id: selectedLanguageID)
            engine.setAutoMode(autoLanguage)
            updateLanguageLabel()
            prepareLanguagePack()
            engine.start()
            screenEngine.setEnabled(screenTextEnabled)
            screenEngine.start()
            pip.update(original: "", translated: "正在听…")
        }
        .onChange(of: autoLanguage) { _, auto in
            engine.setAutoMode(auto)
            updateLanguageLabel()
            prepareLanguagePack()
        }
        .onChange(of: screenTextEnabled) { _, enabled in
            screenEngine.setEnabled(enabled)
            if !enabled { pip.updateScreen(lines: []) }
        }
        .onChange(of: engine.activeLanguage) { _, _ in
            updateLanguageLabel()
            prepareLanguagePack()
        }
        .onChange(of: screenEngine.lines) { _, lines in
            pip.updateScreen(lines: lines)
        }
        // 首次使用时触发系统下载语言包，并把状态显示出来，不吞错误。
        .translationTask(translationConfig) { session in
            await MainActor.run {
                engine.languagePackText = "语言包检查/下载中…（第一次要联网等一会儿）"
            }
            do {
                try await session.prepareTranslation()
                await MainActor.run { engine.languagePackText = "翻译语言包已就绪" }
            } catch {
                await MainActor.run {
                    engine.languagePackText = "翻译语言包没就绪：联网后再选一次语言"
                }
            }
        }
        .onChange(of: engine.translatedText) { _, _ in
            pip.update(original: engine.originalText, translated: engine.translatedText)
        }
        .onChange(of: engine.originalText) { _, _ in
            pip.update(original: engine.originalText, translated: engine.translatedText)
        }
        .onChange(of: engine.isBroadcastRunning) { _, running in
            if running {
                broadcastWasRunning = true
                // 共享确认连接：先把字幕窗飘出来，再自动跳 TikTok。
                pip.start()
                if autoOpenTikTok, !autoOpenedThisBroadcast {
                    autoOpenedThisBroadcast = true
                    openTikTokAfterDelay()
                }
            } else {
                autoOpenedThisBroadcast = false
            }
        }
    }

    // MARK: - 顶部标题

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("直播翻译")
                .font(.system(size: 34, weight: .bold))
                .foregroundStyle(.white)
            Text("自动识别语言 · 实时中文字幕 · 屏幕评论翻译")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Theme.textSecondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, 4)
    }

    // MARK: - 顶部状态：四态大字

    private var statusTitle: String {
        if engine.speechPermissionDenied {
            return "语音识别没权限，去设置打开"
        }
        if !engine.isRunning {
            return "还没开始，点大按钮开始共享"
        }
        if engine.isBroadcastRunning {
            return engine.originalText.isEmpty
                ? "正在听，自动识别语言中"
                : "翻译中，窗飘在 TikTok 上"
        }
        if broadcastWasRunning {
            return "共享停了，点开始重新来"
        }
        return "还没开始，点大按钮开始共享"
    }

    private var statusColor: Color {
        if engine.speechPermissionDenied { return Theme.danger }
        if !engine.isRunning { return Color.white.opacity(0.35) }
        if engine.isBroadcastRunning {
            return engine.originalText.isEmpty ? Theme.warning : Theme.success
        }
        return broadcastWasRunning ? Theme.danger : Color.white.opacity(0.35)
    }

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                ZStack {
                    Circle()
                        .fill(statusColor.opacity(0.18))
                        .frame(width: 20, height: 20)
                    Circle()
                        .fill(statusColor)
                        .frame(width: 9, height: 9)
                }
                Text(statusTitle)
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(.white)
                Spacer()
            }
            Text(engine.statusText)
                .font(.system(size: 13))
                .foregroundStyle(Theme.textSecondary)
                .lineSpacing(3)
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardStyle()
    }

    private var permissionBanner: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("语音识别权限没打开，字幕出不来。")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.white)
            Text("点下面按钮去设置，在「隐私与安全性 → 语音识别」里打开「直播翻译」。")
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
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 13)
                    .background(Theme.accentGradient)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(.plain)
        }
        .padding(20)
        .cardStyle(borderColor: Theme.danger.opacity(0.35))
    }

    // MARK: - 步骤标题（小圆圈编号 + 标题）

    private func stepHeader(number: String, title: String) -> some View {
        HStack(spacing: 10) {
            Text(number)
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(Theme.accent)
                .frame(width: 24, height: 24)
                .background(Circle().stroke(Theme.accent.opacity(0.55), lineWidth: 1.2))
            Text(title)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.white)
            Spacer()
        }
    }

    // MARK: - 第 1 步：自动识别语言（默认，最大最亮；手动只是兜底）

    private var orderedLanguages: [SourceLanguage] {
        let recent = recentLanguageIDs.compactMap { id in
            SourceLanguage.all.first(where: { $0.id == id })
        }
        let rest = SourceLanguage.all.filter { !recentLanguageIDs.contains($0.id) }
        return recent + rest
    }

    private var step1Language: some View {
        VStack(alignment: .leading, spacing: 14) {
            stepHeader(number: "1", title: "自动识别语言（默认）")
            Button {
                autoLanguage = true
                showManualLanguages = false
            } label: {
                VStack(spacing: 6) {
                    Text(autoLanguage ? "自动识别 ✓ 不用选语言" : "点这里恢复自动识别")
                        .font(.system(size: 19, weight: .semibold))
                    Text(engine.detectedLanguageText)
                        .font(.system(size: 13, weight: .medium))
                        .opacity(0.85)
                    Text("主播说英/日/韩/西/泰/越/法/德，自己听、自己切、翻成中文")
                        .font(.system(size: 12))
                        .opacity(0.7)
                        .multilineTextAlignment(.center)
                }
                .foregroundStyle(autoLanguage ? Color.white : Theme.textSecondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 20)
                .padding(.horizontal, 16)
                .background {
                    if autoLanguage {
                        Theme.accentGradient
                    } else {
                        Color.white.opacity(0.05)
                    }
                }
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .stroke(
                            autoLanguage
                                ? Color.white.opacity(0.18)
                                : Color.white.opacity(0.09),
                            lineWidth: 1
                        )
                )
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                .shadow(
                    color: autoLanguage ? Theme.accent.opacity(0.28) : .clear,
                    radius: 16, x: 0, y: 8
                )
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
                                .foregroundStyle(selected ? Color.white : Theme.textSecondary)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 11)
                                .background {
                                    if selected {
                                        Theme.accentGradient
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
        .padding(20)
        .cardStyle()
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

    // MARK: - 第 2 步：开始共享（全屏最大最亮的主按钮）

    private var step2Share: some View {
        VStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .fill(Theme.accentGradient)
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .stroke(Color.white.opacity(0.2), lineWidth: 1)
                VStack(spacing: 6) {
                    HStack(spacing: 10) {
                        Text("2")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 24, height: 24)
                            .background(Circle().stroke(Color.white.opacity(0.65), lineWidth: 1.2))
                        Text(engine.isBroadcastRunning ? "共享已开始 ✓" : "点这里开始共享")
                            .font(.system(size: 22, weight: .bold))
                            .foregroundStyle(.white)
                    }
                    Text("点完弹窗选「直播翻译」，再点「开始录制」")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.white.opacity(0.85))
                    Text(autoOpenTikTok
                         ? "开始后会自动跳到 TikTok，字幕窗飘在上面"
                         : "开始后自己切到 TikTok，字幕窗飘在上面")
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.7))
                }
                .padding(.vertical, 20)
                // 系统共享按钮覆盖在整个大按钮上，点哪里都算点它。
                // 原来只有一个看不见的小图标，用户找不到（2026-12-24 真机）。
                BroadcastPickerView(
                    preferredExtension: SharedConfig.broadcastExtensionBundleID
                )
                .opacity(0.06)
            }
            .frame(height: 112)
            .shadow(color: Theme.accent.opacity(0.3), radius: 20, x: 0, y: 10)
            Text("这是苹果规定的确认动作，每次开始都要点一次，绕不过去。红色提示是系统在共享，正常现象。")
                .font(.system(size: 12))
                .foregroundStyle(Theme.textTertiary)
                .multilineTextAlignment(.center)
                .lineSpacing(3)
                .padding(.horizontal, 8)
        }
    }

    // MARK: - 第 3 步：去 TikTok

    private var step3TikTok: some View {
        VStack(alignment: .leading, spacing: 12) {
            stepHeader(number: "3", title: "去 TikTok 看直播/视频")
            HStack(spacing: 14) {
                Text(autoOpenTikTok
                     ? "共享开始后自动跳过去，字幕小窗飘在画面上：声音字幕在上，评论翻译在下，能拖动"
                     : "切到 TikTok 进直播间或看视频，字幕小窗飘在画面上，能拖动")
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.textSecondary)
                    .lineSpacing(4)
                Spacer()
                Button {
                    pip.start()
                    openTikTok()
                } label: {
                    Text("打开 TikTok")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 11)
                        .background(Theme.accentGradient)
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(20)
        .cardStyle()
    }

    private func openTikTokAfterDelay() {
        // 必须在前台先把字幕窗启动占位再跳 TikTok：切后台后手动
        // 启动会被系统拒。等窗飘出再跳，最多等 4 秒（等不到也跳，
        // 回来点「飘出字幕窗」可恢复，诊断行会写失败原因）。
        Task { @MainActor in
            for _ in 0..<16 {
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

    // MARK: - 中文字幕框（玻璃屏，不留空白）

    private var subtitlePreview: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("中文字幕")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.white)
            ZStack {
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [
                                Color(red: 0.09, green: 0.11, blue: 0.16),
                                Color(red: 0.05, green: 0.06, blue: 0.09),
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .stroke(Color.white.opacity(0.1), lineWidth: 1)
                VStack(spacing: 10) {
                    Text(engine.translatedText)
                        .font(.system(size: 24, weight: .semibold))
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .lineSpacing(6)
                    if pip.bilingual, !engine.originalText.isEmpty {
                        Text(engine.originalText)
                            .font(.system(size: 14))
                            .foregroundStyle(.white.opacity(0.55))
                            .multilineTextAlignment(.center)
                            .lineSpacing(4)
                    }
                    if !screenEngine.lines.isEmpty {
                        Rectangle()
                            .fill(Color.white.opacity(0.12))
                            .frame(height: 1)
                            .padding(.vertical, 2)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("屏幕 · 评论/标题")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(Theme.accentSoft)
                            ForEach(Array(screenEngine.lines.enumerated()), id: \.offset) { _, line in
                                Text(line)
                                    .font(.system(size: 14))
                                    .foregroundStyle(.white.opacity(0.88))
                                    .lineLimit(1)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(22)
            }
            .frame(minHeight: 196)
            .shadow(color: .black.opacity(0.35), radius: 18, x: 0, y: 10)
            Text(screenEngine.statusText)
                .font(.system(size: 12))
                .foregroundStyle(Theme.textTertiary)
        }
    }

    // MARK: - 底部按键：每个都有中文标注

    private func secondaryButtonLabel(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
            .background(Color.white.opacity(0.06))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(Color.white.opacity(0.09), lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var bottomButtons: some View {
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                Button {
                    pip.start()
                } label: {
                    secondaryButtonLabel("飘出字幕窗")
                }
                .buttonStyle(.plain)

                Button {
                    withAnimation(.easeInOut(duration: 0.25)) {
                        showSelfCheck.toggle()
                    }
                } label: {
                    secondaryButtonLabel("检查一下")
                }
                .buttonStyle(.plain)
            }
            if engine.isRunning {
                Button(role: .destructive) {
                    stopAll()
                } label: {
                    Text("停止翻译")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Theme.danger)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(Theme.danger.opacity(0.1))
                        .overlay(
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .stroke(Theme.danger.opacity(0.25), lineWidth: 1)
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
                .buttonStyle(.plain)
                Text("停止后还要在状态栏/灵动岛点一下，停掉屏幕共享")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.textTertiary)
            } else {
                Button {
                    engine.start()
                    screenEngine.start()
                    pip.update(original: "", translated: "正在听…")
                } label: {
                    Text("重新开始翻译")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(Theme.accentGradient)
                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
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
            Toggle(isOn: $pip.bilingual) {
                settingLabel("双语字幕", "中文下面带一行原文；关掉只显示中文")
            }
            rowDivider
            Toggle(isOn: $autoOpenTikTok) {
                settingLabel("自动打开 TikTok", "点开始共享后，字幕窗飘出并自动跳到 TikTok")
            }
            rowDivider
            Toggle(isOn: $screenTextEnabled) {
                settingLabel(
                    "屏幕文字翻译（默认开）",
                    "自动读评论、标题、画面上的字翻成中文，显示在字幕窗下区。画面只在这台手机里识别，不存、不上传。"
                )
            }
        }
        .padding(20)
        .cardStyle()
    }

    // MARK: - 一键检查：逐项打勾，卡哪显示哪（第二层）

    private struct CheckItem: Identifiable {
        let id = UUID()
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
                    ? "去设置 → 隐私与安全性 → 语音识别，打开直播翻译"
                    : "已允许"
            ),
            CheckItem(
                title: "翻译语言包",
                ok: engine.languagePackText.contains("已就绪"),
                hint: engine.languagePackText
            ),
            CheckItem(
                title: "共享连接（扩展心跳）",
                ok: engine.isBroadcastRunning,
                hint: engine.isBroadcastRunning
                    ? engine.heartbeatText
                    : "点大按钮开始共享，弹窗选直播翻译"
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
                hint: pip.isActive ? "已飘出" : pip.stateText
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
                    : "现在是手动模式，点第 1 步大按钮恢复自动"
            ),
            CheckItem(
                title: "屏幕文字翻译（评论/标题）",
                ok: screenTextEnabled
                    && (screenEngine.lastLineCount > 0 || !screenEngine.lines.isEmpty),
                hint: screenTextEnabled
                    ? screenEngine.statusText
                    : "已关闭，在上面设置里打开（默认开）"
            ),
        ]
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
                        .foregroundStyle(Theme.accentSoft)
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
            Text("诊断")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Theme.textSecondary)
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
            diagnosticLine("\(engine.languagePackText) · \(SharedConfig.diagnosticText)")
            diagnosticLine("\(engine.detectedLanguageText) · \(screenEngine.statusText)（最近识别 \(screenEngine.lastLineCount) 行）")
            Text("戴耳机也能用，不用开外放。只听直播/视频声音，不录你说话；屏幕画面只在本机识别，不存不上传。字幕目标说完约1~2秒出中文，要先听到词才能识别，不是零延迟。")
                .font(.system(size: 12))
                .foregroundStyle(Theme.textTertiary)
                .lineSpacing(4)
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardStyle()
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
        let language = autoLanguage
            ? engine.activeLanguage
            : SourceLanguage.by(id: selectedLanguageID)
        translationConfig = TranslationSession.Configuration(
            source: Locale.Language(identifier: language.translationCode),
            target: Locale.Language(identifier: "zh-Hans")
        )
    }
}

// MARK: - 高级版视觉主题（只管样式，不碰逻辑）

private enum Theme {
    /// 深灰层次底（带冷灰蓝，不是纯黑）。
    static let backgroundTop = Color(red: 0.075, green: 0.085, blue: 0.115)
    static let backgroundBottom = Color(red: 0.038, green: 0.045, blue: 0.065)
    /// 克制的蓝青主色，只用在主按钮和关键状态。
    static let accent = Color(red: 0.16, green: 0.55, blue: 0.92)
    static let accentSoft = Color(red: 0.45, green: 0.72, blue: 0.98)
    static let accentGradient = LinearGradient(
        colors: [
            Color(red: 0.20, green: 0.58, blue: 0.94),
            Color(red: 0.10, green: 0.42, blue: 0.84),
        ],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )
    static let textSecondary = Color.white.opacity(0.58)
    static let textTertiary = Color.white.opacity(0.38)
    static let success = Color(red: 0.30, green: 0.82, blue: 0.52)
    static let warning = Color(red: 0.96, green: 0.70, blue: 0.28)
    static let danger = Color(red: 0.96, green: 0.42, blue: 0.42)
}

private extension View {
    /// 高级卡片：大圆角 + 极细描边 + 轻阴影，不发光。
    func cardStyle(borderColor: Color = Color.white.opacity(0.08)) -> some View {
        self
            .background(Color.white.opacity(0.045))
            .overlay(
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .stroke(borderColor, lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
            .shadow(color: .black.opacity(0.28), radius: 18, x: 0, y: 10)
    }
}

/// 画中画源视图：displayLayer 必须挂在真实视图层级里。
struct PiPSourceView: UIViewRepresentable {
    let pip: SubtitlePictureInPicture

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = UIColor(red: 0.06, green: 0.07, blue: 0.10, alpha: 1)
        pip.attach(to: view)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        pip.layout(in: uiView)
    }
}

/// 系统广播选择按钮（RPSystemBroadcastPickerView 的 SwiftUI 包装）。
/// 覆盖在整个大按钮上：把内部按钮撑满整个区域，点大按钮哪里都触发；
/// 图标调成白色并由外层降透明度，中文标注在下层看得清。
struct BroadcastPickerView: UIViewRepresentable {
    let preferredExtension: String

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
