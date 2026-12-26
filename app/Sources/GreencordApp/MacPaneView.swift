import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct MacLocalItem: Identifiable, Hashable {
    let url: URL
    let name: String
    let isDirectory: Bool
    let size: UInt64
    var id: URL { url }
}

/// Right-hand local Mac pane shown when Dual-Pane Mode (`⌘D`) is enabled.
struct MacPaneView: View {
    @Bindable var model: AppModel
    @State private var entries: [MacLocalItem] = []
    @State private var selectedURLs: Set<URL> = []
    @State private var isDropTargeted = false

    private let shortcuts: [(String, String, URL)] = {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [
            ("Downloads", "arrow.down.circle", home.appendingPathComponent("Downloads")),
            ("Desktop", "menubar.dock.rectangle", home.appendingPathComponent("Desktop")),
            ("Pictures", "photo.on.rectangle", home.appendingPathComponent("Pictures")),
            ("Documents", "doc", home.appendingPathComponent("Documents")),
        ]
    }()

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "laptopcomputer")
                    .foregroundStyle(.secondary)
                Text(model.macCurrentURL.lastPathComponent)
                    .font(.headline)
                    .lineLimit(1)
                Spacer()
                Menu {
                    ForEach(shortcuts, id: \.0) { label, symbol, url in
                        Button {
                            model.macCurrentURL = url
                            reload()
                        } label: {
                            Label(label, systemImage: symbol)
                        }
                    }
                    Divider()
                    Button("Choose Folder…") {
                        let panel = NSOpenPanel()
                        panel.canChooseDirectories = true
                        panel.canChooseFiles = false
                        if panel.runModal() == .OK, let u = panel.url {
                            model.macCurrentURL = u
                            reload()
                        }
                    }
                } label: {
                    Image(systemName: "folder.badge.gearshape")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()

                Button {
                    let parent = model.macCurrentURL.deletingLastPathComponent()
                    model.macCurrentURL = parent
                    reload()
                } label: {
                    Image(systemName: "arrow.up")
                }
                .buttonStyle(.borderless)
                .help("Parent Folder")

                Button {
                    let urls = Array(selectedURLs)
                    if !urls.isEmpty { model.uploadURLs(urls) }
                } label: {
                    Label("Send", systemImage: "arrow.left")
                        .font(.caption.weight(.medium))
                }
                .disabled(selectedURLs.isEmpty || model.transport == nil)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            Divider()

            List(entries, selection: $selectedURLs) { entry in
                HStack(spacing: 8) {
                    Image(systemName: entry.isDirectory ? "folder.fill" : "doc.fill")
                        .foregroundStyle(entry.isDirectory ? .blue : .secondary)
                    Text(entry.name)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    if !entry.isDirectory {
                        Text(ByteCountFormatter.string(fromByteCount: Int64(entry.size), countStyle: .file))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                .tag(entry.url)
                .onDrag {
                    NSItemProvider(contentsOf: entry.url) ?? NSItemProvider()
                }
            }
            .listStyle(.inset(alternatesRowBackgrounds: true))
            .id(model.macCurrentURL)
            .overlay {
                if isDropTargeted {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(Color.greencordEmerald, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                        .padding(6)
                        .allowsHitTesting(false)
                }
            }
            .onDrop(of: [.greencordRemoteItem], isTargeted: $isDropTargeted) { providers in
                var handled = false
                for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.greencordRemoteItem.identifier) {
                    handled = true
                    provider.loadDataRepresentation(forTypeIdentifier: UTType.greencordRemoteItem.identifier) { data, _ in
                        guard let data, let ids = try? JSONDecoder().decode([String].self, from: data) else { return }
                        Task { @MainActor in
                            model.copyRemoteItems(withIDs: ids, toLocalFolder: model.macCurrentURL)
                        }
                    }
                }
                return handled
            }
            .contextMenu(forSelectionType: URL.self) { urls in
                let chosen = entries.filter { urls.contains($0.url) }
                if chosen.contains(where: { !$0.isDirectory }) {
                    Button("Send to Phone") {
                        model.uploadURLs(chosen.filter { !$0.isDirectory }.map(\.url))
                    }
                }
                if let first = chosen.first {
                    Button("Reveal in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([first.url])
                    }
                }
            } primaryAction: { urls in
                guard let first = urls.first,
                      let entry = entries.first(where: { $0.url == first }) else { return }
                if entry.isDirectory {
                    model.macCurrentURL = entry.url
                    reload()
                } else {
                    NSWorkspace.shared.open(entry.url)
                }
            }
        }
        .onAppear(perform: reload)
        .onChange(of: model.macCurrentURL) { _, _ in reload() }
    }

    private func reload() {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .isHiddenKey]
        guard let urls = try? fm.contentsOfDirectory(
            at: model.macCurrentURL,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        ) else {
            entries = []
            return
        }
        entries = urls.compactMap { url in
            let vals = try? url.resourceValues(forKeys: Set(keys))
            let isDir = vals?.isDirectory ?? false
            let size = UInt64(vals?.fileSize ?? 0)
            return MacLocalItem(url: url, name: url.lastPathComponent, isDirectory: isDir, size: size)
        }.sorted { a, b in
            if a.isDirectory != b.isDirectory { return a.isDirectory }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
    }
}
