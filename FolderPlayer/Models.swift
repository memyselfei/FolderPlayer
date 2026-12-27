import Foundation

enum MediaKind: String, Codable {
    case folder
    case video
    case audio

    init?(fileName: String) {
        let ext = (fileName as NSString).pathExtension.lowercased()
        if MediaKind.videoExtensions.contains(ext) {
            self = .video
        } else if MediaKind.audioExtensions.contains(ext) {
            self = .audio
        } else {
            return nil
        }
    }

    static let videoExtensions: Set<String> = [
        "mp4", "mov", "m4v", "3gp", "avi", "mkv", "flv", "wmv",
        "ts", "m2ts", "webm", "mpg", "mpeg", "rmvb"
    ]

    static let audioExtensions: Set<String> = [
        "mp3", "m4a", "aac", "wav", "flac", "aiff", "aif", "alac", "ogg", "opus", "wma"
    ]

    /// 系统 AVPlayer 原生支持的扩展名（可画中画），其余交给 VLC 内核
    static let avPlayerExtensions: Set<String> = [
        "mp4", "mov", "m4v", "mp3", "m4a", "m4b", "aac", "wav", "aif", "aiff", "flac", "alac"
    ]

    static func usesVLC(fileName: String) -> Bool {
        let ext = (fileName as NSString).pathExtension.lowercased()
        return !avPlayerExtensions.contains(ext)
    }
}

struct MediaItem: Identifiable, Hashable, Codable {
    let path: String
    let name: String
    let isDirectory: Bool
    let kind: MediaKind
    let size: Int64?
    let modified: Date?

    var id: String { path }
}

struct Category: Identifiable, Hashable, Codable {
    var id = UUID()
    var name: String
    var paths: [String] = []
}

struct PlayerRequest: Identifiable {
    let id = UUID()
    let playlist: [MediaItem]
    let startIndex: Int
}

func formatTime(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds >= 0 else { return "00:00" }
    let total = Int(seconds)
    let hours = total / 3600
    let minutes = (total % 3600) / 60
    let secs = total % 60
    if hours > 0 {
        return String(format: "%d:%02d:%02d", hours, minutes, secs)
    }
    return String(format: "%02d:%02d", minutes, secs)
}

func byteText(_ bytes: Int64) -> String {
    let formatter = ByteCountFormatter()
    formatter.countStyle = .file
    return formatter.string(fromByteCount: bytes)
}