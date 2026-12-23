import ReplayKit
import SwiftUI
import Translation

/// 主界面：一眼会用。
/// 1. 选主播语言；2. 点开始；3. 点系统共享按钮选「直播翻译」；
/// 4. 切到 TikTok 进直播间，字幕窗飘在 TikTok 上。
struct ContentView: View {
    @StateObject private var engine = TranscriptionEngine()
    @StateObject private var pip = SubtitlePictureInPicture()
    @State private var selectedLanguageID: String =
        SharedConfig.sharedDefaults?.string(forKey: SharedConfig.sourceLanguageKey)
        ?? SourceLanguage.fallback.id
    @State private var translationConfig: TranslationSession.Configuration?
    @State private var started = false

    /// Broadcast 扩展的 bundle id，系统共享面板靠它找到我们的扩展。
    private let broadcastExtensionBundleID = "com.xiaoxie.TikTokLiveTranslate.BroadcastExtension"

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                statusCard
                languagePicker
                subtitlePreview
                controls
                steps
                Spacer()
            }
            .padding()
            .navigationTitle("直播翻译")
        }
        // 首次使用时触发系统下载语言包（识别/翻译都要）。
        .translationTask(translationConfig) { session in
            try? await session.prepareTranslation()
        }
        .onChange(of: engine.translatedText) { _, _ in
            pip.update(original: engine.originalText, translated: engine.translatedText)
        }
        .onChange(of: engine.originalText) { _, _ in
            pip.update(original: engine.originalText, translated: engine.translatedText)
        }
    }

    private var statusCard: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(engine.isBroadcastRunning ? Color.green : Color.orange)
                .frame(width: 12, height: 12)
            Text(engine.statusText)
                .font(.headline)
            Spacer()
        }
        .padding()
        .background(Color.secondary.opacity(0.12))
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    private var languagePicker: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("主播说什么语言").font(.subheadline).foregroundStyle(.secondary)
            Picker("主播语言", selection: $selectedLanguageID) {
                ForEach(SourceLanguage.all) { language in
                    Text(language.displayName).tag(language.id)
                }
            }
            .pickerStyle(.segmented)
            .onChange(of: selectedLanguageID) { _, newValue in
                engine.sourceLanguage = SourceLanguage.by(id: newValue)
                prepareLanguagePack()
            }
        }
    }

    private var subtitlePreview: some View {
        ZStack {
            PiPSourceView(pip: pip)
                .frame(height: 200)
                .clipShape(RoundedRectangle(cornerRadius: 16))
            if !started {
                VStack(spacing: 8) {
                    Text(engine.translatedText)
                        .font(.title3.bold())
                        .multilineTextAlignment(.center)
                    if !engine.originalText.isEmpty {
                        Text(engine.originalText)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                }
                .padding()
            }
        }
    }

    private var controls: some View {
        VStack(spacing: 14) {
            if !started {
                Button {
                    startAll()
                } label: {
                    Text("开始翻译")
                        .font(.title3.bold())
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent)
            } else {
                // 系统屏幕共享按钮：点它，在弹窗里选「直播翻译」再点开始直播。
                // 这是 iOS 规定动作，每次开始都要确认一次，绕不过去。
                BroadcastPickerView(preferredExtension: broadcastExtensionBundleID)
                    .frame(height: 52)
                Text("点上面按钮，选「直播翻译」，再点「开始直播」，然后切到 TikTok 进直播间")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button(role: .destructive) {
                    stopAll()
                } label: {
                    Text("停止")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
        }
    }

    private var steps: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("用法").font(.headline)
            Text("1. 选主播语言，点「开始翻译」")
            Text("2. 点共享按钮，选「直播翻译」开始")
            Text("3. 切到 TikTok 进直播间，字幕窗飘在画面上")
            Text("4. 字幕窗能拖动；不用了点窗上的关闭，或回这里点停止")
            Text("戴耳机也能用，不用开外放。红色状态栏是系统在共享屏幕，正常现象。")
                .foregroundStyle(.secondary)
        }
        .font(.subheadline)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func startAll() {
        started = true
        engine.sourceLanguage = SourceLanguage.by(id: selectedLanguageID)
        prepareLanguagePack()
        engine.start()
        pip.update(original: "", translated: "字幕准备中…")
        pip.start()
    }

    private func stopAll() {
        started = false
        engine.stop()
        pip.stop()
    }

    private func prepareLanguagePack() {
        let language = SourceLanguage.by(id: selectedLanguageID)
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
struct BroadcastPickerView: UIViewRepresentable {
    let preferredExtension: String

    func makeUIView(context: Context) -> RPSystemBroadcastPickerView {
        let picker = RPSystemBroadcastPickerView(frame: CGRect(x: 0, y: 0, width: 60, height: 60))
        picker.preferredExtension = preferredExtension
        // 不显示麦克风开关：我们只抓系统声音，不录小谢的声音。
        picker.showsMicrophoneButton = false
        return picker
    }

    func updateUIView(_ uiView: RPSystemBroadcastPickerView, context: Context) {}
}
