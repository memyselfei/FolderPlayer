import SwiftUI

enum SortOption: String, CaseIterable, Identifiable {
    case name = "名称"
    case date = "修改日期"
    case size = "大小"
    var id: String { rawValue }
}

struct FolderBrowserView: View {
    @EnvironmentObject private var library: LibraryStore

    @State private var path: String
    @State private var items: [MediaItem] = []
    @State private var sort: SortOption = .name
    @State private var selecting = false
    @State private var selection: Set<String> = []
    @State private var playerRequest: PlayerRequest?
    @State private var showAddSheet = false

    init(path: String) {
        _path = State(initialValue: path)
    }

    private let columns = [GridItem(.adaptive(minimum: 170, maximum: 260), spacing: 20)]

    var body: some View {
        ScrollView {
            if items.isEmpty {
                emptyState
            } else {
                LazyVGrid(columns: columns, spacing: 22) {
                    ForEach(sortedItems) { item in
                        cell(for: item)
                    }
                }
                .padding(20)
            }
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle(titleText)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { toolbarContent }
        .task(id: path) {
            reload()
        }
        .onChange(of: library.rootURL) { reload() }
        .refreshable { reload() }
        .fullScreenCover(item: $playerRequest) { request in
            PlayerScreen(playlist: request.playlist, startIndex: request.startIndex)
                .environmentObject(library)
        }
        .sheet(isPresented: $showAddSheet, onDismiss: {
            selecting = false
            selection.removeAll()
        }) {
            AddToCategorySheet(paths: Array(selection))
                .environmentObject(library)
        }
    }

    private var titleText: String {
        if path.isEmpty {
            return library.rootName.isEmpty ? "媒体库" : library.rootName
        }
        return (path as NSString).lastPathComponent
    }

    private var sortedItems: [MediaItem] {
        items.sorted { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
            switch sort {
            case .name:
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            case .date:
                return (lhs.modified ?? .distantPast) > (rhs.modified ?? .distantPast)
            case .size:
                return (lhs.size ?? 0) > (rhs.size ?? 0)
            }
        }
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItemGroup(placement: .topBarLeading) {
            if !path.isEmpty && !selecting {
                Button {
                    goUp()
                } label: {
                    Label("上一级", systemImage: "chevron.left")
                }
            }
        }
        ToolbarItemGroup(placement: .topBarTrailing) {
            Menu {
                Picker("排序方式", selection: $sort) {
                    ForEach(SortOption.allCases) { option in
                        Text(option.rawValue).tag(option)
                    }
                }
            } label: {
                Label("排序", systemImage: "arrow.up.arrow.down")
            }

            Button {
                selecting.toggle()
                if !selecting { selection.removeAll() }
            } label: {
                Label(
                    selecting ? "完成" : "选择",
                    systemImage: selecting ? "checkmark.circle.fill" : "checkmark.circle"
                )
            }

            if selecting && !selection.isEmpty {
                Button {
                    showAddSheet = true
                } label: {
                    Label("加入分类", systemImage: "folder.badge.plus")
                }
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "tray")
                .font(.system(size: 44))
                .foregroundStyle(.secondary)
            Text("这个文件夹里没有可播放的文件")
                .foregroundStyle(.secondary)
            if !path.isEmpty {
                Button("返回上一级") { goUp() }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 120)
    }

    @ViewBuilder
    private func cell(for item: MediaItem) -> some View {
        Button {
            handleTap(item)
        } label: {
            MediaCell(
                item: item,
                selected: selection.contains(item.path),
                selecting: selecting,
                savedText: savedText(for: item)
            )
        }
        .buttonStyle(.plain)
        .contextMenu {
            if !item.isDirectory {
                Button {
                    selection = [item.path]
                    selecting = true
                    showAddSheet = true
                } label: {
                    Label("加入分类", systemImage: "folder.badge.plus")
                }
            }
        }
    }

    private func handleTap(_ item: MediaItem) {
        if selecting {
            if selection.contains(item.path) {
                selection.remove(item.path)
            } else {
                selection.insert(item.path)
            }
            return
        }
        if item.isDirectory {
            selection.removeAll()
            path = item.path
        } else {
            let playable = sortedItems.filter { !$0.isDirectory }
            guard let index = playable.firstIndex(of: item) else { return }
            playerRequest = PlayerRequest(playlist: playable, startIndex: index)
        }
    }

    private func savedText(for item: MediaItem) -> String? {
        guard !item.isDirectory else { return nil }
        let saved = library.savedTime(for: item.path)
        guard saved > 3 else { return nil }
        return "看到 " + formatTime(saved)
    }

    private func reload() {
        items = library.items(in: path)
    }

    private func goUp() {
        guard !path.isEmpty else { return }
        var comps = path.components(separatedBy: "/")
        comps.removeLast()
        path = comps.joined(separator: "/")
    }
}

struct MediaCell: View {
    @EnvironmentObject private var library: LibraryStore
    let item: MediaItem
    let selected: Bool
    let selecting: Bool
    let savedText: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color(uiColor: .secondarySystemGroupedBackground))
                thumbnailContent
            }
            .aspectRatio(16.0 / 10.0, contentMode: .fit)
            .overlay(alignment: .topTrailing) { selectionBadge }
            .overlay(alignment: .bottomLeading) { savedBadge }
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(Color.accentColor, lineWidth: selected ? 3 : 0)
            )

            VStack(alignment: .leading, spacing: 2) {
                Text(item.name)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                if item.isDirectory {
                    Text("文件夹")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if let size = item.size {
                    Text(byteText(size))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private var thumbnailContent: some View {
        if item.isDirectory {
            Image(systemName: "folder.fill")
                .font(.system(size: 46))
                .foregroundStyle(Color.yellow)
        } else if item.kind == .video, let url = library.url(for: item.path) {
            ThumbnailView(path: item.path, url: url)
        } else {
            Image(systemName: "music.note")
                .font(.system(size: 40))
                .foregroundStyle(Color.teal)
        }
    }

    @ViewBuilder
    private var selectionBadge: some View {
        if selecting {
            Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                .font(.system(size: 24))
                .foregroundStyle(selected ? Color.accentColor : Color.white)
                .shadow(radius: 2)
                .padding(8)
        }
    }

    @ViewBuilder
    private var savedBadge: some View {
        if let savedText {
            Text(savedText)
                .font(.caption2.weight(.medium))
                .foregroundStyle(.white)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(Color.black.opacity(0.7), in: Capsule())
                .padding(8)
        }
    }
}

struct ThumbnailView: View {
    let path: String
    let url: URL
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: "film")
                    .font(.system(size: 34))
                    .foregroundStyle(.secondary)
            }
        }
        .task(id: path) {
            if image == nil {
                image = await ThumbnailStore.shared.thumbnail(path: path, url: url)
            }
        }
    }
}