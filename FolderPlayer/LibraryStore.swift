import Foundation
import SwiftUI

final class LibraryStore: ObservableObject {
    @Published private(set) var rootURL: URL?
    @Published private(set) var rootName: String = ""
    @Published var categories: [Category] = []
    @Published private(set) var progress: [String: Double] = [:]
    @Published private(set) var recentPaths: [String] = []

    private let defaults = UserDefaults.standard
    private let bookmarkKey = "rootFolderBookmark"
    private let categoriesKey = "categories"
    private let progressKey = "playbackProgress"
    private let recentKey = "recentPaths"

    init() {
        loadCategories()
        loadProgress()
        recentPaths = defaults.stringArray(forKey: recentKey) ?? []
        restoreRoot()
    }

    deinit {
        rootURL?.stopAccessingSecurityScopedResource()
    }

    // MARK: - 文件夹授权

    private func restoreRoot() {
        guard let data = defaults.data(forKey: bookmarkKey) else { return }
        var stale = false
        do {
            let url = try URL(
                resolvingBookmarkData: data,
                options: [.withoutUI],
                relativeTo: nil,
                bookmarkDataIsStale: &stale
            )
            if url.startAccessingSecurityScopedResource() {
                rootURL = url
                rootName = url.lastPathComponent
                if stale {
                    saveBookmark(for: url)
                }
            }
        } catch {
            defaults.removeObject(forKey: bookmarkKey)
        }
    }

    private func saveBookmark(for url: URL) {
        if let data = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) {
            defaults.set(data, forKey: bookmarkKey)
        }
    }

    func setRootFolder(_ url: URL) {
        rootURL?.stopAccessingSecurityScopedResource()
        _ = url.startAccessingSecurityScopedResource()
        saveBookmark(for: url)
        rootURL = url
        rootName = url.lastPathComponent
        progress = [:]
        recentPaths = []
        defaults.removeObject(forKey: progressKey)
        defaults.removeObject(forKey: recentKey)
        categories = []
        saveCategories()
        ThumbnailStore.shared.removeAll()
    }

    func url(for path: String) -> URL? {
        guard let root = rootURL else { return nil }
        if path.isEmpty { return root }
        return root.appendingPathComponent(path)
    }

    // MARK: - 目录扫描

    func items(in relativePath: String) -> [MediaItem] {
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
            let childPath = relativePath.isEmpty ? name : relativePath + "/" + name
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