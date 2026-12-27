import SwiftUI
import UniformTypeIdentifiers

enum SidebarSelection: Hashable {
    case browse
    case recent
    case category(UUID)
    case settings
}

struct RootView: View {
    @EnvironmentObject private var library: LibraryStore
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("nightShiftEnabled") private var nightShiftEnabled = false
    @AppStorage("nightShiftIntensity") private var nightShiftIntensity = 0.5
    @State private var selection: SidebarSelection? = .browse
    @State private var showFolderPicker = false
    @State private var showNewCategoryAlert = false
    @State private var newCategoryName = ""

    var body: some View {
        NavigationSplitView {
            sidebar
                .navigationTitle("文件夹播放器")
                .navigationSplitViewColumnWidth(min: 240, ideal: 280, max: 340)
        } detail: {
            NavigationStack {
                detailContent
            }
        }
        .sheet(isPresented: $showFolderPicker) {
            DocumentPicker(contentTypes: [.folder]) { urls in
                showFolderPicker = false
                if !urls.isEmpty {
                    library.addRoots(urls)
                }
            }
        }
        .alert("新建分类", isPresented: $showNewCategoryAlert) {
            TextField("分类名称", text: $newCategoryName)
            Button("取消", role: .cancel) { newCategoryName = "" }
            Button("创建") {
                let name = newCategoryName.trimmingCharacters(in: .whitespacesAndNewlines)
                if !name.isEmpty {
                    _ = library.addCategory(name: name)
                }
                newCategoryName = ""
            }
        }
        .onAppear { applyNightShift() }
        .onChange(of: nightShiftEnabled) { _, _ in applyNightShift() }
        .onChange(of: nightShiftIntensity) { _, _ in applyNightShift() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { applyNightShift() }
        }
    }

    private func applyNightShift() {
        NightShiftManager.shared.apply(enabled: nightShiftEnabled, intensity: nightShiftIntensity)
    }

    private var sidebar: some View {
        List(selection: $selection) {
            Section("媒体库") {
                Label("浏览文件夹", systemImage: "folder")
                    .tag(SidebarSelection.browse)
                Label("最近播放", systemImage: "clock")
                    .tag(SidebarSelection.recent)
            }

            Section("分类") {
                ForEach(library.categories) { category in
                    Label(category.name, systemImage: "square.grid.2x2")
                        .tag(SidebarSelection.category(category.id))
                }
                .onDelete(perform: deleteCategories)

                Button {
                    newCategoryName = ""
                    showNewCategoryAlert = true
                } label: {
                    Label("新建分类", systemImage: "plus")
                }
            }

            Section("文件夹") {
                ForEach(library.roots) { root in
                    Label(root.name, systemImage: "folder.fill")
                        .lineLimit(1)
                        .contextMenu {
                            Button(role: .destructive) {
                                library.removeRoot(id: root.id)
                            } label: {
                                Label("移除这个文件夹", systemImage: "trash")
                            }
                        }
                }

                Button {
                    showFolderPicker = true
                } label: {
                    Label(
                        library.roots.isEmpty ? "选择媒体文件夹（可多选）" : "添加文件夹（可多选）",
                        systemImage: "folder.badge.plus"
                    )
                }

                if !library.roots.isEmpty {
                    Text("已添加 \(library.roots.count) 个文件夹；长按文件夹名可移除。其它文件夹里的内容都保留，不会动磁盘文件。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }

            Section("系统") {
                Label("设置", systemImage: "gearshape")
                    .tag(SidebarSelection.settings)
            }
        }
        .listStyle(.sidebar)
    }

    @ViewBuilder
    private var detailContent: some View {
        if library.roots.isEmpty {
            WelcomeView(onChooseFolder: { showFolderPicker = true })
        } else {
            switch selection ?? .browse {
            case .browse:
                FolderBrowserView(path: "")
            case .recent:
                RecentView()
            case .category(let id):
                CategoryDetailView(categoryID: id)
            case .settings:
                SettingsView()
            }
        }
    }

    private func deleteCategories(_ offsets: IndexSet) {
        library.deleteCategories(at: offsets)
    }
}

struct WelcomeView: View {
    var onChooseFolder: () -> Void

    var body: some View {
        VStack(spacing: 24) {
            Image(systemName: "folder.badge.plus")
                .font(.system(size: 72, weight: .regular))
                .foregroundStyle(Color.accentColor)
            Text("选择一个媒体文件夹")
                .font(.title2.bold())
            Text("可以一次多选几个文件夹作为媒体库，授权后按你建好的文件夹分类浏览、播放，并自动记住播放进度。\n以后还能随时在左侧「文件夹」里继续添加或移除。")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 540)
            Button(action: onChooseFolder) {
                Label("选择文件夹（可多选）", systemImage: "folder")
                    .font(.headline)
                    .padding(.horizontal, 8)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(uiColor: .systemGroupedBackground))
    }
}

struct DocumentPicker: UIViewControllerRepresentable {
    let contentTypes: [UTType]
    var allowsMultipleSelection = true
    let onPick: ([URL]) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: contentTypes, asCopy: false)
        picker.delegate = context.coordinator
        picker.allowsMultipleSelection = allowsMultipleSelection
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: ([URL]) -> Void
        init(onPick: @escaping ([URL]) -> Void) { self.onPick = onPick }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            onPick(urls)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            onPick([])
        }
    }
}