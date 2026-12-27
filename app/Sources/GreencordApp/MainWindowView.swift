import AppKit
import PreviewEngine
import SwiftUI
import TransportCore
import UniformTypeIdentifiers

struct MainWindowView: View {
    @Bindable var model: AppModel
    @State private var showSidebar = false
    @State private var dropHoveredCrumbID: String?
    private let sidebarWidth: CGFloat = 232

    var body: some View {
        HStack(spacing: 0) {
            sidebar
                .frame(width: sidebarWidth)
                .frame(width: showSidebar ? sidebarWidth : 0, alignment: .trailing)
                .opacity(showSidebar ? 1 : 0)
                .clipped()
                .allowsHitTesting(showSidebar)
                .background(.ultraThinMaterial)

            Divider()
                .opacity(showSidebar ? 1 : 0)
                .frame(width: showSidebar ? 1 : 0)

            VStack(spacing: 0) {
                if model.transport != nil {
                    breadcrumbBar
                    Divider()
                    if model.isDualPane {
                        HSplitView {
                            FileBrowserView(model: model)
                                .frame(minWidth: 400)
                            MacPaneView(model: model)
                                .frame(minWidth: 270, idealWidth: 320)
                        }
                    } else {
                        FileBrowserView(model: model)
                    }
                    Divider()
                    statusBar
                } else {
                    disconnectedView
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .overlay(alignment: .bottom) {
                bannersOverlay
            }
        }
        .clipped()
        // Follow macOS Finder HIG: show the current folder name instead of repeating the app name.
        .navigationTitle(model.breadcrumbs.last?.name ?? "")
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button {
                    withAnimation(.smooth(duration: 0.24)) {
                        showSidebar.toggle()
                    }
                } label: {
                    Image(systemName: "sidebar.leading")
                }
                .help(showSidebar ? "Hide Sidebar (⌥⌘S)" : "Show Sidebar (⌥⌘S)")
                .keyboardShortcut("s", modifiers: [.command, .option])
            }
            toolbarItems
        }
        .searchable(text: $model.searchText, placement: .toolbar, prompt: "Filter current folder")
        .sheet(item: $model.unsupportedMediaRequest) { req in
            UnsupportedMediaPromptView(
                request: req,
                onOpenExternal: {
                    if let player = MediaFormatSupport.detectExternalStreamingPlayer(), let url = req.streamURL {
                        model.openURL(url, inApp: player.appURL)
                    }
                    model.unsupportedMediaRequest = nil
                },
                onDownloadAndOpen: {
                    let item = req.item
                    model.unsupportedMediaRequest = nil
                    Task {
                        if let local = await model.ensurePreviewCached(item) {
                            NSWorkspace.shared.open(local)
                        }
                    }
                },
                onCancel: {
                    model.unsupportedMediaRequest = nil
                }
            )
        }
        .sheet(item: $model.conflictRequest) { req in
            ConflictResolutionSheet(request: req)
        }
        .sheet(item: $model.infoTarget) { item in
            ItemInfoSheet(item: item, path: model.currentPathDisplay) {
                model.infoTarget = nil
            }
        }
        .sheet(item: $model.quickShareIncomingRequest) { req in
            QuickShareIncomingSheet(
                request: req,
                saveFolderName: model.quickShareSaveFolder.lastPathComponent
            ) { accept in
                model.respondToQuickShareIncoming(accept: accept)
            }
        }
        .sheet(isPresented: $model.showQuickSharePeerPicker) {
            QuickSharePeerPickerSheet(model: model)
        }
        .sheet(item: $model.quickShareRenameTarget) { peer in
            VStack(alignment: .leading, spacing: 14) {
                Text("Rename Quick Share Device")
                    .font(.headline)
                TextField("Device nickname (e.g. My Pixel 7 Pro)", text: $model.quickShareRenameText)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 320)
                if let ip = peer.ipAddress {
                    Text("Saved for local IP \(ip)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                HStack {
                    Spacer()
                    Button("Cancel") { model.quickShareRenameTarget = nil }
                        .keyboardShortcut(.cancelAction)
                    Button("Save") { model.commitQuickSharePeerRename() }
                        .keyboardShortcut(.defaultAction)
                }
            }
            .padding(20)
        }
        .sheet(item: $model.folderQuickLook) { state in
            FolderQuickLookSheet(
                state: state,
                onOpen: {
                    model.folderQuickLook = nil
                    Task { await model.openItem(state.item) }
                },
                onClose: {
                    model.folderQuickLook = nil
                }
            )
        }
        .sheet(isPresented: $model.showNewFolderSheet) {
            VStack(alignment: .leading, spacing: 14) {
                Text("New Folder")
                    .font(.headline)
                TextField("Folder name", text: $model.newFolderName)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 300)
                HStack {
                    Spacer()
                    Button("Cancel") { model.showNewFolderSheet = false }
                        .keyboardShortcut(.cancelAction)
                    Button("Create") {
                        Task { await model.createFolder() }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.newFolderName.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .padding(20)
        }
        .sheet(item: $model.renameTarget) { item in
            VStack(alignment: .leading, spacing: 14) {
                Text("Rename \"\(item.name)\"")
                    .font(.headline)
                TextField("New name", text: $model.renameText)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 320)
                HStack {
                    Spacer()
                    Button("Cancel") { model.renameTarget = nil }
                        .keyboardShortcut(.cancelAction)
                    Button("Rename") {
                        Task { await model.commitRename() }
                    }
                    .keyboardShortcut(.defaultAction)
                }
            }
            .padding(20)
        }
        .alert("Delete \(model.deleteTargets.count == 1 ? "\"\(model.deleteTargets[0].name)\"" : "\(model.deleteTargets.count) items")?", isPresented: $model.showDeleteConfirm) {
            Button("Cancel", role: .cancel) {}
            Button("Delete Permanently", role: .destructive) {
                Task { await model.executeDelete() }
            }
        } message: {
            Text("Files deleted from Android devices bypass Trash and cannot be undone.")
        }
    }

    private var sidebar: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if let transport = model.transport {
                    Text("Device")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 4)

                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 10) {
                            Image(systemName: "smartphone")
                                .font(.title2)
                                .foregroundStyle(Color.greencordEmerald)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(transport.summary.name)
                                    .font(.headline)
                                    .lineLimit(1)
                                Text(transport.summary.speed.label)
                                    .font(.caption2)
                                    .foregroundStyle(transport.summary.speed.isSlowCable ? .orange : .secondary)
                            }
                        }

                        if let storage = model.activeStorage {
                            VStack(alignment: .leading, spacing: 3) {
                                ProgressView(value: storage.usedFraction)
                                    .tint(Color.greencordEmerald)
                                Text("\(ByteCountFormatter.string(fromByteCount: Int64(storage.freeSpaceBytes), countStyle: .file)) free of \(ByteCountFormatter.string(fromByteCount: Int64(storage.maxCapacity), countStyle: .file))")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }

                        if model.hasAuthorizedADBDevice || transport.mode == .adb {
                            HStack(spacing: 6) {
                                ForEach(TransportMode.allCases) { m in
                                    let active = transport.mode == m
                                    Button {
                                        Task { await model.switchTransportMode(to: m) }
                                    } label: {
                                        Label(m.displayName, systemImage: m.badgeSymbol)
                                            .font(.caption2.weight(.semibold))
                                            .frame(maxWidth: .infinity)
                                            .padding(.vertical, 4)
                                            .background(
                                                Capsule().fill(active ? Color.greencordEmerald.opacity(0.2) : Color.primary.opacity(0.06))
                                            )
                                            .foregroundStyle(active ? Color.greencordEmerald : .secondary)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    // Flat subtle surface inside the already-glass sidebar (avoids nested glass-on-glass GPU hitch).
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Color.primary.opacity(0.055))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
                    )
                } else {
                    Text("Connection")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 4)

                    Label("Waiting for USB", systemImage: "cable.connector")
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 4)
                }
            }
            .padding(12)
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private var breadcrumbBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 0) {
                Button {
                    Task { await model.goBack() }
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 13, weight: .semibold))
                        .frame(width: 34, height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(model.backStack.isEmpty ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.primary))
                .disabled(model.backStack.isEmpty)
                .help("Back (⌘[ or swipe right)")

                Divider()
                    .frame(height: 14)
                    .opacity(0.6)

                Button {
                    Task { await model.goForward() }
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 13, weight: .semibold))
                        .frame(width: 34, height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(model.forwardStack.isEmpty ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.primary))
                .disabled(model.forwardStack.isEmpty)
                .help("Forward (⌘] or swipe left)")
            }
            .adaptiveGlassPill()

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(Array(model.breadcrumbs.enumerated()), id: \.element.id) { idx, entry in
                        if idx > 0 {
                            Image(systemName: "chevron.right")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                        Button {
                            Task { await model.navigateToBreadcrumb(entry) }
                        } label: {
                            let isHover = dropHoveredCrumbID == entry.id
                            Text(entry.name)
                                .font(.callout.weight(idx == model.breadcrumbs.count - 1 ? .semibold : .regular))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(isHover ? Color.greencordEmerald.opacity(0.24) : (idx == model.breadcrumbs.count - 1 ? Color.primary.opacity(0.06) : .clear))
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .strokeBorder(isHover ? Color.greencordEmerald : .clear, lineWidth: 1.5)
                                )
                        }
                        .buttonStyle(.plain)
                        .onDrop(
                            of: [.greencordRemoteItem, .fileURL],
                            isTargeted: Binding(
                                get: { dropHoveredCrumbID == entry.id },
                                set: { targeted in
                                    if targeted {
                                        dropHoveredCrumbID = entry.id
                                    } else if dropHoveredCrumbID == entry.id {
                                        dropHoveredCrumbID = nil
                                    }
                                }
                            )
                        ) { providers in
                            handleBreadcrumbDrop(providers: providers, entry: entry)
                        }
                    }
                }
            }

            Spacer()

            if model.isLoadingDirectory {
                ProgressView()
                    .controlSize(.small)
                    .padding(.trailing, 4)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
    }

    private func handleBreadcrumbDrop(providers: [NSItemProvider], entry: BreadcrumbEntry) -> Bool {
        var handled = false
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.greencordRemoteItem.identifier) {
                handled = true
                provider.loadDataRepresentation(forTypeIdentifier: UTType.greencordRemoteItem.identifier) { data, _ in
                    guard let data, let ids = try? JSONDecoder().decode([String].self, from: data) else { return }
                    Task { @MainActor in
                        model.moveItems(withIDs: ids, into: entry.directory, destinationName: entry.name)
                    }
                }
            } else if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                handled = true
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { data, _ in
                    if let urlData = data as? Data, let url = URL(dataRepresentation: urlData, relativeTo: nil) {
                        Task { @MainActor in model.uploadURLs([url], into: entry.directory) }
                    } else if let url = data as? URL {
                        Task { @MainActor in model.uploadURLs([url], into: entry.directory) }
                    }
                }
            }
        }
        return handled
    }

    private var statusBar: some View {
        HStack(spacing: 12) {
            Text("\(model.filteredItems.count) items")
                .font(.caption)
                .foregroundStyle(.secondary)
            if !model.selectedItems.isEmpty {
                Text("• \(model.selectedItems.count) selected (\(ByteCountFormatter.string(fromByteCount: Int64(model.selectedBytes), countStyle: .file)))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if let transport = model.transport, transport.summary.speed.isSlowCable {
                Label("USB 2.0 cable — use a USB 3.x data cable for faster transfers", systemImage: "tortoise.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            if let storage = model.activeStorage {
                Text("\(ByteCountFormatter.string(fromByteCount: Int64(storage.freeSpaceBytes), countStyle: .file)) free")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
    }

    @ViewBuilder
    private var disconnectedView: some View {
        if model.isConnecting {
            VStack(spacing: 14) {
                ProgressView()
                    .controlSize(.large)
                Text("Connecting to your phone…")
                    .font(.title3.weight(.medium))
                Text("Loading files and folders over USB.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                VStack(spacing: 22) {
                    VStack(spacing: 12) {
                        ZStack {
                            Circle()
                                .fill(Color.greencordEmerald.opacity(0.14))
                                .frame(width: 82, height: 82)
                            Image(systemName: "cable.connector")
                                .font(.system(size: 34, weight: .medium))
                                .foregroundStyle(Color.greencordEmerald)
                        }
                        Text(model.isWaitingForFileTransfer ? "Switch USB Mode to File Transfer" : "Connect Your Android Phone")
                            .font(.title.weight(.semibold))
                        Text(model.isWaitingForFileTransfer
                            ? "Your phone is connected, but locked or in No Data Transfer mode. Unlock it and choose File Transfer — Greencord will load your files automatically."
                            : "Plug in your Android phone with a USB-C data cable, unlock the screen, and switch USB mode to File Transfer.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 460)
                    }

                    Button {
                        Task { await model.connect(mode: .mtp) }
                    } label: {
                        Label("Connect", systemImage: "cable.connector")
                            .frame(minWidth: 160)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Color.greencordEmerald)
                    .controlSize(.large)

                    QuickShareCardView(model: model)

                    if let err = model.connectionError {
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                            Text(err)
                                .font(.callout)
                                .textSelection(.enabled)
                            Spacer()
                        }
                        .padding(14)
                        .frame(maxWidth: 560)
                        .adaptiveGlassCard(cornerRadius: 12)
                    }

                    if !model.diagnostics.conflictingProcesses.isEmpty || !model.diagnostics.recommendations.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Label("USB Diagnostics", systemImage: "stethoscope")
                                    .font(.headline)
                                Spacer()
                                Button("Re-check") {
                                    Task { await model.refreshDiagnostics() }
                                }
                                .buttonStyle(.borderless)
                            }
                            ForEach(model.diagnostics.conflictingProcesses) { proc in
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("\(proc.name) (PID \(proc.pid))")
                                        .font(.callout.weight(.medium))
                                    Text(proc.advice)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            ForEach(model.diagnostics.recommendations, id: \.self) { rec in
                                HStack(alignment: .top, spacing: 8) {
                                    Image(systemName: "info.circle")
                                        .foregroundStyle(.secondary)
                                    Text(rec)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        .padding(16)
                        .frame(maxWidth: 560, alignment: .leading)
                        .adaptiveGlassCard(cornerRadius: 14)
                    }
                }
                .padding(40)
                .frame(maxWidth: .infinity)
            }
        }
    }

    @ViewBuilder
    private var bannersOverlay: some View {
        VStack(spacing: 8) {
            if let waiting = model.quickShareOutgoingWaiting {
                HStack(spacing: 12) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Waiting for \(waiting.peerName) to accept • PIN")
                        .font(.callout.weight(.medium))
                    Text(waiting.pinCode)
                        .font(.system(.callout, design: .monospaced).weight(.semibold))
                        .foregroundStyle(Color.greencordEmerald)
                    Button("Cancel") {
                        model.cancelQuickShareOutgoingWaiting()
                    }
                    .controlSize(.small)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .adaptiveGlassCard(cornerRadius: 12)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            if let edit = model.pendingEditSync {
                HStack(spacing: 12) {
                    Image(systemName: "square.and.pencil")
                        .foregroundStyle(Color.greencordEmerald)
                    Text("Save edits to \"\(edit.item.name)\" back to your phone?")
                        .font(.callout.weight(.medium))
                    Button("Save Back") {
                        Task { await model.syncEditedFileBack(item: edit.item, localURL: edit.localURL) }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Color.greencordEmerald)
                    .controlSize(.small)
                    Button("Dismiss") {
                        model.pendingEditSync = nil
                    }
                    .controlSize(.small)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .adaptiveGlassCard(cornerRadius: 12)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            if let toast = model.toast {
                HStack(spacing: 8) {
                    Image(systemName: toast.isError ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                        .foregroundStyle(toast.isError ? .red : Color.greencordEmerald)
                    Text(toast.text)
                        .font(.callout)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .adaptiveGlassCard(cornerRadius: 20)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .padding(.bottom, 34)
        .animation(.spring(duration: 0.28), value: model.toast)
        .animation(.spring(duration: 0.28), value: model.pendingEditSync?.id)
        .animation(.spring(duration: 0.28), value: model.quickShareOutgoingWaiting?.id)
    }

    @ToolbarContentBuilder
    private var toolbarItems: some ToolbarContent {
        ToolbarItemGroup(placement: .automatic) {
            if model.transport != nil {
                Button {
                    Task { await model.quickLookSelected() }
                } label: {
                    Image(systemName: "eye")
                }
                .help("Quick Look (Space)")
                .disabled(model.selectedItems.isEmpty)

                Button {
                    model.showNewFolderSheet = true
                } label: {
                    Image(systemName: "folder.badge.plus")
                }
                .help("New Folder (⌘N)")

                Button {
                    model.chooseFilesToAdd()
                } label: {
                    Image(systemName: "square.and.arrow.down")
                }
                .help("Copy Files from Mac")

                Picker("View", selection: $model.layoutMode) {
                    ForEach(ViewLayoutMode.allCases) { mode in
                        Image(systemName: mode.symbol).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .help("Switch List / Grid view")

                Toggle(isOn: $model.isDualPane) {
                    Image(systemName: "rectangle.split.2x1")
                }
                .help("Toggle Dual-Pane Mac View (⌘D)")

                Button {
                    Task { await model.reloadCurrentDirectory() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .help("Refresh (⌘R)")
            }

            Button {
                model.showTransfersPopover.toggle()
            } label: {
                ZStack {
                    if model.activeTransferCount > 0 {
                        Circle()
                            .stroke(Color.primary.opacity(0.15), lineWidth: 2)
                            .frame(width: 18, height: 18)
                        Circle()
                            .trim(from: 0, to: model.overallTransferProgress)
                            .stroke(Color.greencordEmerald, style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                            .frame(width: 18, height: 18)
                    } else {
                        Image(systemName: "arrow.up.arrow.down.circle")
                    }
                }
            }
            .help("Transfers")
            .popover(isPresented: $model.showTransfersPopover) {
                TransferQueuePopover(model: model)
            }
        }
    }
}

private struct ItemInfoSheet: View {
    let item: RemoteItem
    let path: String
    let onClose: () -> Void

    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .long
        f.timeStyle = .medium
        return f
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: item.sfSymbol)
                    .font(.system(size: 34))
                    .foregroundStyle(item.isDirectory ? Color.greencordEmerald : .secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.name)
                        .font(.headline)
                        .textSelection(.enabled)
                        .lineLimit(2)
                    Text(item.isDirectory ? "Folder" : item.fileExtension.uppercased() + " File")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Divider()

            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 8) {
                GridRow {
                    Text("Location").foregroundStyle(.secondary)
                    Text(path).textSelection(.enabled)
                }
                if !item.isDirectory {
                    GridRow {
                        Text("Size").foregroundStyle(.secondary)
                        Text("\(ByteCountFormatter.string(fromByteCount: Int64(item.size), countStyle: .file)) (\(NumberFormatter.localizedString(from: NSNumber(value: item.size), number: .decimal)) bytes)")
                    }
                    GridRow {
                        Text("Type").foregroundStyle(.secondary)
                        Text(item.mimeType)
                    }
                }
                if let modified = item.modifiedDate {
                    GridRow {
                        Text("Modified").foregroundStyle(.secondary)
                        Text(Self.formatter.string(from: modified))
                    }
                }
            }
            .font(.callout)

            HStack {
                Spacer()
                Button("Close", action: onClose)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 440)
    }
}

private struct FolderQuickLookSheet: View {
    let state: FolderQuickLookState
    let onOpen: () -> Void
    let onClose: () -> Void

    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .long
        f.timeStyle = .short
        return f
    }()

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "folder.fill")
                .font(.system(size: 72))
                .foregroundStyle(Color.greencordEmerald)
                .padding(.top, 6)

            VStack(spacing: 4) {
                Text(state.item.name)
                    .font(.title2.weight(.semibold))
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                Text(state.location)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            if state.isCalculating {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Calculating contents…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            } else if let folders = state.folderCount, let files = state.fileCount {
                VStack(spacing: 4) {
                    Text(contentsSummary(folders: folders, files: files))
                        .font(.callout.weight(.medium))
                    if let bytes = state.totalBytes, files > 0 {
                        Text(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if let modified = state.item.modifiedDate {
                Text("Modified \(Self.formatter.string(from: modified))")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }

            HStack {
                Button("Close", action: onClose)
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("Open Folder", action: onOpen)
                    .buttonStyle(.borderedProminent)
                    .tint(Color.greencordEmerald)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.top, 6)
        }
        .padding(24)
        .frame(width: 360)
    }

    private func contentsSummary(folders: Int, files: Int) -> String {
        if folders == 0 && files == 0 { return "Empty folder" }
        var parts: [String] = []
        if folders > 0 { parts.append("\(folders) \(folders == 1 ? "folder" : "folders")") }
        if files > 0 { parts.append("\(files) \(files == 1 ? "file" : "files")") }
        return parts.joined(separator: ", ")
    }
}
