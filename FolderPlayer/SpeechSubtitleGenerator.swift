import Foundation
import AVFoundation
import MobileVLCKit
import WhisperKit

/// 使用内置本地 Whisper 模型给没有字幕的视频自动生成带时间轴的字幕
struct SubtitleError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

final class SpeechSubtitleGenerator: NSObject, ObservableObject, VLCMediaPlayerDelegate {
    @Published private(set) var isWorking = false
    @Published private(set) var statusText = "正在识别字幕…"

    private var exportSession: AVAssetExportSession?

    // VLC 音轨提取（给 mkv / avi / ts 等系统不支持的格式做兜底）
    private var transcodePlayer: VLCMediaPlayer?
    private var transcodeCompletion: ((URL?) -> Void)?
    private var transcodeOutput: URL?
    private var transcodeTimeout: DispatchWorkItem?

    override init() {
        super.init()
    }

    private func setStatus(_ text: String) {
        DispatchQueue.main.async { [weak self] in
            self?.statusText = text
        }
    }

    /// 手动指定语言："zh-CN" / "en-US" / "ja-JP"
    func generate(mediaURL: URL, language: String, completion: @escaping (Result<[SubtitleCue], SubtitleError>) -> Void) {
        start(mediaURL: mediaURL, forcedLanguage: Self.whisperLanguageCode(language), completion: completion)
    }

    /// 傻瓜式：自动判断语言（日/英/中）→ 本地 Whisper 识别 → 返回带时间轴字幕
    func generateAuto(mediaURL: URL, completion: @escaping (Result<[SubtitleCue], SubtitleError>) -> Void) {
        start(mediaURL: mediaURL, forcedLanguage: nil, completion: completion)
    }

    private static func whisperLanguageCode(_ systemCode: String) -> String {
        let lower = systemCode.lowercased()
        if lower.hasPrefix("ja") { return "ja" }
        if lower.hasPrefix("en") { return "en" }
        if lower.hasPrefix("zh") { return "zh" }
        return systemCode
    }

    private func start(mediaURL: URL, forcedLanguage: String?, completion: @escaping (Result<[SubtitleCue], SubtitleError>) -> Void) {
        DispatchQueue.main.async {
            guard !self.isWorking else { return }
            self.isWorking = true
            self.statusText = "正在准备本地识别…"
        }
        guard let modelFolder = Bundle.main.url(forResource: "WhisperModel", withExtension: nil)?.path,
              FileManager.default.fileExists(atPath: modelFolder) else {
            fail("没有找到内置的本地语音模型", completion: completion)
            return
        }
        setStatus("正在提取音轨…")
        extractAudio(from: mediaURL) { [weak self] audioURL in
            guard let self else { return }
            guard let audioURL else {
                self.fail("提取音轨失败，无法识别这个文件", completion: completion)
                return
            }
            self.runWhisper(audioURL: audioURL, modelFolder: modelFolder, forcedLanguage: forcedLanguage) { result in
                try? FileManager.default.removeItem(at: audioURL)
                DispatchQueue.main.async {
                    self.isWorking = false
                    self.statusText = "正在识别字幕…"
                    completion(result)
                }
            }
        }
    }

    private func fail(_ message: String, completion: @escaping (Result<[SubtitleCue], SubtitleError>) -> Void) {
        DispatchQueue.main.async {
            self.isWorking = false
            self.statusText = "正在识别字幕…"
            completion(.failure(SubtitleError(message: message)))
        }
    }

    // MARK: - 本地 Whisper 识别

    private func runWhisper(
        audioURL: URL,
        modelFolder: String,
        forcedLanguage: String?,
        completion: @escaping (Result<[SubtitleCue], SubtitleError>) -> Void
    ) {
        setStatus("正在加载本地 Whisper 模型（首次稍慢）…")
        let duration: Double = {
            if let file = try? AVAudioFile(forReading: audioURL) {
                let rate = file.processingFormat.sampleRate
                if rate > 0 { return Double(file.length) / rate }
            }
            return 0
        }()
        let audioPath = audioURL.path

        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            do {
                let config = WhisperKitConfig(
                    modelFolder: modelFolder,
                    verbose: false,
                    prewarm: false,
                    load: true,
                    download: false
                )
                let kit = try await WhisperKit(config)
                var options = DecodingOptions()
                options.task = .transcribe
                options.language = forcedLanguage
                options.detectLanguage = forcedLanguage == nil
                options.usePrefillPrompt = true
                options.skipSpecialTokens = true
                options.withoutTimestamps = false
                options.wordTimestamps = false
                options.verbose = false

                let results = try await kit.transcribe(audioPath: audioPath, decodeOptions: options) { progress in
                    if duration > 0 {
                        let processed = Double(progress.windowId + 1) * 30.0
                        let pct = min(99, max(1, Int(processed / duration * 100)))
                        self.setStatus("本地 Whisper 识别中 \(pct)%…")
                    } else {
                        self.setStatus("本地 Whisper 识别中…")
                    }
                    return true
                }

                var cues: [SubtitleCue] = []
                for result in results {
                    for seg in result.segments {
                        let text = seg.text.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !text.isEmpty, seg.end > seg.start else { continue }
                        cues.append(SubtitleCue(start: Double(seg.start), end: Double(seg.end), text: text))
                    }
                }
                let sorted = cues.sorted { $0.start < $1.start }
                DispatchQueue.main.async {
                    self.isWorking = false
                    self.statusText = "正在识别字幕…"
                    if sorted.isEmpty {
                        completion(.failure(SubtitleError(message: "本地 Whisper 没有识别到语音内容")))
                    } else {
                        completion(.success(sorted))
                    }
                }
            } catch {
                self.fail("本地 Whisper 识别失败：\(error.localizedDescription)", completion: completion)
            }
        }
    }

    // MARK: - 提取音轨（AVFoundation 优先，失败回退 VLC 转码）

    private func extractAudio(from mediaURL: URL, completion: @escaping (URL?) -> Void) {
        let asset = AVURLAsset(url: mediaURL)
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
            // AVFoundation 读不了（mkv/avi/ts 等）→ 走 VLC 转码
            extractAudioViaVLC(from: mediaURL, completion: completion)
            return
        }
        let outputURL = FileManager.default.temporaryDirectory.appendingPathComponent("speech-\(UUID().uuidString).m4a")
        try? FileManager.default.removeItem(at: outputURL)
        session.outputURL = outputURL
        session.outputFileType = .m4a
        exportSession = session
        session.exportAsynchronously { [weak self] in
            DispatchQueue.main.async {
                self?.exportSession = nil
                if session.status == .completed, FileManager.default.fileExists(atPath: outputURL.path) {
                    completion(outputURL)
                } else {
                    try? FileManager.default.removeItem(at: outputURL)
                    self?.extractAudioViaVLC(from: mediaURL, completion: completion)
                }
            }
        }
    }

    /// 用 VLC 引擎把任意可播格式的音轨转成 16kHz 单声道 m4a，供 Whisper 识别使用
    private func extractAudioViaVLC(from mediaURL: URL, completion: @escaping (URL?) -> Void) {
        setStatus("正在转换音轨（MKV 等格式会慢一点）…")
        let outputURL = FileManager.default.temporaryDirectory.appendingPathComponent("speech-\(UUID().uuidString).m4a")
        try? FileManager.default.removeItem(at: outputURL)

        let player = VLCMediaPlayer()
        player.delegate = self
        let media = VLCMedia(url: mediaURL)
        media.addOption(":sout=#transcode{acodec=mp4a,ab=96,channels=1,samplerate=16000}:standard{access=file,mux=ipod,dst=\(outputURL.path)}")
        media.addOption(":sout-keep")
        media.addOption(":no-video")
        media.addOption(":no-sout-video")
        player.media = media

        transcodePlayer = player
        transcodeOutput = outputURL
        transcodeCompletion = completion

        let timeout = DispatchWorkItem { [weak self] in
            self?.finishTranscode(success: false)
        }
        transcodeTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 1200, execute: timeout)

        player.play()
    }

    private func finishTranscode(success: Bool) {
        transcodeTimeout?.cancel()
        transcodeTimeout = nil
        guard let player = transcodePlayer else { return }
        let output = transcodeOutput
        let completion = transcodeCompletion
        player.delegate = nil
        player.stop()
        transcodePlayer = nil
        transcodeOutput = nil
        transcodeCompletion = nil

        var url: URL?
        if success, let output {
            let size = (try? FileManager.default.attributesOfItem(atPath: output.path)[.size] as? NSNumber)?.intValue ?? 0
            if size > 1024 {
                url = output
            } else {
                try? FileManager.default.removeItem(at: output)
            }
        } else if let output {
            try? FileManager.default.removeItem(at: output)
        }
        completion?(url)
    }

    @objc func mediaPlayerStateChanged(_ aNotification: Notification) {
        guard let player = transcodePlayer,
              (aNotification.object as? VLCMediaPlayer) === player else { return }
        switch player.state {
        case .ended:
            DispatchQueue.main.async { [weak self] in
                self?.finishTranscode(success: true)
            }
        case .error:
            DispatchQueue.main.async { [weak self] in
                self?.finishTranscode(success: false)
            }
        default:
            break
        }
    }
}