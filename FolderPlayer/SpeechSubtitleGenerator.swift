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

    private var recognitionTask: SFSpeechRecognitionTask?
    private var exportSession: AVAssetExportSession?

    // VLC 音轨提取（给 mkv / avi / ts 等系统不支持的格式做兜底）
    private var transcodePlayer: VLCMediaPlayer?
    private var transcodeCompletion: ((URL?) -> Void)?
    private var transcodeOutput: URL?
    private var transcodeTimeout: DispatchWorkItem?

    override init() {
        super.init()
    }

    /// language: "zh-CN" / "en-US" / "ja-JP"
    func generate(mediaURL: URL, language: String, completion: @escaping (Result<[SubtitleCue], SubtitleError>) -> Void) {
        DispatchQueue.main.async {
            guard !self.isWorking else { return }
            self.isWorking = true
        }
        SFSpeechRecognizer.requestAuthorization { [weak self] status in
            DispatchQueue.main.async {
                guard let self else { return }
                guard status == .authorized else {
                    self.isWorking = false
                    completion(.failure(SubtitleError(message: "未获得语音识别权限，请到 设置 > 隐私与安全性 > 语音识别 里允许")))
                    return
                }
                self.extractAudio(from: mediaURL) { audioURL in
                    guard let audioURL else {
                        self.isWorking = false
                        completion(.failure(SubtitleError(message: "提取音轨失败，无法识别这个文件")))
                        return
                    }
                    self.recognize(audioURL: audioURL, language: language) { result in
                        self.isWorking = false
                        try? FileManager.default.removeItem(at: audioURL)
                        completion(result)
                    }
                }
            }
        }
    }

    /// 傻瓜式：自动判断语言（日/英/中）→ 识别 → 返回字幕
    func generateAuto(mediaURL: URL, completion: @escaping (Result<[SubtitleCue], SubtitleError>) -> Void) {
        DispatchQueue.main.async {
            guard !self.isWorking else { return }
            self.isWorking = true
        }
        SFSpeechRecognizer.requestAuthorization { [weak self] status in
            DispatchQueue.main.async {
                guard let self else { return }
                guard status == .authorized else {
                    self.isWorking = false
                    completion(.failure(SubtitleError(message: "未获得语音识别权限，请到 设置 > 隐私与安全性 > 语音识别 里允许")))
                    return
                }
                self.extractAudio(from: mediaURL) { audioURL in
                    guard let audioURL else {
                        self.isWorking = false
                        completion(.failure(SubtitleError(message: "提取音轨失败，无法识别这个文件")))
                        return
                    }
                    self.detectLanguage(audioURL: audioURL) { language in
                        self.recognize(audioURL: audioURL, language: language) { result in
                            self.isWorking = false
                            try? FileManager.default.removeItem(at: audioURL)
                            completion(result)
                        }
                    }
                }
            }
        }
    }

    // MARK: - 自动判断语音语言（用短时间试听打分）

    private final class ProbeBox {
        var task: SFSpeechRecognitionTask?
    }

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
            probe(locale: locale, audioURL: audioURL) { score in
                if score > bestScore {
                    bestScore = score
                    bestLocale = locale
                }
                step(index + 1)
            }
        }
        step(0)
    }

    private func probe(locale: String, audioURL: URL, completion: @escaping (Double) -> Void) {
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: locale)), recognizer.isAvailable else {
            DispatchQueue.main.async { completion(0) }
            return
        }
        let request = SFSpeechURLRecognitionRequest(url: audioURL)
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }
        let box = ProbeBox()
        var finished = false
        let finish: (Double) -> Void = { score in
            DispatchQueue.main.async {
                guard !finished else { return }
                finished = true
                box.task?.cancel()
                completion(score)
            }
        }
        let task = recognizer.recognitionTask(with: request) { result, error in
            if error != nil {
                finish(0)
                return
            }
            guard let result else { return }
            let segments = result.bestTranscription.segments
            if result.isFinal || segments.count >= 6 {
                let avg = segments.isEmpty ? 0 : segments.reduce(0.0) { $0 + Double($1.confidence) } / Double(segments.count)
                let text = result.bestTranscription.formattedString
                let lengthBonus = min(Double(text.count), 30.0) / 30.0
                finish(avg * (0.5 + 0.5 * lengthBonus) + (result.isFinal ? 0.02 : 0))
            }
        }
        DispatchQueue.main.async {
            box.task = task
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 6.5) {
            finish(0)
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

    // MARK: - 识别

    private func recognize(audioURL: URL, language: String, completion: @escaping (Result<[SubtitleCue], SubtitleError>) -> Void) {
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: language)) else {
            completion(.failure(SubtitleError(message: "系统不支持该语言的语音识别")))
            return
        }
        guard recognizer.isAvailable else {
            completion(.failure(SubtitleError(message: "语音识别服务当前不可用，请检查 Siri 与听写设置")))
            return
        }
        let request = SFSpeechURLRecognitionRequest(url: audioURL)
        request.shouldReportPartialResults = false
        request.addsPunctuation = true
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }

        var finished = false
        recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            guard !finished else { return }
            if let error {
                finished = true
                DispatchQueue.main.async {
                    self?.recognitionTask = nil
                    completion(.failure(SubtitleError(message: "识别失败：\(error.localizedDescription)")))
                }
                return
            }
            guard let result else { return }
            if result.isFinal {
                finished = true
                let cues = SpeechSubtitleGenerator.buildCues(from: result.bestTranscription.segments)
                DispatchQueue.main.async {
                    self?.recognitionTask = nil
                    if cues.isEmpty {
                        completion(.failure(SubtitleError(message: "没有识别到语音内容")))
                    } else {
                        completion(.success(cues))
                    }
                }
            }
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