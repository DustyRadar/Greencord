import AppKit
import SwiftUI
import TransportCore
import UniformTypeIdentifiers

struct FileBrowserView: View {
    @Bindable var model: AppModel
    @State private var isDropTargeted = false
    @State private var hoveredFolderID: String?

    var body: some View {
        VStack(spacing: 0) {
            filterBar
                .overlay(alignment: .bottom) {
                    if model.isLoadingDirectory {
                        ProgressView()
                            .progressViewStyle(.linear)
                            .controlSize(.mini)
                            .tint(Color.greencordEmerald)
                            .frame(height: 2)
                            .clipped()
                    }
                }
            Divider()
            contentArea
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay {
                    if isDropTargeted {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(Color.greencordEmerald, style: StrokeStyle(lineWidth: 2.5, dash: [8, 5]))
                            .background(Color.greencordEmerald.opacity(0.08))
                            .padding(8)
                            .allowsHitTesting(false)
                    }
                }
                .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
                    handleDrop(providers: providers)
                }
        }
    }

    private var filterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(ItemFilterChip.allCases) { chip in
                    let selected = model.activeFilter == chip
                    Button {
                        withAnimation(.snappy(duration: 0.18)) {
                            model.activeFilter = chip
                        }
                    } label: {
                        Text(chip.rawValue)
                            .font(.caption.weight(selected ? .semibold : .medium))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(
                                Capsule()
                                    .fill(selected ? Color.greencordEmerald.opacity(0.18) : Color.primary.opacity(0.05))
                            )
                            .foregroundStyle(selected ? Color.greencordEmerald : .secondary)
                    }
                    .buttonStyle(.plain)
                }

                Spacer(minLength: 12)

                Menu {
                    ForEach(ItemSortField.allCases) { field in
                        Button {
                            if model.sortField == field {
                                model.sortAscending.toggle()
                            } else {
                                model.sortField = field
                                model.sortAscending = true
                            }
                        } label: {
                            HStack {
                                Text(field.rawValue)
                                if model.sortField == field {
                                    Image(systemName: model.sortAscending ? "chevron.up" : "chevron.down")
                                }
                            }
                        }
                    }
                } label: {
                    Label("Sort: \(model.sortField.rawValue)", systemImage: "arrow.up.arrow.down")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
        }
    }

    @ViewBuilder
    private var contentArea: some View {
        if (model.isLoadingDirectory || model.breadcrumbs.isEmpty) && model.items.isEmpty {
            VStack(spacing: 10) {
                ProgressView()
                    .controlSize(.large)
                Text("Loading files from \(model.transport?.summary.name ?? "phone")…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if model.filteredItems.isEmpty {
            ContentUnavailableView {
                Label(
                    model.searchText.isEmpty && model.activeFilter == .all ? "Folder is Empty" : "No Matching Files",
                    systemImage: model.searchText.isEmpty ? "folder" : "magnifyingglass"
                )
            } description: {
                Text(
                    model.searchText.isEmpty
                        ? "Drag and drop files here from Finder to copy them to your phone."
                        : "Try clearing the search query or switching the filter chip to All."
                )
            } actions: {
                if model.searchText.isEmpty && model.activeFilter == .all {
                    Button("Add Files…") {
                        model.chooseFilesToAdd()
                    }
                } else {
                    Button("Reset Filters") {
                        model.searchText = ""
                        model.activeFilter = .all
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if model.layoutMode == .list {
            listView
        } else {
            gridView
        }
    }

    private var listView: some View {
        let dir = model.currentDirectory
        let savedY = dir.flatMap { model.scrollOffsetByDirectory[$0] } ?? 0
        return PersistentScrollContainer(
            targetY: savedY,
            onOffsetChanged: { newY in
                if let dir {
                    model.scrollOffsetByDirectory[dir] = newY
                }
            }
        ) {
            LazyVStack(spacing: 0) {
                ForEach(Array(model.filteredItems.enumerated()), id: \.element.id) { index, item in
                    let isSelected = model.selection.contains(item.id)
                    let isDropHover = (item.isDirectory && hoveredFolderID == item.id)
                    FileListRow(item: item, thumbnail: model.thumbnails[item.id], isSelected: isSelected)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 3)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(isSelected ? Color.accentColor : (isDropHover ? Color.greencordEmerald.opacity(0.22) : (index % 2 == 1 ? Color.primary.opacity(0.03) : .clear)))
                                .padding(.horizontal, 6)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(isDropHover ? Color.greencordEmerald : .clear, lineWidth: 1.5)
                                .padding(.horizontal, 6)
                        )
                        .foregroundStyle(isSelected ? .white : .primary)
                        .contentShape(Rectangle())
                        .onAppear { model.loadThumbnailIfNeeded(for: item) }
                        .onHover { hovering in
                            if hovering {
                                model.hoveredItem = item
                            } else if model.hoveredItem?.id == item.id {
                                model.hoveredItem = nil
                            }
                        }
                        .onDrop(
                            of: [.greencordRemoteItem, .fileURL],
                            isTargeted: Binding(
                                get: { hoveredFolderID == item.id },
                                set: { targeted in
                                    guard item.isDirectory else { return }
                                    if targeted {
                                        hoveredFolderID = item.id
                                    } else if hoveredFolderID == item.id {
                                        hoveredFolderID = nil
                                    }
                                }
                            )
                        ) { providers in
                            guard item.isDirectory else { return false }
                            return handleFolderDrop(providers: providers, into: item)
                        }
                        .onTapGesture {
                            model.handleItemClick(
                                item,
                                modifiers: NSEvent.modifierFlags,
                                clickCount: NSApp.currentEvent?.clickCount ?? 1
                            )
                        }
                        .contextMenu {
                            let menuIDs: Set<String> = model.selection.contains(item.id) ? model.selection : [item.id]
                            selectionContextMenu(for: menuIDs)
                        }
                }
            }
            .padding(.vertical, 4)
        }
        .id(dir)
    }

    private var gridView: some View {
        let dir = model.currentDirectory
        let savedY = dir.flatMap { model.scrollOffsetByDirectory[$0] } ?? 0
        let columns = [GridItem(.adaptive(minimum: 126, maximum: 156), spacing: 14)]
        return PersistentScrollContainer(
            targetY: savedY,
            onOffsetChanged: { newY in
                if let dir {
                    model.scrollOffsetByDirectory[dir] = newY
                }
            }
        ) {
            LazyVGrid(columns: columns, spacing: 16) {
                ForEach(model.filteredItems) { item in
                    let isSelected = model.selection.contains(item.id)
                    let isDropHover = (item.isDirectory && hoveredFolderID == item.id)
                    FileGridTile(item: item, thumbnail: model.thumbnails[item.id], isSelected: isSelected || isDropHover)
                        .onAppear { model.loadThumbnailIfNeeded(for: item) }
                        .onHover { hovering in
                            if hovering {
                                model.hoveredItem = item
                            } else if model.hoveredItem?.id == item.id {
                                model.hoveredItem = nil
                            }
                        }
                        .onDrop(
                            of: [.greencordRemoteItem, .fileURL],
                            isTargeted: Binding(
                                get: { hoveredFolderID == item.id },
                                set: { targeted in
                                    guard item.isDirectory else { return }
                                    if targeted {
                                        hoveredFolderID = item.id
                                    } else if hoveredFolderID == item.id {
                                        hoveredFolderID = nil
                                    }
                                }
                            )
                        ) { providers in
                            guard item.isDirectory else { return false }
                            return handleFolderDrop(providers: providers, into: item)
                        }
                        .onTapGesture {
                            model.handleItemClick(
                                item,
                                modifiers: NSEvent.modifierFlags,
                                clickCount: NSApp.currentEvent?.clickCount ?? 1
                            )
                        }
                        .contextMenu { selectionContextMenu(for: [item.id]) }
                }
            }
            .padding(16)
        }
        .id(dir)
        .onTapGesture {
            model.selection.removeAll()
        }
    }

    @ViewBuilder
    private func selectionContextMenu(for selectedIDs: Set<String>) -> some View {
        let targets = model.filteredItems.filter { selectedIDs.contains($0.id) }
        if let primary = targets.first {
            if targets.count == 1 && primary.isDirectory {
                Button("Open") {
                    Task { await model.openItem(primary) }
                }
                Button("Quick Look") {
                    model.selection = [primary.id]
                    Task { await model.quickLookSelected() }
                }
            } else if targets.allSatisfy({ !$0.isDirectory }) {
                if targets.count == 1 {
                    Button("Open") {
                        Task { await model.openFile(primary) }
                    }
                    Button("Quick Look") {
                        model.selection = [primary.id]
                        Task { await model.quickLookSelected() }
                    }
                    Divider()
                }
                Button("Copy") {
                    model.copyToClipboard(targets)
                }
                if model.canPasteFiles() {
                    Button("Paste") {
                        model.pasteFromClipboard()
                    }
                }
            }
            Divider()
            if targets.count == 1 {
                Button("Get Info") {
                    model.infoTarget = primary
                }
                Button("Rename") {
                    model.renameTarget = primary
                    model.renameText = primary.name
                }
            }
            Button("Delete", role: .destructive) {
                model.deleteTargets = targets
                model.showDeleteConfirm = true
            }
        }
    }

    private func handleFolderDrop(providers: [NSItemProvider], into folder: RemoteItem) -> Bool {
        guard let destDir = model.directoryRef(for: folder) else { return false }
        var handled = false
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.greencordRemoteItem.identifier) {
                handled = true
                provider.loadDataRepresentation(forTypeIdentifier: UTType.greencordRemoteItem.identifier) { data, _ in
                    guard let data, let ids = try? JSONDecoder().decode([String].self, from: data) else { return }
                    Task { @MainActor in
                        model.moveItems(withIDs: ids, into: destDir, destinationName: folder.name)
                    }
                }
            } else if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                handled = true
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { data, _ in
                    if let urlData = data as? Data, let url = URL(dataRepresentation: urlData, relativeTo: nil) {
                        Task { @MainActor in model.uploadURLs([url], into: destDir) }
                    } else if let url = data as? URL {
                        Task { @MainActor in model.uploadURLs([url], into: destDir) }
                    }
                }
            }
        }
        return handled
    }

    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        var matched = false
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            matched = true
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { data, _ in
                guard let urlData = data as? Data,
                      let url = URL(dataRepresentation: urlData, relativeTo: nil) else {
                    if let url = data as? URL {
                        Task { @MainActor in model.uploadURLs([url]) }
                    }
                    return
                }
                Task { @MainActor in model.uploadURLs([url]) }
            }
        }
        return matched
    }
}

private struct FileListRow: View {
    let item: RemoteItem
    let thumbnail: NSImage?
    let isSelected: Bool

    var body: some View {
        HStack(spacing: 10) {
            Group {
                if let thumbnail {
                    Image(nsImage: thumbnail)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: 28, height: 28)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                } else {
                    Image(systemName: item.sfSymbol)
                        .font(.system(size: 16))
                        .foregroundStyle(isSelected ? .white : iconColor)
                        .frame(width: 28, height: 28)
                }
            }

            Text(item.name)
                .font(.body)
                .foregroundStyle(isSelected ? .white : .primary)
                .lineLimit(1)
                .truncationMode(.middle)

            Spacer()

            Text(item.isDirectory ? "—" : ByteCountFormatter.string(fromByteCount: Int64(item.size), countStyle: .file))
                .font(.callout.monospacedDigit())
                .foregroundStyle(isSelected ? Color.white.opacity(0.85) : .secondary)
                .frame(width: 86, alignment: .trailing)

            Text(item.modifiedDate.map { dateFormatter.string(from: $0) } ?? "—")
                .font(.caption)
                .foregroundStyle(isSelected ? Color.white.opacity(0.75) : .secondary)
                .lineLimit(1)
                .frame(width: 162, alignment: .trailing)
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
    }

    private var iconColor: Color {
        if item.isDirectory { return .greencordEmerald }
        if item.isImage { return .teal }
        if item.isVideo { return .purple }
        if item.isAudio { return .pink }
        if item.isArchive { return .orange }
        return .secondary
    }
}

private struct FileGridTile: View {
    let item: RemoteItem
    let thumbnail: NSImage?
    let isSelected: Bool

    var body: some View {
        VStack(spacing: 8) {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(isSelected ? Color.greencordEmerald.opacity(0.14) : Color.primary.opacity(0.04))
                    .frame(width: 112, height: 92)

                if let thumbnail {
                    Image(nsImage: thumbnail)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: 100, height: 80)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                } else {
                    Image(systemName: item.sfSymbol)
                        .font(.system(size: 38, weight: .regular))
                        .foregroundStyle(item.isDirectory ? Color.greencordEmerald : .secondary)
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(isSelected ? Color.greencordEmerald : .clear, lineWidth: 2)
            )

            VStack(spacing: 2) {
                Text(item.name)
                    .font(.caption.weight(isSelected ? .semibold : .regular))
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                Text(item.isDirectory ? "Folder" : ByteCountFormatter.string(fromByteCount: Int64(item.size), countStyle: .file))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(6)
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
    }
}

private struct ScrollMetrics: Equatable {
    let offsetY: CGFloat
    let contentHeight: CGFloat
    let containerHeight: CGFloat
}

/// Restores a folder's exact pixel scroll offset on mount using macOS 15 `ScrollPosition(y:)`
/// and never lets initial layout overwrite the saved offset with `0`.
private struct PersistentScrollContainer<Content: View>: View {
    let targetY: CGFloat
    let onOffsetChanged: (CGFloat) -> Void
    @ViewBuilder let content: () -> Content

    @State private var position: ScrollPosition
    @State private var didRestore: Bool
    @State private var lastReportedY: CGFloat = -1

    init(
        targetY: CGFloat,
        onOffsetChanged: @escaping (CGFloat) -> Void,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.targetY = max(0, targetY)
        self.onOffsetChanged = onOffsetChanged
        self.content = content
        self._position = State(initialValue: ScrollPosition(y: max(0, targetY)))
        self._didRestore = State(initialValue: targetY <= 0.5)
    }

    var body: some View {
        ScrollView {
            content()
        }
        .scrollPosition($position)
        .onScrollPhaseChange { _, newPhase in
            if newPhase == .interacting {
                didRestore = true
            }
        }
        .onScrollGeometryChange(for: ScrollMetrics.self) { geo in
            ScrollMetrics(
                offsetY: max(0, geo.contentOffset.y + geo.contentInsets.top),
                contentHeight: geo.contentSize.height,
                containerHeight: geo.containerSize.height
            )
        } action: { _, m in
            guard m.contentHeight > m.containerHeight + 1 else { return }
            if !didRestore && targetY > 0.5 {
                let maxScroll = max(0, m.contentHeight - m.containerHeight)
                let clamped = min(targetY, maxScroll)
                var tx = Transaction()
                tx.disablesAnimations = true
                withTransaction(tx) {
                    position.scrollTo(y: clamped)
                }
                if abs(m.offsetY - clamped) <= 2 || clamped == 0 {
                    didRestore = true
                    lastReportedY = clamped
                }
                return
            }
            if didRestore && abs(m.offsetY - lastReportedY) > 0.5 {
                lastReportedY = m.offsetY
                onOffsetChanged(m.offsetY)
            }
        }
    }
}

private let dateFormatter: DateFormatter = {
    let f = DateFormatter()
    f.dateStyle = .medium
    f.timeStyle = .short
    return f
}()
