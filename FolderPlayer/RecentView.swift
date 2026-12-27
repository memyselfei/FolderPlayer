import SwiftUI

struct RecentView: View {
    @EnvironmentObject private var library: LibraryStore
    @State private var playerRequest: PlayerRequest?

    private let columns = [GridItem(.adaptive(minimum: 170, maximum: 260), spacing: 20)]

    private var playable: [MediaItem] {
        library.recentPaths.compactMap { path -> MediaItem? in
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
            if playable.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "clock")
                        .font(.system(size: 44))
                        .foregroundStyle(.secondary)
                    Text("还没有播放记录")
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.top, 120)
            } else {
                LazyVGrid(columns: columns, spacing: 22) {
                    ForEach(playable) { item in
                        Button {
                            let list = playable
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
                    }
                }
                .padding(20)
            }
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle("最近播放")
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