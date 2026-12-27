import SwiftUI
import AVKit
import Translation
import UIKit
import MobileVLCKit

struct PlayerScreen: View {
    @EnvironmentObject private var library: LibraryStore
    let playlist: [MediaItem]
    let startIndex: Int

    var body: some View {
        PlayerContentView(library: library, playlist: playlist, startIndex: startIndex)
    }
}

struct HUDItem: Identifiable, Equatable {
    let id = UUID()
    let icon: String
    let text: String
    var progress: Double? = nil
}

struct PlayerContentView: View {
    @StateObject private var model: PlayerModel
    @StateObject private var speech = SpeechSubtitleGenerator()
    @StateObject private var pip = PiPManager()
    @Environment(\.dismiss) private var dismiss
    @AppStorage("nightShiftEnabled") private var nightShiftEnabled = false
    @AppStorage("autoSpeechEnabled") private var autoSpeechEnabled = true
    @AppStorage("translationEngine") private var translationEngine = "local"
    @AppStorage("qwenApiKey") private var qwenApiKey = ""
    @AppStorage("qwenEndpoint") private var qwenEndpoint = "https://dashscope.aliyuncs.com/compatible-mode/v1/chat/completions"
    @AppStorage("qwenModel") private var qwenModel = "qwen-plus"

    @State private var lastAutoSpeechPath: String?

    @State private var controlsVisible = true
    @State private var lastInteraction = Date()
    @State private var isScrubbing = false
    @State private var scrubTime: Double = 0
    @State private var scrubStart: Double = 0
    @State private var brightness: Double = Double(UIScreen.main.brightness)
    @State private var volume: Double = 1.0
    @State private var hud: HUDItem?
    @State private var hudTask: DispatchWorkItem?

    @State private var translationConfig: TranslationSession.Configuration?
    @State private var pendingTranslation: TranslationRequest?
    @State private var translationTask: Task<Void, Never>?
    @State private var translationStatusText = "正在翻译字幕…"

    init(library: LibraryStore, playlist: [MediaItem], startIndex: Int) {
        _model = StateObject(wrappedValue: PlayerModel(library: library, playlist: playlist, startIndex: startIndex))
    }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black.ignoresSafeArea()

                if model.engine == .vlc {
                    VLCVideoSurface(player: model.vlcPlayer)
                        .ignoresSafeArea()
                } else {
                    VideoSurfaceView(player: model.player) { layer in
                        pip.setup(player: model.player, layer: layer)
                    }
                    .ignoresSafeArea()
                }

                PlayerGestureLayer(
                    onSingleTap: { toggleControls() },
                    onDoubleTap: { x in handleDoubleTap(x) },
                    onBoost: { boosting in handleBoost(boosting) },
                    onVerticalDrag: { delta, isLeft, state in
                        handleVerticalDrag(delta: delta, isLeft: isLeft, state: state, height: geo.size.height)
                    },
                    onHorizontalDrag: { fraction, state in
                        handleHorizontalDrag(fraction: fraction, state: state)
                    }
                )
                .ignoresSafeArea()

                subtitleOverlay

                if controlsVisible {
                    controlsLayer
                        .transition(.opacity)
                }

                if let hud {
                    hudView(hud)
                }

                if speech.isWorking || model.isTranslating {
                    busyView
                }

                shortcutButtons
            }
        }
        .statusBarHidden()
        .animation(.easeInOut(duration: 0.2), value: controlsVisible)
        .onAppear {
            model.start()
            volume = model.volume
            brightness = Double(UIScreen.main.brightness)
            lastInteraction = Date()
            startAutoSpeechIfNeeded()
        }
        .onChange(of: model.mediaURL) { _, _ in
            startAutoSpeechIfNeeded()
        }
        .onDisappear {
            translationTask?.cancel()
            model.stop()
        }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if controlsVisible, model.isPlaying, !isScrubbing, Date().timeIntervalSince(lastInteraction) > 4.5 {
                    withAnimation { controlsVisible = false }
                }
            }
        }
        .onChange(of: model.translationRequest) { _, request in
            guard let request else { return }
            pendingTranslation = request
            translationStatusText = "正在翻译字幕…"
            translationTask?.cancel()
            translationTask = Task { @MainActor in
                await runTranslation(request)
            }
        }
        .translationTask(translationConfig) { session in
            guard let request = pendingTranslation else { return }
            do {
                try await session.prepareTranslation()
                let allCues = request.cues
                var translated: [SubtitleCue] = []
                let batchSize = 40
                var cursor = 0
                while cursor < allCues.count {
                    let end = min(cursor + batchSize, allCues.count)
                    let slice = Array(allCues[cursor..<end])
                    let requests = slice.map { TranslationSession.Request(sourceText: $0.text) }
                    let responses = try await session.translations(from: requests)
                    translated.append(contentsOf: zip(slice, responses).map { cue, response in
                        SubtitleCue(start: cue.start, end: cue.end, text: response.targetText)
                    })
                    cursor = end
                }
                await MainActor.run {
                    model.applyTranslation(translated)
                    translationConfig = nil
                }
            } catch {
                await MainActor.run {
                    model.translationFailed(error.localizedDescription)
                    translationConfig = nil
                }
            }
        }
        .alert("提示", isPresented: errorBinding) {
            Button("好", role: .cancel) {}
        } message: {
            Text(model.errorMessage ?? "")
        }
    }

    private var errorBinding: Binding<Bool> {
        Binding(
            get: { model.errorMessage != nil },
            set: { if !$0 { model.errorMessage = nil } }
        )
    }

    // MARK: - 字幕层

    @ViewBuilder
    private var subtitleOverlay: some View {
        if model.subtitleEnabled, let cue = model.cue {
            VStack {
                Spacer()
                Text(cue)
                    .font(.system(size: 23, weight: .semibold))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .background(Color.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .padding(.horizontal, 48)
                    .padding(.bottom, controlsVisible ? 130 : 44)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .allowsHitTesting(false)
            .animation(.easeInOut(duration: 0.2), value: controlsVisible)
        }
    }

    // MARK: - 控制层

    private var controlsLayer: some View {
        ZStack {
            VStack(spacing: 0) {
                LinearGradient(colors: [Color.black.opacity(0.7), .clear], startPoint: .top, endPoint: .bottom)
                    .frame(height: 150)
                Spacer()
                LinearGradient(colors: [.clear, Color.black.opacity(0.8)], startPoint: .top, endPoint: .bottom)
                    .frame(height: 190)
            }
            .ignoresSafeArea()
            .allowsHitTesting(false)

            VStack {
                topBar
                Spacer()
                centerControls
                Spacer()
                bottomBar
            }
        }
    }

    private var topBar: some View {
        HStack(spacing: 8) {
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 16, weight: .bold))
                    .frame(width: 40, height: 40)
                    .background(.ultraThinMaterial, in: Circle())
            }
            .accessibilityLabel("关闭")

            Text(model.title)
                .font(.headline)
                .lineLimit(1)
                .foregroundStyle(.white)
                .padding(.leading, 4)

            Spacer(minLength: 8)

            Button {
                nightShiftEnabled.toggle()
                lastInteraction = Date()
                flashHUD(HUDItem(
                    icon: nightShiftEnabled ? "moon.fill" : "moon",
                    text: nightShiftEnabled ? "夜间模式 开" : "夜间模式 关",
                    progress: nil
                ))
            } label: {
                Image(systemName: nightShiftEnabled ? "moon.fill" : "moon")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(nightShiftEnabled ? Color.orange : Color.primary)
                    .frame(width: 40, height: 40)
                    .background(.ultraThinMaterial, in: Circle())
            }
            .accessibilityLabel("夜间模式")

            AirPlayRouteButton()
                .frame(width: 40, height: 40)
                .background(.ultraThinMaterial, in: Circle())
                .clipShape(Circle())

            if model.engine == .av && pip.isSupported {
                Button {
                    pip.toggle()
                    lastInteraction = Date()
                } label: {
                    Image(systemName: pip.isActive ? "pip.exit" : "pip.enter")
                        .font(.system(size: 16, weight: .semibold))
                        .frame(width: 40, height: 40)
                        .background(.ultraThinMaterial, in: Circle())
                }
                .accessibilityLabel("画中画")
            }

            subtitleMenu

            rateMenu
        }
        .padding(.horizontal, 20)
        .padding(.top, 8)
    }

    private var shortcutButtons: some View {
        HStack(spacing: 0) {
            Button("") { model.skip(-10) }
                .keyboardShortcut(.leftArrow, modifiers: [])
            Button("") { model.togglePlay() }
                .keyboardShortcut(.space, modifiers: [])
            Button("") { model.skip(10) }
                .keyboardShortcut(.rightArrow, modifiers: [])
        }
        .frame(width: 0, height: 0)
        .opacity(0.001)
        .allowsHitTesting(false)
    }

    private var centerControls: some View {
        HStack(spacing: 56) {
            Button {
                model.skip(-10)
                bumpInteraction()
                flashHUD(HUDItem(icon: "gobackward.10", text: "-10 秒", progress: nil))
            } label: {
                Image(systemName: "gobackward.10")
                    .font(.system(size: 30, weight: .semibold))
            }
            Button {
                model.togglePlay()
                bumpInteraction()
            } label: {
                Image(systemName: model.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 38, weight: .bold))
                    .frame(width: 76, height: 76)
                    .background(.ultraThinMaterial, in: Circle())
            }
            Button {
                model.skip(10)
                bumpInteraction()
                flashHUD(HUDItem(icon: "goforward.10", text: "+10 秒", progress: nil))
            } label: {
                Image(systemName: "goforward.10")
                    .font(.system(size: 30, weight: .semibold))
            }
        }
        .foregroundStyle(.white)
        .shadow(color: .black.opacity(0.5), radius: 6)
    }

    private var bottomBar: some View {
        VStack(spacing: 8) {
            Slider(
                value: Binding(
                    get: { isScrubbing ? scrubTime : model.currentTime },
                    set: { newValue in scrubTime = newValue }
                ),
                in: 0...max(model.duration, 0.1),
                onEditingChanged: { editing in
                    lastInteraction = Date()
                    if editing {
                        isScrubbing = true
                        scrubTime = model.currentTime
                    } else {
                        model.seek(to: scrubTime)
                        isScrubbing = false
                    }
                }
            )
            .tint(.white)

            HStack {
                Text(formatTime(isScrubbing ? scrubTime : model.currentTime))
                Spacer()
                Text(formatTime(model.duration))
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.white.opacity(0.85))
        }
        .padding(.horizontal, 28)
        .padding(.bottom, 14)
    }

    private var subtitleMenu: some View {
        Menu {
            Toggle("显示字幕", isOn: Binding(
                get: { model.subtitleEnabled },
                set: { model.setSubtitle(enabled: $0) }
            ))

            Toggle("无字幕视频自动识别并翻译", isOn: $autoSpeechEnabled)

            if let mediaURL = model.mediaURL {
                let files = SubtitleLoader.subtitleFiles(for: mediaURL)
                if !files.isEmpty {
                    Menu("选择字幕文件") {
                        ForEach(files, id: \.self) { file in
                            Button(file.lastPathComponent) {
                                model.loadSubtitle(from: file)
                            }
                        }
                    }
                }
            }

            Divider()

            Button {
                startAutoSpeech()
            } label: {
                Label("自动识别字幕（自动判断语言）", systemImage: "waveform")
            }

            Divider()

            Button {
                startSpeech(language: "zh-CN")
            } label: {
                Label("自动识别字幕（中文）", systemImage: "waveform")
            }
            Button {
                startSpeech(language: "en-US")
            } label: {
                Label("自动识别字幕（英语）", systemImage: "waveform")
            }
            Button {
                startSpeech(language: "ja-JP")
            } label: {
                Label("自动识别字幕（日语）", systemImage: "waveform")
            }

            if !model.cues.isEmpty {
                Divider()

                Menu("翻译字幕") {
                    Button("翻译成中文") { model.requestTranslation(target: "zh-Hans") }
                    Button("翻译成英语") { model.requestTranslation(target: "en") }
                    Button("翻译成日语") { model.requestTranslation(target: "ja") }
                }

                if model.translatedCues != nil {
                    Toggle("显示译文", isOn: Binding(
                        get: { model.showingTranslation },
                        set: { model.setShowingTranslation($0) }
                    ))
                }

                Toggle("自动翻译成中文", isOn: $model.autoTranslate)
            }
        } label: {
            Group {
                if speech.isWorking || model.isTranslating {
                    ProgressView()
                        .tint(.white)
                } else {
                    Image(systemName: "captions.bubble")
                        .font(.system(size: 17, weight: .semibold))
                }
            }
            .frame(width: 40, height: 40)
            .background(.ultraThinMaterial, in: Circle())
        }
        .accessibilityLabel("字幕")
    }

    private var rateMenu: some View {
        Menu {
            ForEach([0.5, 0.75, 1.0, 1.25, 1.5, 2.0], id: \.self) { value in
                Button {
                    model.setRate(value)
                } label: {
                    if abs(model.rate - value) < 0.001 {
                        Label(rateText(value), systemImage: "checkmark")
                    } else {
                        Text(rateText(value))
                    }
                }
            }
        } label: {
            Text(rateText(model.rate))
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white)
                .frame(minWidth: 40, minHeight: 40)
                .padding(.horizontal, 6)
                .background(.ultraThinMaterial, in: Capsule())
        }
        .accessibilityLabel("倍速")
    }

    private func rateText(_ value: Double) -> String {
        if value == value.rounded() {
            return "\(Int(value))×"
        }
        var text = String(format: "%.2f", value)
        while text.hasSuffix("0") { text.removeLast() }
        if text.hasSuffix(".") { text.removeLast() }
        return text + "×"
    }

    // MARK: - HUD

    private func hudView(_ item: HUDItem) -> some View {
        VStack(spacing: 10) {
            Image(systemName: item.icon)
                .font(.system(size: 30, weight: .semibold))
            if let progress = item.progress {
                ProgressView(value: progress)
                    .frame(width: 150)
                    .tint(.white)
            }
            Text(item.text)
                .font(.subheadline.weight(.semibold))
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 24)
        .padding(.vertical, 18)
        .background(Color.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false)
    }

    private var busyView: some View {
        VStack(spacing: 10) {
            ProgressView()
                .tint(.white)
            Text(speech.isWorking ? speech.statusText : (model.isTranslating ? translationStatusText : "正在翻译字幕…"))
                .font(.subheadline.weight(.semibold))
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 24)
        .padding(.vertical, 18)
        .background(Color.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .allowsHitTesting(false)
    }

    private func flashHUD(_ item: HUDItem) {
        hud = item
        hudTask?.cancel()
        let task = DispatchWorkItem { [item] in
            if hud?.id == item.id { hud = nil }
        }
        hudTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: task)
    }

    // MARK: - 手势

    private func toggleControls() {
        controlsVisible.toggle()
        lastInteraction = Date()
    }

    private func bumpInteraction() {
        lastInteraction = Date()
        if !controlsVisible { controlsVisible = true }
    }

    private func handleDoubleTap(_ x: CGFloat) {
        lastInteraction = Date()
        haptic(.light)
        if x < 0.35 {
            model.skip(-10)
            flashHUD(HUDItem(icon: "gobackward.10", text: "-10 秒", progress: nil))
        } else if x > 0.65 {
            model.skip(10)
            flashHUD(HUDItem(icon: "goforward.10", text: "+10 秒", progress: nil))
        } else {
            model.togglePlay()
        }
    }

    private func handleBoost(_ boosting: Bool) {
        lastInteraction = Date()
        model.setBoost(boosting)
        if boosting {
            haptic(.medium)
            flashHUD(HUDItem(icon: "forward.fill", text: "2× 倍速播放中", progress: nil))
        }
    }

    private func handleVerticalDrag(delta: CGFloat, isLeft: Bool, state: UIGestureRecognizer.State, height: CGFloat) {
        guard height > 0 else { return }
        if state == .ended || state == .cancelled || state == .failed {
            haptic(.light)
            return
        }
        guard state == .changed else { return }
        lastInteraction = Date()
        let change = Double(-delta / height) * 1.6
        if isLeft {
            brightness = min(max(brightness + change, 0), 1)
            UIScreen.main.brightness = CGFloat(brightness)
            flashHUD(HUDItem(icon: "sun.max.fill", text: "亮度 \(Int(brightness * 100))%", progress: brightness))
        } else {
            volume = min(max(volume + change, 0), 1)
            model.setVolume(volume)
            let icon = volume <= 0.01 ? "speaker.slash.fill" : "speaker.wave.2.fill"
            flashHUD(HUDItem(icon: icon, text: "音量 \(Int(volume * 100))%", progress: volume))
        }
    }

    private func haptic(_ style: UIImpactFeedbackGenerator.FeedbackStyle = .light) {
        UIImpactFeedbackGenerator(style: style).impactOccurred()
    }

    private func handleHorizontalDrag(fraction: CGFloat, state: UIGestureRecognizer.State) {
        switch state {
        case .began:
            scrubStart = model.currentTime
            scrubTime = model.currentTime
            isScrubbing = true
        case .changed:
            let total = model.duration
            guard total > 0 else { return }
            scrubTime = min(max(scrubStart + Double(fraction) * total, 0), total)
            flashHUD(HUDItem(icon: "timer", text: "\(formatTime(scrubTime)) / \(formatTime(total))", progress: scrubTime / total))
        case .ended, .cancelled, .failed:
            model.seek(to: scrubTime)
            isScrubbing = false
            flashHUD(HUDItem(icon: "timer", text: formatTime(scrubTime), progress: nil))
        default:
            break
        }
    }

    // MARK: - 字幕翻译（在线 Qwen → 设备端大模型 → 系统离线翻译 → 逐级兜底）

    @MainActor
    private func runTranslation(_ request: TranslationRequest) async {
        let key = qwenApiKey.trimmingCharacters(in: .whitespacesAndNewlines)

        // 1. 选了在线 Qwen 且填了 Key：先走网络
        if translationEngine == "qwen", !key.isEmpty {
            translationStatusText = "正在用 Qwen 在线翻译字幕…"
            do {
                let translated = try await QwenSubtitleTranslator.translate(
                    cues: request.cues,
                    sourceHint: request.sourceHint,
                    target: request.target,
                    apiKey: key,
                    endpoint: qwenEndpoint,
                    model: qwenModel
                )
                guard !Task.isCancelled else { return }
                model.applyTranslation(translated)
                return
            } catch {
                // 断网 / Key 错误 / 额度用完 / 超时 → 自动退回本地
                print("Qwen translate failed: \(error.localizedDescription)")
            }
        }

        // 2. 设备端大模型（iPadOS 26+ 且开启 Apple Intelligence，离线可用）
        if LocalLLMSubtitleTranslator.isAvailable {
            translationStatusText = "正在用设备端大模型翻译字幕…"
            do {
                let translated = try await LocalLLMSubtitleTranslator.translate(cues: request.cues, target: request.target)
                guard !Task.isCancelled else { return }
                model.applyTranslation(translated)
                return
            } catch {
                print("Local LLM translate failed: \(error.localizedDescription)")
            }
        }

        // 3. 系统本地离线翻译包
        translationStatusText = "正在用离线翻译包翻译字幕…"
        translationConfig = TranslationSession.Configuration(
            source: request.sourceHint.map { Locale.Language(identifier: $0) },
            target: Locale.Language(identifier: request.target)
        )
    }

    // MARK: - 语音识别

    private func startAutoSpeechIfNeeded() {
        guard autoSpeechEnabled, !speech.isWorking, model.cues.isEmpty,
              let url = model.mediaURL, lastAutoSpeechPath != url.path else { return }
        lastAutoSpeechPath = url.path
        lastInteraction = Date()
        speech.generateAuto(mediaURL: url) { result in
            switch result {
            case .success(let cues):
                model.applyRecognizedCues(cues)
            case .failure(let error):
                model.reportError(error.message)
            }
        }
    }

    private func startAutoSpeech() {
        guard let url = model.mediaURL, !speech.isWorking else { return }
        lastInteraction = Date()
        lastAutoSpeechPath = url.path
        speech.generateAuto(mediaURL: url) { result in
            switch result {
            case .success(let cues):
                model.applyRecognizedCues(cues)
            case .failure(let error):
                model.reportError(error.message)
            }
        }
    }

    private func startSpeech(language: String) {
        guard let url = model.mediaURL else { return }
        lastInteraction = Date()
        lastAutoSpeechPath = url.path
        speech.generate(mediaURL: url, language: language) { result in
            switch result {
            case .success(let cues):
                model.applyRecognizedCues(cues)
            case .failure(let error):
                model.reportError(error.message)
            }
        }
    }
}

// MARK: - 视频画面

struct VideoSurfaceView: UIViewRepresentable {
    let player: AVPlayer
    var onLayerReady: (AVPlayerLayer) -> Void

    final class Coordinator {
        var didSetup = false
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> PlayerSurfaceUIView {
        let view = PlayerSurfaceUIView()
        view.backgroundColor = .black
        view.playerLayer.player = player
        view.playerLayer.videoGravity = .resizeAspect
        return view
    }

    func updateUIView(_ uiView: PlayerSurfaceUIView, context: Context) {
        if uiView.playerLayer.player !== player {
            uiView.playerLayer.player = player
        }
        if !context.coordinator.didSetup {
            context.coordinator.didSetup = true
            let layer = uiView.playerLayer
            let callback = onLayerReady
            DispatchQueue.main.async {
                callback(layer)
            }
        }
    }
}

final class PlayerSurfaceUIView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}

// MARK: - VLC 画面（全格式内核）

struct VLCVideoSurface: UIViewRepresentable {
    let player: VLCMediaPlayer

    func makeUIView(context: Context) -> VLCVideoContainerView {
        let view = VLCVideoContainerView()
        view.backgroundColor = .black
        player.drawable = view
        return view
    }

    func updateUIView(_ uiView: VLCVideoContainerView, context: Context) {
        if (player.drawable as? UIView) !== uiView {
            player.drawable = uiView
        }
    }
}

final class VLCVideoContainerView: UIView {}

// MARK: - 手势层

struct PlayerGestureLayer: UIViewRepresentable {
    var onSingleTap: () -> Void
    var onDoubleTap: (CGFloat) -> Void
    var onBoost: (Bool) -> Void
    var onVerticalDrag: (CGFloat, Bool, UIGestureRecognizer.State) -> Void
    var onHorizontalDrag: (CGFloat, UIGestureRecognizer.State) -> Void

    func makeUIView(context: Context) -> GestureCatcherView {
        let view = GestureCatcherView()
        view.backgroundColor = .clear
        return view
    }

    func updateUIView(_ uiView: GestureCatcherView, context: Context) {
        uiView.onSingleTap = onSingleTap
        uiView.onDoubleTap = onDoubleTap
        uiView.onBoost = onBoost
        uiView.onVerticalDrag = onVerticalDrag
        uiView.onHorizontalDrag = onHorizontalDrag
    }
}

final class GestureCatcherView: UIView {
    var onSingleTap: (() -> Void)?
    var onDoubleTap: ((CGFloat) -> Void)?
    var onBoost: ((Bool) -> Void)?
    var onVerticalDrag: ((CGFloat, Bool, UIGestureRecognizer.State) -> Void)?
    var onHorizontalDrag: ((CGFloat, UIGestureRecognizer.State) -> Void)?

    private var panIsVertical: Bool?
    private var panIsLeft = false
    private var lastTranslation: CGPoint = .zero

    override init(frame: CGRect) {
        super.init(frame: frame)
        setup()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setup()
    }

    private func setup() {
        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        addGestureRecognizer(doubleTap)

        let singleTap = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap))
        singleTap.require(toFail: doubleTap)
        addGestureRecognizer(singleTap)

        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
        longPress.minimumPressDuration = 0.4
        addGestureRecognizer(longPress)

        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        pan.maximumNumberOfTouches = 1
        addGestureRecognizer(pan)
    }

    @objc private func handleSingleTap() {
        onSingleTap?()
    }

    @objc private func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
        let x = bounds.width > 0 ? gesture.location(in: self).x / bounds.width : 0.5
        onDoubleTap?(x)
    }

    @objc private func handleLongPress(_ gesture: UILongPressGestureRecognizer) {
        switch gesture.state {
        case .began:
            onBoost?(true)
        case .ended, .cancelled, .failed:
            onBoost?(false)
        default:
            break
        }
    }

    @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
        let translation = gesture.translation(in: self)
        switch gesture.state {
        case .began:
            panIsVertical = nil
            panIsLeft = gesture.location(in: self).x < bounds.width / 2
            lastTranslation = .zero
        case .changed:
            if panIsVertical == nil {
                if max(abs(translation.x), abs(translation.y)) < 14 { return }
                panIsVertical = abs(translation.y) >= abs(translation.x)
                if panIsVertical == false {
                    onHorizontalDrag?(0, .began)
                }
            }
            if panIsVertical == true {
                let delta = translation.y - lastTranslation.y
                lastTranslation = translation
                onVerticalDrag?(delta, panIsLeft, .changed)
            } else {
                let fraction = bounds.width > 0 ? translation.x / bounds.width : 0
                onHorizontalDrag?(fraction, .changed)
            }
        case .ended, .cancelled, .failed:
            if panIsVertical == true {
                onVerticalDrag?(0, panIsLeft, gesture.state)
            } else if panIsVertical == false {
                let fraction = bounds.width > 0 ? translation.x / bounds.width : 0
                onHorizontalDrag?(fraction, gesture.state)
            }
            panIsVertical = nil
        default:
            break
        }
    }
}