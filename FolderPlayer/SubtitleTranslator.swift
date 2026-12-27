import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

enum SubtitleTranslateError: LocalizedError {
    case badResponse(String)
    case mismatch(Int, Int)

    var errorDescription: String? {
        switch self {
        case .badResponse(let message): return message
        case .mismatch(let got, let expected): return "翻译条数不一致（返回 \(got) 条，需要 \(expected) 条）"
        }
    }
}

/// 在线 Qwen（OpenAI 兼容接口）字幕翻译
enum QwenSubtitleTranslator {
    static func translate(
        cues: [SubtitleCue],
        sourceHint: String?,
        target: String,
        apiKey: String,
        endpoint: String,
        model: String
    ) async throws -> [SubtitleCue] {
        let cleanEndpoint = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        let urlString = cleanEndpoint.isEmpty ? "https://dashscope.aliyuncs.com/compatible-mode/v1/chat/completions" : cleanEndpoint
        guard let url = URL(string: urlString) else {
            throw SubtitleTranslateError.badResponse("接口地址格式不对")
        }
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 240
        let session = URLSession(configuration: config)
        let modelName = model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "qwen-plus" : model.trimmingCharacters(in: .whitespacesAndNewlines)
        let sourceName = languageName(sourceHint)
        let targetName = target.lowercased().hasPrefix("zh") ? "简体中文" : target

        var out: [SubtitleCue] = []
        let batchSize = 20
        var cursor = 0
        while cursor < cues.count {
            try Task.checkCancellation()
            let end = min(cursor + batchSize, cues.count)
            let batch = Array(cues[cursor..<end])
            let numbered = batch.enumerated().map { index, cue in
                "\(index + 1). \(cue.text.replacingOccurrences(of: "\n", with: " "))"
            }.joined(separator: "\n")
            let prompt = """
            把下面 \(batch.count) 条\(sourceName)字幕逐条翻译成自然、口语化的\(targetName)，用于影视字幕。
            要求：
            1. 保持条数和顺序不变，每条对应一条翻译，不要合并或拆分；
            2. 结合上下文让语气自然，人名地名保持通顺；
            3. 只输出一个 JSON 字符串数组（长度正好 \(batch.count)），不要输出解释、编号或 Markdown 代码块。

            \(numbered)
            """
            let body: [String: Any] = [
                "model": modelName,
                "messages": [
                    ["role": "system", "content": "你是专业影视字幕翻译。只输出合法 JSON 字符串数组。"],
                    ["role": "user", "content": prompt]
                ],
                "temperature": 0.2
            ]
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)

            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw SubtitleTranslateError.badResponse("没有收到服务器响应")
            }
            guard (200..<300).contains(http.statusCode) else {
                let text = String(data: data, encoding: .utf8) ?? ""
                throw SubtitleTranslateError.badResponse("HTTP \(http.statusCode) \(text.prefix(160))")
            }
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let choices = json["choices"] as? [[String: Any]],
                  let message = choices.first?["message"] as? [String: Any],
                  let content = message["content"] as? String else {
                throw SubtitleTranslateError.badResponse("Qwen 返回格式不对")
            }
            let translated = try parseStringArray(content)
            guard translated.count == batch.count else {
                throw SubtitleTranslateError.mismatch(translated.count, batch.count)
            }
            for (offset, cue) in batch.enumerated() {
                let text = translated[offset].trimmingCharacters(in: .whitespacesAndNewlines)
                out.append(SubtitleCue(start: cue.start, end: cue.end, text: text.isEmpty ? cue.text : text))
            }
            cursor = end
        }
        return out
    }

    static func parseStringArray(_ raw: String) throws -> [String] {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("```") {
            if let newline = text.firstIndex(of: "\n") {
                text = String(text[text.index(after: newline)...])
            }
            if let fence = text.range(of: "```", options: .backwards) {
                text = String(text[..<fence.lowerBound])
            }
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let start = text.firstIndex(of: "["), let end = text.lastIndex(of: "]"), start <= end {
            text = String(text[start...end])
        }
        guard let data = text.data(using: .utf8),
              let array = try? JSONDecoder().decode([String].self, from: data) else {
            throw SubtitleTranslateError.badResponse("无法解析模型返回的字幕数组")
        }
        return array
    }

    private static func languageName(_ hint: String?) -> String {
        guard let lower = hint?.lowercased() else { return "原文" }
        if lower.hasPrefix("ja") { return "日语" }
        if lower.hasPrefix("en") { return "英语" }
        if lower.hasPrefix("ko") { return "韩语" }
        if lower.hasPrefix("zh") { return "中文" }
        return lower
    }
}

/// 设备端大模型翻译（iPadOS 26+ 且开启 Apple Intelligence 时可用，离线、零额外包体）
enum LocalLLMSubtitleTranslator {
    static var isAvailable: Bool {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *) {
            if case .available = SystemLanguageModel.default.availability {
                return true
            }
        }
        #endif
        return false
    }

    static func translate(cues: [SubtitleCue], target: String) async throws -> [SubtitleCue] {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *) {
            var out: [SubtitleCue] = []
            let batchSize = 12
            var cursor = 0
            while cursor < cues.count {
                try Task.checkCancellation()
                let end = min(cursor + batchSize, cues.count)
                let batch = Array(cues[cursor..<end])
                let numbered = batch.enumerated().map { index, cue in
                    "\(index + 1). \(cue.text.replacingOccurrences(of: "\n", with: " "))"
                }.joined(separator: "\n")
                let prompt = """
                把下面 \(batch.count) 条字幕逐条翻译成自然、口语化的简体中文，用于影视字幕。
                保持条数和顺序不变，每条对应一条翻译，不合并不拆分。
                只输出一个 JSON 字符串数组（长度正好 \(batch.count)），不要解释或 Markdown 代码块。

                \(numbered)
                """
                let session = LanguageModelSession(
                    instructions: "你是专业影视字幕翻译，只输出合法 JSON 字符串数组。"
                )
                let response = try await session.respond(to: prompt)
                let translated = try QwenSubtitleTranslator.parseStringArray(response.content)
                guard translated.count == batch.count else {
                    throw SubtitleTranslateError.mismatch(translated.count, batch.count)
                }
                for (offset, cue) in batch.enumerated() {
                    let text = translated[offset].trimmingCharacters(in: .whitespacesAndNewlines)
                    out.append(SubtitleCue(start: cue.start, end: cue.end, text: text.isEmpty ? cue.text : text))
                }
                cursor = end
            }
            return out
        }
        #endif
        throw SubtitleTranslateError.badResponse("设备端大模型不可用")
    }
}