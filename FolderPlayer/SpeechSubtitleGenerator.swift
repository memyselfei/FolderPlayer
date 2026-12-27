import Foundation
import Speech
import AVFoundation

/// 使用系统语音识别给没有字幕的视频自动生成带时间轴的字幕
struct SubtitleError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

final class SpeechSubtitleGenerator: ObservableObject {
    @Published private(set) var isWorking = false

    private var recognitionTask: SFSpeechRecognitionTask?
    private var exportSession: AVAssetExportSession?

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

    // MARK: - 提取音轨

    private func extractAudio(from mediaURL: URL, completion: @escaping (URL?) -> Void) {
        let asset = AVURLAsset(url: mediaURL)
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
            completion(nil)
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
                if session.status == .completed {
                    completion(outputURL)
                } else {
                    completion(nil)
                }
            }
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
                piece.hasSuffix("。") || piece.hasSuffix("…")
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