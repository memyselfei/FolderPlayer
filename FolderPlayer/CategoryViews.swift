import SwiftUI

struct AddToCategorySheet: View {
    @EnvironmentObject private var library: LibraryStore
    @Environment(\.dismiss) private var dismiss
    let paths: [String]
    @State private var newName = ""

    var body: some View {
        NavigationStack {
            List {
                Section("已有分类") {
                    if library.categories.isEmpty {
                        Text("还没有分类，在下面新建一个")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(library.categories) { category in
                        Button {
                            library.add(paths: paths, to: category.id)
                            dismiss()
                        } label: {
                            HStack {
                                Label(category.name, systemImage: "square.grid.2x2")
                                Spacer()
                                Text("\(category.paths.count)")
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .foregroundStyle(.primary)
                    }
                }

                Section("新建分类") {
                    HStack {
                        TextField("分类名称", text: $newName)
                        Button("创建并加入") {
                            let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !name.isEmpty else { return }
                            let id = library.addCategory(name: name)
                            library.add(paths: paths, to: id)
                            dismiss()
                        }
                        .disabled(newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
            .navigationTitle("加入分类（\(paths.count) 项）")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
        }
    }
}

struct CategoryDetailView: View {
    @EnvironmentObject private var library: LibraryStore
    let categoryID: UUID
    @State private var playerRequest: PlayerRequest?

    private let columns = [GridItem(.adaptive(minimum: 170, maximum: 260), spacing: 20)]

    private var category: Category? {
        library.categories.first { $0.id == categoryID }
    }

    private var items: [MediaItem] {
        guard let category else { return [] }
        return category.paths.compactMap { path -> MediaItem? in
            guard let url = library.url(for: path) else { return nil }
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else {
                return nil
            }
            guard let kind = MediaKind(fileName: url.lastPathComponent) else { return nil }
            return MediaItem(
                path: path,
                name: url.lastPathComponent,
                isDirectory: false,
                kind: kind,
                size: nil,
                modified: nil
            )
        }
    }

    var body: some View {
        ScrollView {
            if category == nil {
                Text("分类不存在")
                    .foregroundStyle(.secondary)
                    .padding(.top, 120)
            } else if items.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "square.grid.2x2")
                        .font(.system(size: 44))
                        .foregroundStyle(.secondary)
                    Text("这个分类里还没有文件")
                        .foregroundStyle(.secondary)
                    Text("在「浏览文件夹」里点右上角「选择」，挑文件后点「加入分类」")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 360)
                }
                .frame(maxWidth: .infinity)
                .padding(.top, 120)
            } else {
                LazyVGrid(columns: columns, spacing: 22) {
                    ForEach(items) { item in
                        Button {
                            let list = items
                            guard let index = list.firstIndex(of: item) else { return }
                            playerRequest = PlayerRequest(playlist: list, startIndex: index)
                        } label: {
                            MediaCell(
                                item: item,
                                selected: false,
                                selecting: false,
                                savedText: savedText(for: item)
                            )
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button(role: .destructive) {
                                library.remove(path: item.path, from: categoryID)
                            } label: {
                                Label("从分类移除", systemImage: "trash")
                            }
                        }
                    }
                }
                .padding(20)
            }
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle(category?.name ?? "分类")
        .navigationBarTitleDisplayMode(.inline)
        .fullScreenCover(item: $playerRequest) { request in
            PlayerScreen(playlist: request.playlist, startIndex: request.startIndex)
                .environmentObject(library)
        }
    }

    private func savedText(for item: MediaItem) -> String? {
        let saved = library.savedTime(for: item.path)
        guard saved > 3 else { return nil }
        return "看到 " + formatTime(saved)
    }
}