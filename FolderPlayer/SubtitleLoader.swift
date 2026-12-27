import Foundation

struct SubtitleCue: Identifiable, Equatable {
    let id = UUID()
    let start: Double
    let end: Double
    let text: String
}

enum SubtitleLoader {
    /// 同目录下所有 .srt / .vtt，同名的排前面
    static func subtitleFiles(for mediaURL: URL) -> [URL] {
        let dir = mediaURL.deletingLastPathComponent()
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        let base = mediaURL.deletingPathExtension().lastPathComponent
        return files
            .filter { ["srt", "vtt"].contains($0.pathExtension.lowercased()) }
            .sorted { lhs, rhs in
                let lMatch = lhs.deletingPathExtension().lastPathComponent.hasPrefix(base)
                let rMatch = rhs.deletingPathExtension().lastPathComponent.hasPrefix(base)
                if lMatch != rMatch { return lMatch }
                return lhs.lastPathComponent.localizedStandardCompare(rhs.lastPathComponent) == .orderedAscending
            }
    }

    /// 自动匹配同名字幕：优先完全同名，其次 base.xxx.srt
    static func findSubtitle(for mediaURL: URL) -> URL? {
        let base = mediaURL.deletingPathExtension().lastPathComponent
        let candidates = subtitleFiles(for: mediaURL)
        if let exact = candidates.first(where: { $0.deletingPathExtension().lastPathComponent == base }) {
            return exact
        }
        if let prefixed = candidates.first(where: {
            let name = $0.deletingPathExtension().lastPathComponent
            return name.hasPrefix(base + ".") || name.hasPrefix(base + "_")
        }) {
            return prefixed
        }
        return nil
    }

    static func loadCues(for mediaURL: URL) -> [SubtitleCue] {
        guard let subtitleURL = findSubtitle(for: mediaURL) else { return [] }
        return parseFile(subtitleURL)
    }

    static func parseFile(_ url: URL) -> [SubtitleCue] {
        guard let data = try? Data(contentsOf: url), let text = decode(data) else { return [] }
        return parse(text)
    }

    private static var gb18030: String.Encoding {
        let cfEnc = CFStringEncodings.GB_18030_2000
        return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(cfEnc.rawValue)))
    }

    private static func decode(_ data: Data) -> String? {
        let encodings: [String.Encoding] = [.utf8, .utf16, .utf16LittleEndian, .utf16BigEndian, gb18030]
        for encoding in encodings {
            if let text = String(data: data, encoding: encoding) {
                if text.hasPrefix("\u{FEFF}") {
                    return String(text.dropFirst())
                }
                return text
            }
        }
        return nil
    }

    static func parse(_ text: String) -> [SubtitleCue] {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let blocks = normalized.components(separatedBy: "\n\n")
        var cues: [SubtitleCue] = []
        for block in blocks {
            let lines = block
                .split(separator: "\n", omittingEmptySubsequences: false)
                .map { String($0) }
            guard let timeLineIndex = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
            let timeParts = lines[timeLineIndex].components(separatedBy: "-->")
            guard timeParts.count == 2,
                  let start = parseTime(timeParts[0]),
                  let end = parseTime(timeParts[1]) else { continue }
            let contentLines = lines[(timeLineIndex + 1)...]
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty && !$0.hasPrefix("NOTE") }
            let text = cleanText(contentLines.joined(separator: "\n"))
            if !text.isEmpty {
                cues.append(SubtitleCue(start: start, end: end, text: text))
            }
        }
        return cues.sorted { $0.start < $1.start }
    }

    private static func parseTime(_ raw: String) -> Double? {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        let token = trimmed.components(separatedBy: .whitespaces).first ?? trimmed
        let parts = token.replacingOccurrences(of: ",", with: ".").split(separator: ":")
        guard parts.count >= 2 else { return nil }
        var seconds = 0.0
        for part in parts {
            guard let value = Double(part) else { return nil }
            seconds = seconds * 60 + value
        }
        return seconds
    }

    private static func cleanText(_ raw: String) -> String {
        var text = raw
        text = text.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: "\\{[^}]*\\}", with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: "\\N", with: "\n")
        text = text.replacingOccurrences(of: "\\n", with: "\n")
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}