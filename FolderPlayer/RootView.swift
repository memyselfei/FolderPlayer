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
            DocumentPicker(contentTypes: [.folder]) { url in
                showFolderPicker = false
                if let url {
                    library.setRootFolder(url)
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
                if let rootURL = library.rootURL {
                    Button {
                        showFolderPicker = true
                    } label: {
                        Label("更换媒体文件夹", systemImage: "folder.badge.gearshape")
                    }
                    Text(rootURL.lastPathComponent)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    Button {
                        showFolderPicker = true
                    } label: {
                        Label("选择媒体文件夹", systemImage: "folder.badge.plus")
                    }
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
        if library.rootURL == nil {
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
            Text("授权后可以按你建好的文件夹分类浏览、播放，并自动记住播放进度。\n可以在「文件」App 里建好「电影」「课程」「演唱会」等文件夹。")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 520)
            Button(action: onChooseFolder) {
                Label("选择文件夹", systemImage: "folder")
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
    let onPick: (URL?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: contentTypes, asCopy: false)
        picker.delegate = context.coordinator
        picker.allowsMultipleSelection = false
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: (URL?) -> Void
        init(onPick: @escaping (URL?) -> Void) { self.onPick = onPick }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            onPick(urls.first)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            onPick(nil)
        }
    }
}