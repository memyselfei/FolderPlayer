import Foundation
import SwiftUI

struct LibraryRoot: Identifiable, Codable, Hashable {
    var id: UUID
    var name: String
    var bookmark: Data
}

final class LibraryStore: ObservableObject {
    /// 用户添加的所有媒体文件夹（可多选多个）
    @Published private(set) var roots: [LibraryRoot] = []
    @Published var categories: [Category] = []
    @Published private(set) var progress: [String: Double] = [:]
    @Published private(set) var recentPaths: [String] = []

    private var rootURLs: [UUID: URL] = [:]

    private let defaults = UserDefaults.standard
    private let rootsKey = "libraryRoots"
    private let legacyBookmarkKey = "rootFolderBookmark"
    private let categoriesKey = "categories"
    private let progressKey = "playbackProgress"
    private let recentKey = "recentPaths"

    init() {
        loadCategories()
        loadProgress()
        recentPaths = defaults.stringArray(forKey: recentKey) ?? []
        restoreRoots()
    }

    deinit {
        for url in rootURLs.values {
            url.stopAccessingSecurityScopedResource()
        }
    }

    // MARK: - 文件夹授权（多文件夹）

    private func restoreRoots() {
        if let data = defaults.data(forKey: rootsKey) {
            guard let decoded = try? JSONDecoder().decode([LibraryRoot].self, from: data) else { return }
            var updated = decoded
            var changed = false
            for index in updated.indices {
                var stale = false
                if let url = try? URL(
                    resolvingBookmarkData: updated[index].bookmark,
                    options: [.withoutUI],
                    relativeTo: nil,
                    bookmarkDataIsStale: &stale
                ) {
                    _ = url.startAccessingSecurityScopedResource()
                    rootURLs[updated[index].id] = url
                    let resolvedName = url.lastPathComponent
                    if updated[index].name != resolvedName {
                        updated[index].name = resolvedName
                        changed = true
                    }
                    if stale, let fresh = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) {
                        updated[index].bookmark = fresh
                        changed = true
                    }
                }
            }
            roots = updated
            if changed { saveRoots() }
            return
        }
        migrateLegacyRoot()
    }

    /// 旧版本只有一个媒体文件夹，升级后自动迁移成第一个文件夹
    private func migrateLegacyRoot() {
        guard let data = defaults.data(forKey: legacyBookmarkKey) else { return }
        var stale = false
        guard let url = try? URL(
            resolvingBookmarkData: data,
            options: [.withoutUI],
            relativeTo: nil,
            bookmarkDataIsStale: &stale
        ), let bookmark = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) else {
            defaults.removeObject(forKey: legacyBookmarkKey)
            return
        }
        _ = url.startAccessingSecurityScopedResource()
        let root = LibraryRoot(id: UUID(), name: url.lastPathComponent, bookmark: bookmark)
        roots = [root]
        rootURLs[root.id] = url
        let prefix = root.id.uuidString + "/"

        progress = Dictionary(uniqueKeysWithValues: progress.map { (prefix + $0.key, $0.value) })
        if let encoded = try? JSONEncoder().encode(progress) {
            defaults.set(encoded, forKey: progressKey)
        }
        recentPaths = recentPaths.map { prefix + $0 }
        defaults.set(recentPaths, forKey: recentKey)
        for index in categories.indices {
            categories[index].paths = categories[index].paths.map { prefix + $0 }
        }
        saveCategories()
        saveRoots()
        defaults.removeObject(forKey: legacyBookmarkKey)
    }

    private func saveRoots() {
        if let data = try? JSONEncoder().encode(roots) {
            defaults.set(data, forKey: rootsKey)
        }
    }

    /// 添加一个或多个媒体文件夹（文件选择器里可多选）
    @discardableResult
    func addRoots(_ urls: [URL]) -> Int {
        var added = 0
        for url in urls {
            let targetPath = url.standardizedFileURL.path
            if rootURLs.values.contains(where: { $0.standardizedFileURL.path == targetPath }) {
                continue
            }
            _ = url.startAccessingSecurityScopedResource()
            guard let bookmark = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) else {
                continue
            }
            let root = LibraryRoot(id: UUID(), name: url.lastPathComponent, bookmark: bookmark)
            rootURLs[root.id] = url
            roots.append(root)
            added += 1
        }
        if added > 0 {
            saveRoots()
        }
        return added
    }

    /// 移除一个媒体文件夹，同时清理它在进度、最近播放、分类里的记录（不影响磁盘文件）
    func removeRoot(id: UUID) {
        rootURLs[id]?.stopAccessingSecurityScopedResource()
        rootURLs.removeValue(forKey: id)
        roots.removeAll { $0.id == id }
        saveRoots()

        let rootPath = id.uuidString
        let prefix = rootPath + "/"
        progress = progress.filter { !($0.key == rootPath || $0.key.hasPrefix(prefix)) }
        if let encoded = try? JSONEncoder().encode(progress) {
            defaults.set(encoded, forKey: progressKey)
        }
        recentPaths.removeAll { $0 == rootPath || $0.hasPrefix(prefix) }
        defaults.set(recentPaths, forKey: recentKey)
        categories = categories.map { category in
            var copy = category
            copy.paths.removeAll { $0 == rootPath || $0.hasPrefix(prefix) }
            return copy
        }
        saveCategories()
        ThumbnailStore.shared.removeAll()
    }

    func rootName(forID idString: String) -> String? {
        roots.first { $0.id.uuidString == idString }?.name
    }

    /// 路径规则："<文件夹UUID>/<文件夹内相对路径>"；空字符串是「全部文件夹」根列表
    func title(for path: String) -> String {
        if path.isEmpty { return "全部文件夹" }
        let comps = path.components(separatedBy: "/")
        if comps.count == 1 {
            return rootName(forID: comps[0]) ?? "文件夹"
        }
        return comps.last ?? "文件夹"
    }

    func url(for path: String) -> URL? {
        if path.isEmpty { return nil }
        let comps = path.components(separatedBy: "/")
        guard let id = UUID(uuidString: comps[0]), let root = rootURLs[id] else { return nil }
        if comps.count == 1 { return root }
        let relative = comps.dropFirst().joined(separator: "/")
        return root.appendingPathComponent(relative)
    }

    // MARK: - 目录扫描

    func items(in relativePath: String) -> [MediaItem] {
        if relativePath.isEmpty {
            return roots.compactMap { root in
                guard rootURLs[root.id] != nil else { return nil }
                return MediaItem(
                    path: root.id.uuidString,
                    name: root.name,
                    isDirectory: true,
                    kind: .folder,
                    size: nil,
                    modified: nil
                )
            }
        }
        guard let dir = url(for: relativePath) else { return [] }
        let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey]
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var results: [MediaItem] = []
        for fileURL in urls {
            let values = try? fileURL.resourceValues(forKeys: Set(keys))
            let isDirectory = values?.isDirectory ?? false
            let name = fileURL.lastPathComponent
            let childPath = relativePath + "/" + name
            if isDirectory {
                results.append(MediaItem(
                    path: childPath,
                    name: name,
                    isDirectory: true,
                    kind: .folder,
                    size: nil,
                    modified: values?.contentModificationDate
                ))
            } else if let kind = MediaKind(fileName: name) {
                results.append(MediaItem(
                    path: childPath,
                    name: name,
                    isDirectory: false,
                    kind: kind,
                    size: values?.fileSize.map { Int64($0) },
                    modified: values?.contentModificationDate
                ))
            }
        }
        return results
    }

    // MARK: - 播放进度

    func savedTime(for path: String) -> Double {
        progress[path] ?? 0
    }

    func saveProgress(path: String, seconds: Double) {
        if seconds < 1 {
            progress.removeValue(forKey: path)
        } else {
            progress[path] = seconds
        }
        if let data = try? JSONEncoder().encode(progress) {
            defaults.set(data, forKey: progressKey)
        }
    }

    private func loadProgress() {
        if let data = defaults.data(forKey: progressKey),
           let decoded = try? JSONDecoder().decode([String: Double].self, from: data) {
            progress = decoded
        }
    }

    // MARK: - 最近播放

    func markPlayed(path: String) {
        recentPaths.removeAll { $0 == path }
        recentPaths.insert(path, at: 0)
        if recentPaths.count > 30 {
            recentPaths = Array(recentPaths.prefix(30))
        }
        defaults.set(recentPaths, forKey: recentKey)
    }

    // MARK: - 分类

    @discardableResult
    func addCategory(name: String) -> UUID {
        let category = Category(name: name)
        categories.append(category)
        saveCategories()
        return category.id
    }

    func add(paths: [String], to categoryID: UUID) {
        guard let index = categories.firstIndex(where: { $0.id == categoryID }) else { return }
        for path in paths where !categories[index].paths.contains(path) {
            categories[index].paths.append(path)
        }
        saveCategories()
    }

    func remove(path: String, from categoryID: UUID) {
        guard let index = categories.firstIndex(where: { $0.id == categoryID }) else { return }
        categories[index].paths.removeAll { $0 == path }
        saveCategories()
    }

    func deleteCategories(at offsets: IndexSet) {
        for index in offsets.reversed() where categories.indices.contains(index) {
            categories.remove(at: index)
        }
        saveCategories()
    }

    private func saveCategories() {
        if let data = try? JSONEncoder().encode(categories) {
            defaults.set(data, forKey: categoriesKey)
        }
    }

    private func loadCategories() {
        if let data = defaults.data(forKey: categoriesKey),
           let decoded = try? JSONDecoder().decode([Category].self, from: data) {
            categories = decoded
        }
    }
}