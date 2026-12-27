import Foundation
import AVFoundation
import NaturalLanguage
import MobileVLCKit

struct TranslationRequest: Equatable {
    let id = UUID()
    let cues: [SubtitleCue]
    let sourceHint: String?
    let target: String
}

/// 播放内核：AVPlayer（苹果原生，支持画中画）优先；不支持的格式自动用 VLC 内核（全格式）
final class PlayerModel: NSObject, ObservableObject, VLCMediaPlayerDelegate {
    enum Engine {
        case av
        case vlc
    }

    let player = AVPlayer()
    let vlcPlayer = VLCMediaPlayer()
    let playlist: [MediaItem]
    private let library: LibraryStore

    @Published private(set) var engine: Engine = .av
    @Published var index: Int
    @Published var currentTime: Double = 0
    @Published var duration: Double = 0
    @Published var cue: String?
    @Published var errorMessage: String?
    @Published var subtitleEnabled = true
    @Published var title: String = ""
    @Published var isPlaying = false
    @Published var rate: Double = 1.0
    @Published var volume: Double = 1.0
    @Published var isBoosting = false
    @Published var cues: [SubtitleCue] = []
    @Published var translatedCues: [SubtitleCue]?
    @Published var showingTranslation = false
    @Published var translationRequest: TranslationRequest?
    @Published var isTranslating = false
    @Published var autoTranslate = true

    @Published private(set) var mediaURL: URL?

    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var statusObservation: NSKeyValueObservation?
    private var timeControlObservation: NSKeyValueObservation?
    private var savedTick = Date.distantPast
    private var started = false
    private var currentLoadedPath: String?
    private var forceVLCForPath: String?
    private var pendingVLCSeek: Double?
    private var vlcSubtitleDisabled = false
    private var loadGeneration = 0

    init(library: LibraryStore, playlist: [MediaItem], startIndex: Int) {
        self.library = library
        self.playlist = playlist
        let clamped = playlist.isEmpty ? 0 : min(max(startIndex, 0), playlist.count - 1)
        self.index = clamped
        self.title = playlist.indices.contains(clamped) ? playlist[clamped].name : ""
        super.init()
        vlcPlayer.delegate = self
        configureAudioSession()
        observePlaybackState()
        addTimeObserver()
        addEndObserver()
        player.volume = Float(volume)
        vlcPlayer.audio?.volume = 100
    }

    deinit {
        if let timeObserver {
            player.removeTimeObserver(timeObserver)
        }
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
        statusObservation?.invalidate()
        timeControlObservation?.invalidate()
        vlcPlayer.stop()
        vlcPlayer.delegate = nil
    }

    private func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .moviePlayback)
        try? session.setActive(true)
    }

    private func observePlaybackState() {
        timeControlObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            guard let self, self.engine == .av else { return }
            let playing = player.timeControlStatus == .playing
            DispatchQueue.main.async {
                guard self.engine == .av else { return }
                self.isPlaying = playing
            }
        }
    }

    private func addTimeObserver() {
        let interval = CMTime(seconds: 0.2, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            guard let self, self.engine == .av else { return }
            let seconds = time.seconds
            guard seconds.isFinite else { return }
            self.currentTime = seconds
            self.updateCue(at: seconds)
            self.saveProgressIfNeeded(seconds)
        }
    }

    private func addEndObserver() {
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self,
                  let item = notification.object as? AVPlayerItem,
                  item === self.player.currentItem,
                  self.engine == .av else { return }
            self.handlePlaybackEnded()
        }
    }

    func start() {
        guard !started else { return }
        started = true
        loadCurrent(autoPlay: true)
    }

    func stop() {
        saveProgressNow()
        loadGeneration += 1
        switch engine {
        case .av:
            player.pause()
            player.replaceCurrentItem(with: nil)
        case .vlc:
            vlcPlayer.stop()
            vlcPlayer.media = nil
        }
    }

    private func stopEngines() {
        player.pause()
        player.replaceCurrentItem(with: nil)
        statusObservation?.invalidate()
        statusObservation = nil
        vlcPlayer.stop()
    }

    // MARK: - 加载

    func loadCurrent(autoPlay: Bool) {
        guard playlist.indices.contains(index),
              let url = library.url(for: playlist[index].path) else {
            errorMessage = "找不到文件"
            return
        }
        let item = playlist[index]
        if currentLoadedPath != item.path {
            currentLoadedPath = item.path
            forceVLCForPath = nil
        }
        let useVLC = forceVLCForPath == item.path || MediaKind.usesVLC(fileName: item.name)

        loadGeneration += 1
        let generation = loadGeneration

        mediaURL = url
        title = item.name
        errorMessage = nil
        currentTime = 0
        duration = 0
        cue = nil
        translatedCues = nil
        showingTranslation = false
        isTranslating = false
        translationRequest = nil
        isBoosting = false
        pendingVLCSeek = nil
        vlcSubtitleDisabled = false
        cues = SubtitleLoader.loadCues(for: url)
        subtitleEnabled = !cues.isEmpty
        library.markPlayed(path: item.path)

        stopEngines()
        engine = useVLC ? .vlc : .av
        isPlaying = false

        let saved = library.savedTime(for: item.path)

        if useVLC {
            let media = VLCMedia(url: url)
            vlcPlayer.media = media
            vlcPlayer.rate = Float(rate)
            vlcPlayer.audio?.volume = Int32(volume * 100)
            vlcPlayer.play()
            if saved > 3 {
                pendingVLCSeek = saved
                currentTime = saved
            }
        } else {
            let asset = AVURLAsset(url: url)
            let playerItem = AVPlayerItem(asset: asset)
            statusObservation?.invalidate()
            statusObservation = playerItem.observe(\.status, options: [.new]) { [weak self] item, _ in
                guard item.status == .failed else { return }
                let message = item.error?.localizedDescription ?? "系统解码器不支持这个格式"
                DispatchQueue.main.async {
                    guard let self, self.engine == .av, self.loadGeneration == generation else { return }
                    if self.forceVLCForPath != self.currentLoadedPath {
                        // AVPlayer 播不了：自动回退到 VLC 内核
                        self.forceVLCForPath = self.currentLoadedPath
                        self.loadCurrent(autoPlay: true)
                    } else {
                        self.errorMessage = message
                    }
                }
            }
            player.replaceCurrentItem(with: playerItem)
            loadDuration(from: asset, generation: generation)
            if saved > 3 {
                player.seek(
                    to: CMTime(seconds: saved, preferredTimescale: 600),
                    toleranceBefore: .zero,
                    toleranceAfter: .zero
                )
                currentTime = saved
            }
            if autoPlay {
                player.play()
                player.rate = Float(rate)
            }
        }
        if !cues.isEmpty {
            updateCue(at: currentTime)
            requestAutoTranslationIfNeeded()
        }
    }

    private func loadDuration(from asset: AVURLAsset, generation: Int) {
        Task { [weak self] in
            guard let loaded = try? await asset.load(.duration) else { return }
            let seconds = loaded.seconds
            guard seconds.isFinite, seconds > 0 else { return }
            DispatchQueue.main.async {
                guard let self, self.engine == .av, self.loadGeneration == generation else { return }
                self.duration = seconds
            }
        }
    }

    // MARK: - VLC 内核回调

    @objc func mediaPlayerStateChanged(_ aNotification: Notification) {
        guard engine == .vlc else { return }
        let state = vlcPlayer.state
        let generation = loadGeneration
        DispatchQueue.main.async { [weak self] in
            guard let self, self.engine == .vlc, self.loadGeneration == generation else { return }
            switch state {
            case .playing:
                self.isPlaying = true
                if let seek = self.pendingVLCSeek {
                    self.pendingVLCSeek = nil
                    self.vlcPlayer.time = VLCTime(int: Int32(seek * 1000))
                    self.currentTime = seek
                }
                self.disableVLCSubtitleIfNeeded()
                self.updateVLCDuration()
            case .paused, .stopped:
                self.isPlaying = false
            case .ended:
                self.isPlaying = false
                self.handlePlaybackEnded()
            case .error:
                self.isPlaying = false
                self.errorMessage = "无法播放这个文件"
            default:
                break
            }
        }
    }

    @objc func mediaPlayerTimeChanged(_ aNotification: Notification) {
        guard engine == .vlc else { return }
        let ms = vlcPlayer.time.intValue
        let generation = loadGeneration
        DispatchQueue.main.async { [weak self] in
            guard let self, self.engine == .vlc, self.loadGeneration == generation else { return }
            let seconds = Double(ms) / 1000.0
            if seconds.isFinite, seconds >= 0 {
                self.currentTime = seconds
                self.updateCue(at: seconds)
                self.saveProgressIfNeeded(seconds)
            }
            self.updateVLCDuration()
        }
    }

    private func updateVLCDuration() {
        guard let media = vlcPlayer.media else { return }
        let ms = media.length.intValue
        if ms > 0 {
            duration = Double(ms) / 1000.0
        }
    }

    /// 我们用自己的字幕层，关掉 VLC 内置字幕避免重叠
    private func disableVLCSubtitleIfNeeded() {
        guard !vlcSubtitleDisabled else { return }
        vlcSubtitleDisabled = true
        let generation = loadGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self, self.engine == .vlc, self.loadGeneration == generation else { return }
            self.vlcPlayer.currentVideoSubTitleIndex = -1
        }
    }

    // MARK: - 播放控制

    func togglePlay() {
        switch engine {
        case .av:
            if player.timeControlStatus == .playing || player.timeControlStatus == .waitingToPlayAtSpecifiedRate {
                player.pause()
                saveProgressNow()
            } else {
                if duration > 0, currentTime >= duration - 0.5 {
                    player.seek(to: .zero)
                    currentTime = 0
                }
                player.play()
                player.rate = Float(isBoosting ? 2.0 : rate)
            }
        case .vlc:
            if vlcPlayer.isPlaying {
                vlcPlayer.pause()
                saveProgressNow()
            } else {
                if duration > 0, currentTime >= duration - 0.5 {
                    vlcPlayer.position = 0
                    currentTime = 0
                }
                vlcPlayer.play()
                vlcPlayer.rate = Float(isBoosting ? 2.0 : rate)
            }
        }
    }

    func setRate(_ newValue: Double) {
        rate = min(max(newValue, 0.25), 2.0)
        guard !isBoosting else { return }
        switch engine {
        case .av:
            if player.timeControlStatus == .playing || player.timeControlStatus == .waitingToPlayAtSpecifiedRate {
                player.rate = Float(rate)
            }
        case .vlc:
            if vlcPlayer.isPlaying {
                vlcPlayer.rate = Float(rate)
            }
        }
    }

    func setBoost(_ boosting: Bool) {
        guard boosting != isBoosting else { return }
        isBoosting = boosting
        let target = Float(boosting ? 2.0 : rate)
        switch engine {
        case .av:
            if player.timeControlStatus == .playing || player.timeControlStatus == .waitingToPlayAtSpecifiedRate {
                player.rate = target
            }
        case .vlc:
            if vlcPlayer.isPlaying {
                vlcPlayer.rate = target
            }
        }
    }

    func setVolume(_ value: Double) {
        volume = min(max(value, 0), 1)
        player.volume = Float(volume)
        vlcPlayer.audio?.volume = Int32(volume * 100)
    }

    func seek(to seconds: Double) {
        let maxValue = max(duration, 0)
        let clamped = max(0, min(seconds, maxValue > 0 ? maxValue : seconds))
        switch engine {
        case .av:
            player.seek(
                to: CMTime(seconds: clamped, preferredTimescale: 600),
                toleranceBefore: .zero,
                toleranceAfter: .zero
            )
        case .vlc:
            vlcPlayer.time = VLCTime(int: Int32(clamped * 1000))
        }
        currentTime = clamped
        updateCue(at: clamped)
    }

    func skip(_ delta: Double) {
        seek(to: currentTime + delta)
    }

    private func handlePlaybackEnded() {
        if playlist.indices.contains(index) {
            library.saveProgress(path: playlist[index].path, seconds: 0)
        }
        if index + 1 < playlist.count {
            index += 1
            loadCurrent(autoPlay: true)
        }
    }

    // MARK: - 字幕

    func setSubtitle(enabled: Bool) {
        subtitleEnabled = enabled
        if enabled {
            updateCue(at: currentTime)
        } else {
            cue = nil
        }
    }

    func setShowingTranslation(_ showing: Bool) {
        showingTranslation = showing
        updateCue(at: currentTime)
    }

    func loadSubtitle(from url: URL) {
        cues = SubtitleLoader.parseFile(url)
        translatedCues = nil
        showingTranslation = false
        subtitleEnabled = !cues.isEmpty
        isTranslating = false
        translationRequest = nil
        updateCue(at: currentTime)
        requestAutoTranslationIfNeeded()
    }

    func applyRecognizedCues(_ recognized: [SubtitleCue]) {
        cues = recognized.sorted { $0.start < $1.start }
        translatedCues = nil
        showingTranslation = false
        subtitleEnabled = true
        translationRequest = nil
        updateCue(at: currentTime)
        requestAutoTranslationIfNeeded()
    }

    func reportError(_ message: String) {
        errorMessage = message
    }

    private func updateCue(at time: Double) {
        let active = showingTranslation ? (translatedCues ?? cues) : cues
        guard subtitleEnabled, !active.isEmpty else {
            if cue != nil { cue = nil }
            return
        }
        var low = 0
        var high = active.count - 1
        var found: String?
        while low <= high {
            let mid = (low + high) / 2
            let item = active[mid]
            if time < item.start {
                high = mid - 1
            } else if time > item.end {
                low = mid + 1
            } else {
                found = item.text
                break
            }
        }
        if cue != found {
            cue = found
        }
    }

    // MARK: - 翻译

    func requestAutoTranslationIfNeeded() {
        guard autoTranslate, translatedCues == nil, !cues.isEmpty else { return }
        let sample = cues.prefix(80).map { $0.text }.joined(separator: " ")
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(sample)
        let detected = recognizer.dominantLanguage?.rawValue
        let isChinese = (detected ?? "").hasPrefix("zh")
        guard !isChinese else { return }
        requestTranslation(target: "zh-Hans")
    }

    /// target 传 nil 时：非中文自动译成中文
    func requestTranslation(target: String?) {
        guard !cues.isEmpty, !isTranslating else { return }
        let sample = cues.prefix(80).map { $0.text }.joined(separator: " ")
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(sample)
        let detected = recognizer.dominantLanguage?.rawValue
        let isChinese = (detected ?? "").hasPrefix("zh")
        let targetCode = target ?? "zh-Hans"
        if targetCode == "zh-Hans", isChinese { return }
        if let detected, detected.hasPrefix(String(targetCode.prefix(2))) { return }
        isTranslating = true
        translationRequest = TranslationRequest(cues: cues, sourceHint: detected, target: targetCode)
    }

    func applyTranslation(_ translated: [SubtitleCue]) {
        isTranslating = false
        translatedCues = translated
        translationRequest = nil
        showingTranslation = true
        updateCue(at: currentTime)
    }

    func translationFailed(_ message: String) {
        isTranslating = false
        translationRequest = nil
        errorMessage = "翻译失败：\(message)"
    }

    // MARK: - 进度保存

    private func saveProgressIfNeeded(_ seconds: Double) {
        guard Date().timeIntervalSince(savedTick) >= 2 else { return }
        savedTick = Date()
        writeProgress(seconds)
    }

    private func saveProgressNow() {
        writeProgress(currentTime)
    }

    private func writeProgress(_ seconds: Double) {
        guard playlist.indices.contains(index), duration > 0 else { return }
        let path = playlist[index].path
        if seconds >= duration - 3 {
            library.saveProgress(path: path, seconds: 0)
        } else if seconds > 3 {
            library.saveProgress(path: path, seconds: seconds)
        }
    }
}