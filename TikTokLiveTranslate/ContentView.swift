import ReplayKit
import SwiftUI
import Translation
import UIKit

/// 主界面：一眼会用，每个按键都有中文标注。
/// ① 自动识别语言（默认，不用选）→ ② 点蓝色大按钮开始共享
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
            ScrollView {
                VStack(spacing: 16) {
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
                .padding()
            }
            // 画中画源窗必须常驻可见：原来埋在滚动区中段，
            // 点蓝色共享按钮时它多半已滚出屏幕，系统判源层不在屏上，
            // 启动直接失败（1.1 真机 Failed to start）。固定右下角
            // 小窗既是源层，也能当字幕预览看。
            PiPSourceView(pip: pip)
                .frame(width: 168, height: 95)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(Color.white.opacity(0.25), lineWidth: 1)
                )
                .shadow(radius: 6)
                .padding(.trailing, 12)
                .padding(.bottom, 12)
            }
            .navigationTitle("直播翻译")
        }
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

    // MARK: - 顶部状态：四态大字

    private var statusTitle: String {
        if engine.speechPermissionDenied {
            return "语音识别没权限，去设置打开"
        }
        if !engine.isRunning {
            return "还没开始，点蓝色大按钮开始共享"
        }
        if engine.isBroadcastRunning {
            return engine.originalText.isEmpty
                ? "正在听，自动识别语言中"
                : "翻译中，窗飘在 TikTok 上"
        }
        if broadcastWasRunning {
            return "共享停了，点开始重新来"
        }
        return "还没开始，点蓝色大按钮开始共享"
    }

    private var statusColor: Color {
        if engine.speechPermissionDenied { return .red }
        if !engine.isRunning { return .gray }
        if engine.isBroadcastRunning {
            return engine.originalText.isEmpty ? .orange : .green
        }
        return broadcastWasRunning ? .red : .gray
    }

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 14, height: 14)
                Text(statusTitle)
                    .font(.title3.bold())
                Spacer()
            }
            Text(engine.statusText)
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(statusColor.opacity(0.14))
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    private var permissionBanner: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("语音识别权限没打开，字幕出不来。")
                .font(.headline)
            Text("点下面按钮去设置，在「隐私与安全性 → 语音识别」里打开「直播翻译」。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Button {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            } label: {
                Text("去设置打开语音识别")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 4)
            }
            .buttonStyle(.borderedProminent)
        }
        .padding()
        .background(Color.red.opacity(0.12))
        .clipShape(RoundedRectangle(cornerRadius: 14))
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
        VStack(alignment: .leading, spacing: 10) {
            Text("① 自动识别语言（默认）")
                .font(.headline)
            Button {
                autoLanguage = true
                showManualLanguages = false
            } label: {
                VStack(spacing: 4) {
                    Text(autoLanguage ? "自动识别 ✓ 不用选语言" : "点这里恢复自动识别")
                        .font(.title3.bold())
                    Text(engine.detectedLanguageText)
                        .font(.subheadline)
                        .opacity(0.9)
                    Text("主播说英/日/韩/西/泰/越/法/德，自己听、自己切、翻成中文")
                        .font(.footnote)
                        .opacity(0.85)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
                .background(autoLanguage ? Color.blue : Color.secondary.opacity(0.15))
                .foregroundStyle(autoLanguage ? Color.white : Color.primary)
                .clipShape(RoundedRectangle(cornerRadius: 14))
            }
            .buttonStyle(.plain)

            // 手动选语言只作兜底，收在第二层，一般不用打开。
            Button {
                showManualLanguages.toggle()
            } label: {
                HStack {
                    Text(autoLanguage
                         ? "手动选语言（兜底，一般不用）"
                         : "手动：\(SourceLanguage.by(id: selectedLanguageID).displayName)（点开可换）")
                        .font(.subheadline.bold())
                    Spacer()
                    Image(systemName: showManualLanguages ? "chevron.up" : "chevron.down")
                }
                .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)

            if showManualLanguages {
                LazyVGrid(
                    columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 4),
                    spacing: 10
                ) {
                    ForEach(orderedLanguages) { language in
                        Button {
                            selectLanguage(language)
                        } label: {
                            Text(language.displayName)
                                .font(.headline)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                                .background(
                                    !autoLanguage && selectedLanguageID == language.id
                                        ? Color.blue
                                        : Color.secondary.opacity(0.15)
                                )
                                .foregroundStyle(
                                    !autoLanguage && selectedLanguageID == language.id
                                        ? Color.white : Color.primary
                                )
                                .clipShape(RoundedRectangle(cornerRadius: 12))
                        }
                        .buttonStyle(.plain)
                    }
                }
                Text("手动选了就不再自动切；想恢复自动，点上面蓝色大按钮。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .padding()
        .background(Color.secondary.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 14))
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

    // MARK: - 第 2 步：开始共享（全屏最大最亮的蓝色大按钮）

    private var step2Share: some View {
        VStack(spacing: 8) {
            ZStack {
                RoundedRectangle(cornerRadius: 18)
                    .fill(Color.blue)
                VStack(spacing: 4) {
                    Text(engine.isBroadcastRunning ? "② 共享已开始 ✓" : "② 点这里开始共享")
                        .font(.title2.bold())
                        .foregroundStyle(.white)
                    Text("点完弹窗选「直播翻译」，再点「开始录制」")
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.9))
                    Text(autoOpenTikTok
                         ? "开始后会自动跳到 TikTok，字幕窗飘在上面"
                         : "开始后自己切到 TikTok，字幕窗飘在上面")
                        .font(.footnote)
                        .foregroundStyle(.white.opacity(0.85))
                }
                .padding(.vertical, 16)
                // 系统共享按钮覆盖在整个蓝色大按钮上，点哪里都算点它。
                // 原来只有一个看不见的小图标，用户找不到（2026-12-24 真机）。
                BroadcastPickerView(
                    preferredExtension: SharedConfig.broadcastExtensionBundleID
                )
                .opacity(0.06)
            }
            .frame(height: 104)
            Text("这是苹果规定的确认动作，每次开始都要点一次，绕不过去。红色提示是系统在共享，正常现象。")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
    }

    // MARK: - 第 3 步：去 TikTok

    private var step3TikTok: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("③ 去 TikTok 看直播/视频")
                    .font(.headline)
                Text(autoOpenTikTok
                     ? "共享开始后自动跳过去，字幕小窗飘在画面上：声音字幕在上，评论翻译在下，能拖动"
                     : "切到 TikTok 进直播间或看视频，字幕小窗飘在画面上，能拖动")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                pip.start()
                openTikTok()
            } label: {
                Text("打开\nTikTok")
                    .font(.headline)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
            }
            .buttonStyle(.borderedProminent)
        }
        .padding()
        .background(Color.secondary.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 14))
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

    // MARK: - 中文字幕框（不留空白）

    private var subtitlePreview: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("中文字幕")
                .font(.headline)
            ZStack {
                RoundedRectangle(cornerRadius: 16)
                    .fill(Color(red: 0.05, green: 0.05, blue: 0.08))
                    .frame(height: 190)
                VStack(spacing: 8) {
                    Text(engine.translatedText)
                        .font(.title3.bold())
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .shadow(radius: 4)
                    if pip.bilingual, !engine.originalText.isEmpty {
                        Text(engine.originalText)
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.8))
                            .multilineTextAlignment(.center)
                            .shadow(radius: 4)
                    }
                    if !screenEngine.lines.isEmpty {
                        Divider().background(Color.white.opacity(0.3))
                        VStack(alignment: .leading, spacing: 2) {
                            Text("屏幕（评论/标题）")
                                .font(.caption.bold())
                                .foregroundStyle(Color(red: 0.45, green: 0.8, blue: 1))
                            ForEach(Array(screenEngine.lines.enumerated()), id: \.offset) { _, line in
                                Text(line)
                                    .font(.subheadline)
                                    .foregroundStyle(.white.opacity(0.92))
                                    .lineLimit(1)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding()
            }
            Text(screenEngine.statusText)
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - 底部按键：每个都有中文标注

    private var bottomButtons: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                Button {
                    pip.start()
                } label: {
                    Text("飘出字幕窗")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                }
                .buttonStyle(.bordered)

                Button {
                    showSelfCheck.toggle()
                } label: {
                    Text("检查一下")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                }
                .buttonStyle(.bordered)
            }
            if engine.isRunning {
                Button(role: .destructive) {
                    stopAll()
                } label: {
                    Text("停止翻译")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                }
                .buttonStyle(.bordered)
                Text("停止后还要在状态栏/灵动岛点一下，停掉屏幕共享")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                Button {
                    engine.start()
                    screenEngine.start()
                    pip.update(original: "", translated: "正在听…")
                } label: {
                    Text("重新开始翻译")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                }
                .buttonStyle(.borderedProminent)
            }
        }
    }

    private func stopAll() {
        engine.stop()
        screenEngine.stop()
        pip.stop()
    }

    // MARK: - 常用设置：字号 / 双语 / 自动打开 TikTok

    private var settingsRow: some View {
        VStack(spacing: 12) {
            HStack {
                Text("字幕字号")
                    .font(.headline)
                Spacer()
                Picker("字幕字号", selection: $pip.fontSize) {
                    ForEach(SubtitleFontSize.allCases) { size in
                        Text(size.rawValue).tag(size)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 170)
            }
            Toggle(isOn: $pip.bilingual) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("双语字幕")
                        .font(.headline)
                    Text("中文下面带一行原文；关掉只显示中文")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            Toggle(isOn: $autoOpenTikTok) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("自动打开 TikTok")
                        .font(.headline)
                    Text("点开始共享后，字幕窗飘出并自动跳到 TikTok")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            Toggle(isOn: $screenTextEnabled) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("屏幕文字翻译（默认开）")
                        .font(.headline)
                    Text("自动读评论、标题、画面上的字翻成中文，显示在字幕窗下区。画面只在这台手机里识别，不存、不上传。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding()
        .background(Color.secondary.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    // MARK: - 一键检查：逐项打勾，卡哪显示哪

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
                    : "点蓝色大按钮开始共享，弹窗选直播翻译"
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
                    : "现在是手动模式，点①蓝色大按钮恢复自动"
            ),
            CheckItem(
                title: "屏幕文字翻译（评论/标题）",
                ok: screenTextEnabled
                    && (screenEngine.lastLineCount > 0 || !screenEngine.lines.isEmpty),
                hint: screenTextEnabled
                    ? screenEngine.statusText
                    : "已关闭，在下面设置里打开（默认开）"
            ),
        ]
    }

    private var selfCheckCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("检查一下")
                .font(.headline)
            ForEach(checkItems) { item in
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: item.ok ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .foregroundStyle(item.ok ? Color.green : Color.red)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.title)
                            .font(.subheadline.bold())
                        Text(item.hint)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
            }
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    // MARK: - 最近字幕：回看 + 复制

    private var historyCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("最近字幕")
                    .font(.headline)
                Spacer()
                Button {
                    let text = engine.history.reversed()
                        .map { "\($0.translated)\n\($0.original)" }
                        .joined(separator: "\n")
                    UIPasteboard.general.string = text
                    copiedHint = "已复制"
                } label: {
                    Text(copiedHint.isEmpty ? "复制最近字幕" : copiedHint)
                        .font(.subheadline.bold())
                }
            }
            ForEach(engine.history.prefix(5)) { entry in
                Button {
                    UIPasteboard.general.string = entry.translated
                    copiedHint = "已复制一句"
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(entry.translated)
                            .font(.subheadline.bold())
                            .foregroundStyle(.primary)
                            .multilineTextAlignment(.leading)
                        Text(entry.original)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.leading)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)
            }
            Text("点一句复制中文，点右上复制全部")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    // MARK: - 诊断行：出问题一眼定位

    private var diagnostics: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("声音")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                ProgressView(value: min(1, engine.audioLevel))
                    .frame(maxWidth: 140)
                Text(engine.audioLevel > 0.01 ? "有声音" : "没声音")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
            }
            Text("\(engine.heartbeatText) · \(engine.recognitionStateText) · \(pip.stateText)")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text("\(pip.possibleText) · \(pip.audioSessionText)")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text("\(engine.languagePackText) · \(SharedConfig.diagnosticText)")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text("\(engine.detectedLanguageText) · \(screenEngine.statusText)（最近识别 \(screenEngine.lastLineCount) 行）")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text("戴耳机也能用，不用开外放。只听直播/视频声音，不录你说话；屏幕画面只在本机识别，不存不上传。字幕目标说完约1~2秒出中文，要先听到词才能识别，不是零延迟。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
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

/// 画中画源视图：displayLayer 必须挂在真实视图层级里。
struct PiPSourceView: UIViewRepresentable {
    let pip: SubtitlePictureInPicture

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = UIColor(red: 0.05, green: 0.05, blue: 0.08, alpha: 1)
        pip.attach(to: view)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        pip.layout(in: uiView)
    }
}

/// 系统广播选择按钮（RPSystemBroadcastPickerView 的 SwiftUI 包装）。
/// 覆盖在蓝色大按钮上：把内部按钮撑满整个区域，点大按钮哪里都触发；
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
    /// 这样点蓝色大按钮的任何位置都能弹出共享窗口。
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
