import Foundation
import Speech
import AVFoundation
import MobileVLCKit

/// 使用系统语音识别给没有字幕的视频自动生成带时间轴的字幕
struct SubtitleError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

final class SpeechSubtitleGenerator: NSObject, ObservableObject, VLCMediaPlayerDelegate {
    @Published private(set) var isWorking = false
    @Published private(set) var statusText = "正在识别字幕…"

    private var exportSession: AVAssetExportSession?
    private var activeChunkTask: SFSpeechRecognitionTask?
    private var useOnDevice = true

    // VLC 音轨提取（给 mkv / avi / ts 等系统不支持的格式做兜底）
    private var transcodePlayer: VLCMediaPlayer?
    private var transcodeCompletion: ((URL?) -> Void)?
    private var transcodeOutput: URL?
    private var transcodeTimeout: DispatchWorkItem?

    private struct Chunk {
        let start: Double
        let length: Double
    }

    private final class ChunkState {
        var finished = false
        var lastResult: SFSpeechRecognitionResult?
        var task: SFSpeechRecognitionTask?
    }

    private final class ProbeBox {
        var finished = false
        var task: SFSpeechRecognitionTask?
    }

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
        start(mediaURL: mediaURL, forcedLanguage: language, completion: completion)
    }

    /// 傻瓜式：自动判断语言（日/英/中）→ 分段识别 → 返回字幕
    func generateAuto(mediaURL: URL, completion: @escaping (Result<[SubtitleCue], SubtitleError>) -> Void) {
        start(mediaURL: mediaURL, forcedLanguage: nil, completion: completion)
    }

    private func start(mediaURL: URL, forcedLanguage: String?, completion: @escaping (Result<[SubtitleCue], SubtitleError>) -> Void) {
        DispatchQueue.main.async {
            guard !self.isWorking else { return }
            self.isWorking = true
            self.statusText = "正在准备识别…"
            self.useOnDevice = true
        }
        SFSpeechRecognizer.requestAuthorization { [weak self] status in
            DispatchQueue.main.async {
                guard let self else { return }
                guard status == .authorized else {
                    self.isWorking = false
                    completion(.failure(SubtitleError(message: "未获得语音识别权限，请到 设置 > 隐私与安全性 > 语音识别 里允许")))
                    return
                }
                self.setStatus("正在提取音轨…")
                self.extractAudio(from: mediaURL) { audioURL in
                    guard let audioURL else {
                        self.isWorking = false
                        completion(.failure(SubtitleError(message: "提取音轨失败，无法识别这个文件")))
                        return
                    }
                    self.prepare(audioURL: audioURL, forcedLanguage: forcedLanguage, completion: completion)
                }
            }
        }
    }

    // MARK: - 拆分音轨 + 识别整段视频

    private func prepare(audioURL: URL, forcedLanguage: String?, completion: @escaping (Result<[SubtitleCue], SubtitleError>) -> Void) {
        setStatus("正在分析视频时长…")
        let asset = AVURLAsset(url: audioURL)
        Task { [weak self] in
            let seconds = (try? await asset.load(.duration))?.seconds ?? 0
            let duration = (seconds.isFinite && seconds > 0) ? seconds : 0
            DispatchQueue.main.async {
                guard let self else { return }
                self.runPipeline(
                    audioURL: audioURL,
                    asset: asset,
                    duration: duration,
                    forcedLanguage: forcedLanguage,
                    completion: completion
                )
            }
        }
    }

    private func runPipeline(
        audioURL: URL,
        asset: AVURLAsset,
        duration: Double,
        forcedLanguage: String?,
        completion: @escaping (Result<[SubtitleCue], SubtitleError>) -> Void
    ) {
        let finish: (Result<[SubtitleCue], SubtitleError>) -> Void = { [weak self] result in
            DispatchQueue.main.async {
                self?.isWorking = false
                self?.statusText = "正在识别字幕…"
            }
            try? FileManager.default.removeItem(at: audioURL)
            completion(result)
        }

        let chunkLength = 50.0
        var chunks: [Chunk] = []
        if duration <= chunkLength + 6 {
            chunks = [Chunk(start: 0, length: duration > 0 ? duration : chunkLength)]
        } else {
            var cursor = 0.0
            while cursor < duration - 0.5 {
                chunks.append(Chunk(start: cursor, length: min(chunkLength, duration - cursor)))
                cursor += chunkLength
            }
        }

        let beginTranscription: (String) -> Void = { [weak self] language in
            guard let self else { return }
            self.setStatus("正在识别字幕 0/\(chunks.count)…")
            self.transcribe(
                chunks: chunks,
                index: 0,
                asset: asset,
                singleFile: chunks.count == 1,
                originalAudioURL: audioURL,
                language: language,
                collected: [],
                lastError: nil,
                finish: finish
            )
        }

        if let forcedLanguage {
            beginTranscription(forcedLanguage)
        } else {
            setStatus("正在判断语音语言…")
            detectLanguage(audioURL: audioURL) { [weak self] language in
                guard self != nil else { return }
                beginTranscription(language)
            }
        }
    }

    private func transcribe(
        chunks: [Chunk],
        index: Int,
        asset: AVURLAsset,
        singleFile: Bool,
        originalAudioURL: URL,
        language: String,
        collected: [SubtitleCue],
        lastError: String?,
        finish: @escaping (Result<[SubtitleCue], SubtitleError>) -> Void
    ) {
        guard index < chunks.count else {
            if collected.isEmpty {
                finish(.failure(SubtitleError(message: lastError ?? "没有识别到语音内容")))
            } else {
                finish(.success(collected.sorted { $0.start < $1.start }))
            }
            return
        }
        let chunk = chunks[index]
        setStatus("正在识别字幕 \(index + 1)/\(chunks.count)…")

        let handle: (URL, Bool) -> Void = { [weak self] chunkURL, temporary in
            guard let self else { return }
            self.recognizeChunkWithFallback(audioURL: chunkURL, language: language, length: chunk.length) { result in
                if temporary {
                    try? FileManager.default.removeItem(at: chunkURL)
                }
                var nextCollected = collected
                var nextError = lastError
                switch result {
                case .success(let cues):
                    let shifted = cues.map { cue in
                        SubtitleCue(start: cue.start + chunk.start, end: cue.end + chunk.start, text: cue.text)
                    }
                    nextCollected.append(contentsOf: shifted)
                case .failure(let error):
                    nextError = error.message
                }
                self.transcribe(
                    chunks: chunks,
                    index: index + 1,
                    asset: asset,
                    singleFile: singleFile,
                    originalAudioURL: originalAudioURL,
                    language: language,
                    collected: nextCollected,
                    lastError: nextError,
                    finish: finish
                )
            }
        }

        if singleFile {
            handle(originalAudioURL, false)
        } else {
            exportChunk(asset: asset, start: chunk.start, duration: chunk.length) { chunkURL in
                guard let chunkURL else {
                    self.transcribe(
                        chunks: chunks,
                        index: index + 1,
                        asset: asset,
                        singleFile: singleFile,
                        originalAudioURL: originalAudioURL,
                        language: language,
                        collected: collected,
                        lastError: "音轨分段失败",
                        finish: finish
                    )
                    return
                }
                handle(chunkURL, true)
            }
        }
    }

    private func exportChunk(asset: AVURLAsset, start: Double, duration: Double, completion: @escaping (URL?) -> Void) {
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
            completion(nil)
            return
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("speech-chunk-\(UUID().uuidString).m4a")
        try? FileManager.default.removeItem(at: url)
        session.outputURL = url
        session.outputFileType = .m4a
        session.timeRange = CMTimeRange(
            start: CMTime(seconds: start, preferredTimescale: 600),
            duration: CMTime(seconds: duration, preferredTimescale: 600)
        )
        exportSession = session
        session.exportAsynchronously { [weak self] in
            DispatchQueue.main.async {
                self?.exportSession = nil
                if session.status == .completed, FileManager.default.fileExists(atPath: url.path) {
                    completion(url)
                } else {
                    try? FileManager.default.removeItem(at: url)
                    completion(nil)
                }
            }
        }
    }

    // MARK: - 自动判断语音语言（用短时间试听打分）

    private func detectLanguage(audioURL: URL, completion: @escaping (String) -> Void) {
        let locales = ["ja-JP", "en-US", "zh-CN"]
        var bestLocale = "ja-JP"
        var bestScore = 0.0

        func step(_ index: Int) {
            guard index < locales.count else {
                completion(bestScore > 0.02 ? bestLocale : "ja-JP")
                return
            }
            let locale = locales[index]
            probe(locale: locale, audioURL: audioURL, onDevice: useOnDevice) { score in
                if score > bestScore {
                    bestScore = score
                    bestLocale = locale
                }
                step(index + 1)
            }
        }
        step(0)
    }

    private func probe(locale: String, audioURL: URL, onDevice: Bool, completion: @escaping (Double) -> Void) {
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: locale)), recognizer.isAvailable else {
            DispatchQueue.main.async { completion(0) }
            return
        }
        if onDevice && !recognizer.supportsOnDeviceRecognition {
            probe(locale: locale, audioURL: audioURL, onDevice: false, completion: completion)
            return
        }
        let request = SFSpeechURLRecognitionRequest(url: audioURL)
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        if onDevice {
            request.requiresOnDeviceRecognition = true
        }
        let box = ProbeBox()
        let finish: (Double, Bool) -> Void = { [weak self] score, retryServer in
            DispatchQueue.main.async {
                guard let self, !box.finished else { return }
                box.finished = true
                box.task?.cancel()
                if retryServer {
                    self.probe(locale: locale, audioURL: audioURL, onDevice: false, completion: completion)
                } else {
                    completion(score)
                }
            }
        }
        let task = recognizer.recognitionTask(with: request) { result, error in
            if error != nil {
                // 设备端资源不全/被关闭时，自动改走苹果在线识别再试一次
                finish(0, onDevice)
                return
            }
            guard let result else { return }
            let segments = result.bestTranscription.segments
            if result.isFinal || segments.count >= 6 {
                let avg = segments.isEmpty ? 0 : segments.reduce(0.0) { $0 + Double($1.confidence) } / Double(segments.count)
                let text = result.bestTranscription.formattedString
                let lengthBonus = min(Double(text.count), 30.0) / 30.0
                finish(avg * (0.5 + 0.5 * lengthBonus) + (result.isFinal ? 0.02 : 0), false)
            }
        }
        DispatchQueue.main.async {
            box.task = task
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 7.0) {
            finish(0, false)
        }
    }

    // MARK: - 单段识别（设备端失败自动切在线）

    private func recognizeChunkWithFallback(audioURL: URL, language: String, length: Double, completion: @escaping (Result<[SubtitleCue], SubtitleError>) -> Void) {
        recognizeChunk(audioURL: audioURL, language: language, length: length) { [weak self] result in
            guard let self else { return }
            if case .failure = result, self.useOnDevice {
                self.useOnDevice = false
                self.recognizeChunk(audioURL: audioURL, language: language, length: length, completion: completion)
            } else {
                completion(result)
            }
        }
    }

    private func recognizeChunk(audioURL: URL, language: String, length: Double, completion: @escaping (Result<[SubtitleCue], SubtitleError>) -> Void) {
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: language)) else {
            completion(.failure(SubtitleError(message: "系统不支持该语言的语音识别")))
            return
        }
        guard recognizer.isAvailable else {
            completion(.failure(SubtitleError(message: "语音识别服务当前不可用，请检查 Siri 与听写设置")))
            return
        }
        let request = SFSpeechURLRecognitionRequest(url: audioURL)
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        if useOnDevice && recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }
        let state = ChunkState()
        let finish: (Result<[SubtitleCue], SubtitleError>) -> Void = { [weak self] result in
            DispatchQueue.main.async {
                guard !state.finished else { return }
                state.finished = true
                state.task?.cancel()
                self?.activeChunkTask = nil
                completion(result)
            }
        }
        let task = recognizer.recognitionTask(with: request) { result, error in
            if let result {
                state.lastResult = result
                if result.isFinal {
                    let cues = SpeechSubtitleGenerator.buildCues(from: result.bestTranscription.segments)
                    finish(.success(cues))
                    return
                }
            }
            if error != nil {
                if let partial = state.lastResult, !partial.bestTranscription.segments.isEmpty {
                    let cues = SpeechSubtitleGenerator.buildCues(from: partial.bestTranscription.segments)
                    finish(.success(cues))
                } else {
                    finish(.failure(SubtitleError(message: "识别失败：\(error?.localizedDescription ?? "未知错误")")))
                }
            }
        }
        state.task = task
        activeChunkTask = task
        let timeout = max(50.0, length * 6.0)
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) {
            if state.finished { return }
            if let partial = state.lastResult, !partial.bestTranscription.segments.isEmpty {
                let cues = SpeechSubtitleGenerator.buildCues(from: partial.bestTranscription.segments)
                finish(.success(cues))
            } else {
                finish(.failure(SubtitleError(message: "识别超时，请检查网络或稍后再试")))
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

    /// 用 VLC 引擎把任意可播格式的音轨转成 16kHz 单声道 m4a，供语音识别使用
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

    // MARK: - 把识别片段拼成字幕行

    private static func buildCues(from segments: [SFTranscriptionSegment]) -> [SubtitleCue] {
        var cues: [SubtitleCue] = []
        var currentText = ""
        var currentStart: Double?
        var currentEnd: Double = 0

        func flush() {
            let text = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
            if let start = currentStart, !text.isEmpty, currentEnd > start {
                cues.append(SubtitleCue(start: start, end: currentEnd, text: text))
            }
            currentText = ""
            currentStart = nil
            currentEnd = 0
        }

        for segment in segments {
            if currentStart == nil { currentStart = segment.timestamp }
            currentText = join(currentText, segment.substring)
            currentEnd = segment.timestamp + segment.duration
            let piece = segment.substring
            let endsSentence = piece.hasSuffix("。") || piece.hasSuffix(".") ||
                piece.hasSuffix("？") || piece.hasSuffix("?") ||
                piece.hasSuffix("！") || piece.hasSuffix("!") ||
                piece.hasSuffix("…")
            let start = currentStart ?? currentEnd
            let tooLong = currentText.count >= 24 || (currentEnd - start) >= 5.0
            if endsSentence || tooLong {
                flush()
            }
        }
        flush()
        return cues
    }

    private static func join(_ lhs: String, _ rhs: String) -> String {
        guard !lhs.isEmpty else { return rhs }
        guard let last = lhs.unicodeScalars.last, let first = rhs.unicodeScalars.first else {
            return lhs + rhs
        }
        let needsSpace = isLatin(last) && isLatin(first)
        return lhs + (needsSpace ? " " : "") + rhs
    }

    private static func isLatin(_ scalar: Unicode.Scalar) -> Bool {
        (scalar.value >= 0x30 && scalar.value <= 0x39) ||
            (scalar.value >= 0x41 && scalar.value <= 0x5A) ||
            (scalar.value >= 0x61 && scalar.value <= 0x7A)
    }
}