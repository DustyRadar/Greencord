import AppKit
import Foundation
import PreviewEngine
import QuickShareCore
import ServiceManagement
import SwiftUI
import TransportCore
import UniformTypeIdentifiers

extension UTType {
    static let greencordRemoteItem = UTType(exportedAs: "io.github.greencord.remote-item", conformingTo: .item)
}

enum ViewLayoutMode: String, CaseIterable, Identifiable {
    case list = "List"
    case grid = "Grid"
    var id: String { rawValue }
    var symbol: String { self == .list ? "list.bullet" : "square.grid.2x2" }
}

enum ItemFilterChip: String, CaseIterable, Identifiable {
    case all = "All"
    case photos = "Photos"
    case videos = "Videos"
    case audio = "Audio"
    case docs = "Docs"
    var id: String { rawValue }
}

enum ItemSortField: String, CaseIterable, Identifiable {
    case name = "Name"
    case size = "Size"
    case date = "Date"
    case type = "Type"
    var id: String { rawValue }
}

enum TransferDirection: Sendable {
    case download
    case upload
}

enum TransferStatus: Sendable, Equatable {
    case queued
    case active
    case completed
    case cancelled
    case failed(String)

    var isTerminal: Bool {
        switch self {
        case .completed, .cancelled, .failed: return true
        default: return false
        }
    }
}

struct TransferRecord: Identifiable, Sendable {
    let id = UUID()
    let name: String
    let direction: TransferDirection
    var bytesDone: UInt64
    var bytesTotal: UInt64
    var speedBytesPerSec: Double
    var status: TransferStatus
    var startedAt: Date
    let cancellation: TransferCancellation
    var quickShareID: String? = nil
    var subtitle: String? = nil
    var revealedURL: URL? = nil

    var progress: Double {
        guard bytesTotal > 0 else { return status == .completed ? 1 : 0 }
        return min(1.0, Double(bytesDone) / Double(bytesTotal))
    }

    var etaString: String? {
        guard status == .active, speedBytesPerSec > 100, bytesTotal > bytesDone else { return nil }
        let secs = Double(bytesTotal - bytesDone) / speedBytesPerSec
        if secs < 60 { return "\(Int(secs))s left" }
        return "\(Int(secs / 60))m \(Int(secs) % 60)s left"
    }
}

struct FolderQuickLookState: Identifiable, Sendable {
    let id = UUID()
    let item: RemoteItem
    let location: String
    var folderCount: Int?
    var fileCount: Int?
    var totalBytes: UInt64?
    var isCalculating: Bool
}

struct PendingEditSync: Identifiable, Sendable {
    let id = UUID()
    let item: RemoteItem
    let localURL: URL
}

struct ToastMessage: Identifiable, Equatable {
    let id = UUID()
    let text: String
    let isError: Bool
}

enum ConflictChoice {
    case replace
    case keepBoth
    case skip
}

struct TransferConflictRequest: Identifiable {
    let id = UUID()
    let filename: String
    let destinationLabel: String
    let onResolve: (ConflictChoice, Bool) -> Void
}

@MainActor
@Observable
final class AppModel {
    // Connection & transport
    var transport: (any DeviceTransport)?
    var connectionError: String?
    var isConnecting = false
    var diagnostics: DiagnosticsReport = .empty
    var storages: [StorageVolume] = []
    var activeStorage: StorageVolume?
    var availableADBDevices: [ADBDeviceEntry] = []

    // Browser state
    var breadcrumbs: [BreadcrumbEntry] = []
    var backStack: [[BreadcrumbEntry]] = []
    var forwardStack: [[BreadcrumbEntry]] = []
    var items: [RemoteItem] = []
    var isLoadingDirectory = false
    var selection: Set<String> = []
    var selectionAnchorID: String?
    var searchText = ""
    var activeFilter: ItemFilterChip = .all
    var sortField: ItemSortField = .name
    var sortAscending = true
    var layoutMode: ViewLayoutMode = .list
    var isDualPane = false

    // Navigation concurrency control & instant Back/Forward cache
    private var navigationToken: UInt64 = 0
    private var navigationTask: Task<Void, Never>?
    private var activeListCancel: TransferCancellation?
    private var directoryCache: [DirectoryRef: [RemoteItem]] = [:]
    var scrollOffsetByDirectory: [DirectoryRef: CGFloat] = [:]

    // Throttled single-flight thumbnail queue (never floods USB pipe)
    var thumbnails: [String: NSImage] = [:]
    private var pendingThumbnailQueue: [RemoteItem] = []
    private var queuedThumbnailIDs: Set<String> = []
    private var thumbnailTask: Task<Void, Never>?

    // Transfers & queues
    var transfers: [TransferRecord] = []
    var showTransfersPopover = false
    var conflictRequest: TransferConflictRequest?
    private var rememberedConflictChoice: ConflictChoice?

    // Preview, streaming, edit-sync
    let previewCache = PreviewCache()
    let rangeServer = RangeStreamServer()
    private var editWatcher: EditSyncWatcher?
    var unsupportedMediaRequest: UnsupportedMediaSheet?
    var folderQuickLook: FolderQuickLookState?
    var pendingEditSync: PendingEditSync?
    var infoTarget: RemoteItem?
    var cacheSizeBytes: UInt64 = 0

    // Quick Share (Wi-Fi LAN)
    let quickShareService: QuickShareService
    var quickShareEnabled: Bool = true
    var quickShareSaveFolder: URL = QuickShareService.defaultDownloadsDirectory()
    var quickShareDeviceName: String = Host.current().localizedName ?? "Mac"
    var quickShareReady: Bool = false
    var quickShareError: String?
    var quickSharePeers: [QuickSharePeer] = []
    var quickShareIncomingRequest: QuickShareIncomingRequest?
    var quickShareOutgoingWaiting: (id: String, peerName: String, pinCode: String)?
    var quickSharePendingFiles: [URL] = []
    var showQuickSharePeerPicker = false
    var quickShareRenameTarget: QuickSharePeer?
    var quickShareRenameText = ""
    var launchAtLogin: Bool = false
    var launchAtLoginError: String?
    var onOpenMainWindow: (() -> Void)?
    private var quickShareTransferMap: [String: UUID] = [:]
    private let prefsDefaults = UserDefaults(suiteName: "io.github.greencord.app")

    // Preferences
    var preferredEngine: TransportMode = .mtp
    var autoSyncEdits = false
    var showMenuBarExtra = true
    var cacheLimitGB: Double = 2.0 {
        didSet {
            Task { await previewCache.setMaxBytes(UInt64(cacheLimitGB * 1024 * 1024 * 1024)) }
        }
    }

    // Dialogs & feedback
    var toast: ToastMessage?
    var showNewFolderSheet = false
    var newFolderName = ""
    var renameTarget: RemoteItem?
    var renameText = ""
    var deleteTargets: [RemoteItem] = []
    var showDeleteConfirm = false
    var macCurrentURL: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")

    private var toastTask: Task<Void, Never>?
    private var autoConnectTask: Task<Void, Never>?
    private var isBackgroundChecking = false
    private var userManuallyDisconnected = false
    private var keyMonitor: Any?
    private var scrollSwipeMonitor: Any?
    private var dragMonitor: Any?
    private var swipeAccumX: CGFloat = 0
    private var swipeTriggered = false
    var isWaitingForFileTransfer = false

    // Real AppKit NSFilePromiseProvider drag tracking (zero NSViewRepresentable crash risk)
    var hoveredItem: RemoteItem?
    private var dragStartPoint: NSPoint?
    private var dragStartItem: RemoteItem?
    @ObservationIgnored private nonisolated(unsafe) var dragStartEvent: NSEvent?

    init() {
        let defaults = UserDefaults(suiteName: "io.github.greencord.app")
        let savedEnabled = defaults?.object(forKey: "quickShareEnabled") as? Bool ?? true
        let savedFolderPath = defaults?.string(forKey: "quickShareSaveFolder")
        let savedFolder = savedFolderPath.map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? QuickShareService.defaultDownloadsDirectory()
        let savedDeviceName = defaults?.string(forKey: "quickShareDeviceName")
        let resolvedName = (savedDeviceName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? savedDeviceName!
            : (Host.current().localizedName ?? "Mac")
        self.quickShareEnabled = savedEnabled
        self.quickShareSaveFolder = savedFolder
        self.quickShareDeviceName = resolvedName
        self.quickShareService = QuickShareService(deviceName: resolvedName, saveDirectory: savedFolder)
        if Bundle.main.bundleURL.pathExtension == "app" {
            self.launchAtLogin = (SMAppService.mainApp.status == .enabled)
        }

        editWatcher = EditSyncWatcher { [weak self] item, url in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.autoSyncEdits {
                    await self.syncEditedFileBack(item: item, localURL: url)
                } else {
                    self.pendingEditSync = PendingEditSync(item: item, localURL: url)
                }
            }
        }
        configureQuickShareCallbacks()
        let learned = defaults?.dictionary(forKey: "quickShareLearnedPeerNames") as? [String: String] ?? [:]
        let custom = defaults?.dictionary(forKey: "quickShareCustomPeerNames") as? [String: String] ?? [:]
        quickShareService.loadKnownPeerNames(learned: learned, custom: custom)
        if savedEnabled {
            quickShareService.start()
        }
        installSpaceKeyMonitor()
        installTrackpadSwipeMonitor()
        installFilePromiseDragMonitor()
        startAutoConnectMonitor()
        Task {
            await refreshDiagnostics()
            await refreshCacheSize()
        }
    }

    /// Intercepts `Space`, `Escape`, and `↑`/`↓` arrow keys at the AppKit event level.
    private func installSpaceKeyMonitor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
            let isSpace = (event.keyCode == 49) && mods.isEmpty
            let isEscape = (event.keyCode == 53) && mods.isEmpty
            let isDown = (event.keyCode == 125) && mods.isEmpty
            let isUp = (event.keyCode == 126) && mods.isEmpty
            guard isSpace || isEscape || isDown || isUp else { return event }
            let window = event.window
            let isTyping = (window?.firstResponder is NSTextView) || (window?.firstResponder is NSTextField)
            let isSheetWindow = (window?.isSheet == true)
            let isSettings = (window?.title == "Greencord Settings")
            guard !isTyping, !isSettings else { return event }
            let consume: Bool = MainActor.assumeIsolated {
                if self.folderQuickLook != nil && (isSpace || isEscape) {
                    self.folderQuickLook = nil
                    return true
                }
                if isSheetWindow {
                    return false
                }
                if isDown || isUp {
                    guard self.transport != nil, !self.filteredItems.isEmpty else { return false }
                    let list = self.filteredItems
                    if let curID = self.selectedItems.first?.id,
                       let idx = list.firstIndex(where: { $0.id == curID }) {
                        let nextIdx = isDown ? min(list.count - 1, idx + 1) : max(0, idx - 1)
                        self.selection = [list[nextIdx].id]
                    } else if let first = list.first {
                        self.selection = [first.id]
                    }
                    return true
                }
                if NativeMediaWindowController.shared.isVisible {
                    NativeMediaWindowController.shared.close()
                    return true
                }
                if isEscape {
                    if QuickLookCoordinator.shared.isVisible {
                        QuickLookCoordinator.shared.close()
                        return true
                    }
                    return false
                }
                if QuickLookCoordinator.shared.isVisible {
                    QuickLookCoordinator.shared.close()
                    return true
                }
                guard self.transport != nil, !self.selectedItems.isEmpty else {
                    return false
                }
                Task { @MainActor in
                    await self.quickLookSelected()
                }
                return true
            }
            return consume ? nil : event
        }
    }

    /// Safari-style two-finger horizontal trackpad swipe for Back / Forward folder navigation.
    private func installTrackpadSwipeMonitor() {
        scrollSwipeMonitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .swipe]) { [weak self] event in
            guard let self else { return event }
            if event.type == .swipe {
                let dx = event.deltaX
                if dx != 0 {
                    MainActor.assumeIsolated {
                        guard self.transport != nil else { return }
                        if dx > 0 {
                            Task { await self.goBack() }
                        } else {
                            Task { await self.goForward() }
                        }
                    }
                }
                return event
            }

            guard event.hasPreciseScrollingDeltas else { return event }
            let dx = event.scrollingDeltaX
            let dy = event.scrollingDeltaY
            let phase = event.phase
            let isSheet = (event.window?.isSheet == true) || (event.window?.title == "Greencord Settings")
            guard !isSheet else { return event }

            let shouldConsume: Bool = MainActor.assumeIsolated {
                guard self.transport != nil else { return false }
                if phase == .began {
                    self.swipeAccumX = 0
                    self.swipeTriggered = false
                }
                if phase == .ended || phase == .cancelled {
                    self.swipeAccumX = 0
                    self.swipeTriggered = false
                    return false
                }
                // Only engage when gesture is clearly horizontal (never interfere with vertical scrolling).
                if !self.swipeTriggered && abs(dx) > abs(dy) * 1.5 {
                    self.swipeAccumX += dx
                    let threshold: CGFloat = 55
                    if self.swipeAccumX > threshold && !self.backStack.isEmpty {
                        self.swipeTriggered = true
                        Task { await self.goBack() }
                        return true
                    } else if self.swipeAccumX < -threshold && !self.forwardStack.isEmpty {
                        self.swipeTriggered = true
                        Task { await self.goForward() }
                        return true
                    }
                }
                return false
            }
            return shouldConsume ? nil : event
        }
    }

    // MARK: - Computed

    var currentDirectory: DirectoryRef? {
        breadcrumbs.last?.directory
    }

    var currentPathDisplay: String {
        breadcrumbs.map(\.name).joined(separator: " / ")
    }

    var hasAuthorizedADBDevice: Bool {
        availableADBDevices.contains(where: \.isAuthorized)
    }

    var filteredItems: [RemoteItem] {
        let query = searchText.trimmingCharacters(in: .whitespaces).lowercased()
        let filtered = items.filter { item in
            if !query.isEmpty && !item.name.lowercased().contains(query) {
                return false
            }
            switch activeFilter {
            case .all: return true
            case .photos: return item.isDirectory || item.isImage
            case .videos: return item.isDirectory || item.isVideo
            case .audio: return item.isDirectory || item.isAudio
            case .docs: return item.isDirectory || item.isDocument
            }
        }
        return filtered.sorted { a, b in
            if a.isDirectory != b.isDirectory { return a.isDirectory }
            let ordered: ComparisonResult
            switch sortField {
            case .name:
                ordered = a.name.localizedCaseInsensitiveCompare(b.name)
            case .size:
                ordered = a.size == b.size ? .orderedSame : (a.size < b.size ? .orderedAscending : .orderedDescending)
            case .date:
                let da = a.modifiedAt ?? 0
                let db = b.modifiedAt ?? 0
                ordered = da == db ? .orderedSame : (da < db ? .orderedAscending : .orderedDescending)
            case .type:
                ordered = a.fileExtension.localizedCaseInsensitiveCompare(b.fileExtension)
            }
            return sortAscending ? ordered == .orderedAscending : ordered == .orderedDescending
        }
    }

    var selectedItems: [RemoteItem] {
        filteredItems.filter { selection.contains($0.id) }
    }

    var selectedBytes: UInt64 {
        selectedItems.reduce(0) { $0 + $1.size }
    }

    var activeTransferCount: Int {
        transfers.filter { $0.status == .active || $0.status == .queued }.count
    }

    var overallTransferProgress: Double {
        let active = transfers.filter { $0.status == .active || $0.status == .queued }
        guard !active.isEmpty else { return 0 }
        let total = active.reduce(UInt64(0)) { $0 + $1.bytesTotal }
        let done = active.reduce(UInt64(0)) { $0 + $1.bytesDone }
        guard total > 0 else { return 0 }
        return min(1.0, Double(done) / Double(total))
    }

    // MARK: - Discovery & Connection

    func refreshDiagnostics() async {
        let report = await Task.detached(priority: .utility) {
            RustMTPEngine.diagnose()
        }.value
        diagnostics = report
        availableADBDevices = await ADBLocator.listDevices()
    }

    /// Silently monitors USB both ways:
    /// - When disconnected: polls for the phone switching to "File Transfer" and loads automatically.
    /// - When connected over MTP: checks health when idle so switching to "No data transfer" or unplugging
    ///   immediately clears stale files and closes Greencord (re-arming the watcher for reconnect).
    private func startAutoConnectMonitor() {
        autoConnectTask?.cancel()
        autoConnectTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(1500))
                guard !Task.isCancelled, let self else { break }
                if self.isConnecting || self.isBackgroundChecking {
                    continue
                }
                if let activeTransport = self.transport {
                    guard activeTransport.mode == .mtp else { continue }
                    guard !self.isLoadingDirectory,
                          self.activeTransferCount == 0,
                          self.renameTarget == nil,
                          !self.showNewFolderSheet,
                          !self.showDeleteConfirm,
                          self.conflictRequest == nil,
                          self.quickShareIncomingRequest == nil,
                          self.quickShareOutgoingWaiting == nil,
                          !NativeMediaWindowController.shared.isVisible else {
                        continue
                    }
                    await self.verifyActiveMTPConnection(activeTransport)
                    continue
                }
                guard self.preferredEngine == .mtp else { continue }
                let report = await Task.detached(priority: .utility) {
                    RustMTPEngine.diagnose()
                }.value
                let hasMTP = report.devices.contains(where: \.isMtpCandidate)
                if hasMTP {
                    if !self.userManuallyDisconnected {
                        await self.connect(mode: .mtp, silent: true)
                    }
                } else {
                    self.userManuallyDisconnected = false
                    if self.isWaitingForFileTransfer {
                        self.isWaitingForFileTransfer = false
                        self.connectionError = nil
                    }
                }
                self.diagnostics = report
            }
        }
    }

    private func verifyActiveMTPConnection(_ activeTransport: any DeviceTransport) async {
        let state = await probeActiveStorageState(activeTransport)
        guard let stillActive = state else { return }

        // Confirm once after a short delay to avoid closing on a brief USB glitch.
        try? await Task.sleep(for: .milliseconds(400))
        guard !Task.isCancelled,
              self.transport != nil,
              !self.isConnecting,
              !self.isLoadingDirectory,
              self.activeTransferCount == 0 else {
            return
        }
        guard let confirmed = await probeActiveStorageState(activeTransport) else { return }
        await handleDeviceLeftFileTransfer(stillConnected: confirmed || stillActive)
    }

    /// Returns `nil` when healthy or inconclusive (transient error), `true` when USB is still present
    /// with 0 usable storages ("No data transfer"/locked), and `false` when disconnected/unplugged.
    private func probeActiveStorageState(_ activeTransport: any DeviceTransport) async -> Bool? {
        do {
            let fetched = try await activeTransport.listStorages()
            let hasUsable = fetched.contains(where: { $0.maxCapacity > 0 })
            return hasUsable ? nil : true
        } catch TransportError.disconnected, TransportError.notFound {
            let report = await Task.detached(priority: .utility) {
                RustMTPEngine.diagnose()
            }.value
            return report.devices.contains(where: \.isMtpCandidate)
        } catch {
            return nil
        }
    }

    private func handleDeviceLeftFileTransfer(stillConnected: Bool) async {
        guard transport != nil else { return }
        await disconnect()
        isWaitingForFileTransfer = stillConnected
        connectionError = stillConnected
            ? "Unlock your phone and select \"File Transfer\" in the USB notification. Files will load automatically."
            : nil

        let settingsVisible = NSApp.windows.contains { $0.title == "Greencord Settings" && $0.isVisible }
        guard AutoOpenAgentManager.shared.isEnabled,
              activeTransferCount == 0,
              quickShareIncomingRequest == nil,
              quickShareOutgoingWaiting == nil,
              !settingsVisible,
              !showDeleteConfirm,
              conflictRequest == nil else {
            return
        }

        // Keep Greencord running silently in the Menu Bar (hidden from the Dock) while Quick Share
        // is enabled so incoming phone-to-Mac shares still wake the window automatically.
        if shouldRunInMenuBarOnly {
            for window in NSApp.windows where window.canBecomeMain && window.title != "Greencord Settings" {
                window.orderOut(nil)
            }
            if !settingsVisible && !NativeMediaWindowController.shared.isVisible {
                NSApp.setActivationPolicy(.accessory)
            }
            return
        }

        // If the phone is still plugged in (switched back to No data transfer) and Greencord is
        // exiting, wait for File Transfer on demand and exit immediately on unplug or reopen.
        if stillConnected, let watcherURL = AutoOpenAgentManager.shared.watcherExecutableURL() {
            let proc = Process()
            proc.executableURL = watcherURL
            proc.arguments = ["--wait-mtp"]
            proc.standardInput = FileHandle.nullDevice
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            try? proc.run()
        }
        NSApp.terminate(nil)
    }

    func connect(mode: TransportMode? = nil, silent: Bool = false) async {
        let targetMode = mode ?? preferredEngine
        if isConnecting || isBackgroundChecking { return }
        if silent && userManuallyDisconnected { return }
        if silent {
            isBackgroundChecking = true
        } else {
            userManuallyDisconnected = false
            isConnecting = true
            connectionError = nil
        }
        defer {
            if silent {
                isBackgroundChecking = false
            } else {
                isConnecting = false
            }
        }

        if targetMode == .adb {
            availableADBDevices = await ADBLocator.listDevices()
            guard let dev = availableADBDevices.first else {
                if !silent {
                    showToast("No ADB device found. Enable Developer Options → USB Debugging on your phone first.", isError: true)
                }
                return
            }
            guard dev.isAuthorized else {
                if !silent {
                    showToast("Unlock your phone and approve the USB Debugging prompt to use ADB.", isError: true)
                }
                return
            }
        }

        if !silent {
            await disconnect()
        }

        do {
            let newTransport: any DeviceTransport
            switch targetMode {
            case .mtp:
                var lastError: Error?
                var connected: RustMTPTransport?
                // Retry briefly if greencord-watcher is still closing its storage probe session.
                let maxAttempts = silent ? 1 : 4
                for attempt in 0..<maxAttempts {
                    do {
                        connected = try await RustMTPTransport.connect()
                        break
                    } catch TransportError.interfaceBusy {
                        lastError = TransportError.interfaceBusy("USB interface busy")
                        if attempt + 1 < maxAttempts {
                            try? await Task.sleep(for: .milliseconds(150))
                        }
                    }
                }
                guard let mtp = connected else {
                    throw lastError ?? TransportError.notFound
                }
                newTransport = mtp
            case .adb:
                newTransport = try await ADBTransport.connectFirstAuthorized()
            }

            let fetchedStorages = try await newTransport.listStorages()
            let usableStorages = fetchedStorages.filter { $0.maxCapacity > 0 }
            guard let firstStorage = usableStorages.first else {
                // Phone exposed MTP while locked or in "No data transfer" mode — don't show a blank folder!
                await newTransport.disconnect()
                isWaitingForFileTransfer = true
                connectionError = "Unlock your phone and select \"File Transfer\" in the USB notification. Files will load automatically."
                return
            }

            // Guard against Disconnect Safely being clicked while connect() was in flight.
            if silent && userManuallyDisconnected {
                await newTransport.disconnect()
                return
            }
            // If a prior session was active somehow, close it cleanly first.
            let wasDisconnected = (transport == nil)
            if let old = transport {
                await old.disconnect()
            }
            let rootDir: DirectoryRef = newTransport.mode == .mtp
                ? .mtp(storageId: firstStorage.storageId, handle: 0xFFFF_FFFF)
                : .path("/sdcard")
            // Set loading state, breadcrumbs, and transport together so "Folder is Empty" never flashes.
            isWaitingForFileTransfer = false
            connectionError = nil
            items = []
            isLoadingDirectory = true
            breadcrumbs = [BreadcrumbEntry(id: "root", name: firstStorage.displayName, directory: rootDir)]
            backStack = []
            forwardStack = []
            storages = usableStorages
            activeStorage = firstStorage
            transport = newTransport
            if wasDisconnected && silent {
                showMainWindow()
            }
            await reloadCurrentDirectory()
            showToast("Connected to \(newTransport.summary.name)")

            // Probe ADB availability in the background so cold ADB startup never blocks initial file loading.
            Task { [weak self] in
                let devices = await ADBLocator.listDevices()
                await MainActor.run {
                    self?.availableADBDevices = devices
                }
            }
        } catch {
            if !silent {
                connectionError = error.localizedDescription
                await refreshDiagnostics()
            }
        }
    }

    func disconnect(userInitiated: Bool = false) async {
        if userInitiated {
            userManuallyDisconnected = true
            isWaitingForFileTransfer = false
            connectionError = nil
        }
        cancelInFlightNavigation()
        editWatcher?.stopAll()
        NativeMediaWindowController.shared.close()
        await rangeServer.unregisterAll()
        QuickLookCoordinator.shared.close()
        if let old = transport {
            await old.disconnect()
        }
        transport = nil
        storages = []
        activeStorage = nil
        breadcrumbs = []
        backStack = []
        forwardStack = []
        items = []
        selection = []
        directoryCache = [:]
        scrollOffsetByDirectory = [:]
        thumbnails = [:]
        pendingThumbnailQueue = []
        queuedThumbnailIDs = []
        isLoadingDirectory = false
        if userInitiated {
            showToast("Disconnected safely")
        }
    }

    func switchTransportMode(to mode: TransportMode) async {
        guard transport?.mode != mode else { return }
        if mode == .adb {
            availableADBDevices = await ADBLocator.listDevices()
            guard hasAuthorizedADBDevice else {
                showToast("Enable Developer Options → USB Debugging on your phone to switch to ADB.", isError: true)
                return
            }
        }
        preferredEngine = mode
        await connect(mode: mode)
    }

    // MARK: - Navigation (Token-guarded, Cancellable, Cached)

    private func cancelInFlightNavigation() {
        activeListCancel?.cancel()
        activeListCancel = nil
        navigationTask?.cancel()
        navigationTask = nil
        thumbnailTask?.cancel()
        thumbnailTask = nil
        pendingThumbnailQueue.removeAll()
        queuedThumbnailIDs.removeAll()
    }

    private func navigate(to targetCrumbs: [BreadcrumbEntry], historyMode: HistoryMode, forceRefresh: Bool = false) {
        guard let targetDir = targetCrumbs.last?.directory, let transport else { return }

        if !forceRefresh && targetCrumbs == breadcrumbs {
            return
        }

        cancelInFlightNavigation()
        navigationToken &+= 1
        let token = navigationToken

        switch historyMode {
        case .push:
            if !breadcrumbs.isEmpty { backStack.append(breadcrumbs) }
            forwardStack = []
            // Freshly entered subfolders always start at the top (matches Finder).
            scrollOffsetByDirectory.removeValue(forKey: targetDir)
        case .back:
            forwardStack.append(breadcrumbs)
        case .forward:
            backStack.append(breadcrumbs)
        case .replace:
            break
        }
        breadcrumbs = targetCrumbs
        selection = []
        selectionAnchorID = nil
        hoveredItem = nil

        if !forceRefresh, let cached = directoryCache[targetDir] {
            items = cached
            isLoadingDirectory = false
            enqueueVisibleThumbnails(for: cached, token: token)
            return
        }

        // Only clear the visible list when navigating to a different folder; keep rows intact on refresh.
        if !forceRefresh {
            items = []
        }
        isLoadingDirectory = true
        let cancel = TransferCancellation()
        activeListCancel = cancel

        navigationTask = Task { [weak self] in
            do {
                let fetched = try await transport.listDirectory(targetDir, cancellation: cancel)
                await MainActor.run {
                    guard let self, self.navigationToken == token, !Task.isCancelled else { return }
                    self.activeListCancel = nil
                    self.directoryCache[targetDir] = fetched
                    self.items = fetched
                    self.isLoadingDirectory = false
                    self.enqueueVisibleThumbnails(for: fetched, token: token)
                }
            } catch TransportError.cancelled {
                await MainActor.run {
                    guard let self, self.navigationToken == token else { return }
                    self.activeListCancel = nil
                    self.isLoadingDirectory = false
                }
            } catch TransportError.disconnected {
                await MainActor.run {
                    guard let self, self.navigationToken == token else { return }
                    self.activeListCancel = nil
                    self.isLoadingDirectory = false
                    Task {
                        let report = await Task.detached(priority: .utility) {
                            RustMTPEngine.diagnose()
                        }.value
                        let stillPresent = report.devices.contains(where: \.isMtpCandidate)
                        await self.handleDeviceLeftFileTransfer(stillConnected: stillPresent)
                    }
                }
            } catch {
                await MainActor.run {
                    guard let self, self.navigationToken == token else { return }
                    self.activeListCancel = nil
                    self.isLoadingDirectory = false
                    self.showToast(error.localizedDescription, isError: true)
                }
            }
        }
    }

    private enum HistoryMode {
        case push, back, forward, replace
    }

    func reloadCurrentDirectory() async {
        guard !breadcrumbs.isEmpty else { return }
        navigate(to: breadcrumbs, historyMode: .replace, forceRefresh: true)
    }

    func openItem(_ item: RemoteItem) async {
        if item.isDirectory {
            guard let storage = activeStorage else { return }
            let target: DirectoryRef = transport?.mode == .mtp
                ? .mtp(storageId: storage.storageId, handle: item.objectHandle)
                : .path(item.remotePath ?? "/sdcard/\(item.name)")
            var next = breadcrumbs
            next.append(BreadcrumbEntry(id: item.id, name: item.name, directory: target))
            navigate(to: next, historyMode: .push)
        } else {
            await openFile(item)
        }
    }

    func handleItemClick(_ item: RemoteItem, modifiers: NSEvent.ModifierFlags, clickCount: Int) {
        let list = filteredItems
        if modifiers.contains(.shift),
           let clickedIdx = list.firstIndex(where: { $0.id == item.id }) {
            let anchorID = selectionAnchorID ?? selection.first ?? item.id
            let anchorIdx = list.firstIndex(where: { $0.id == anchorID }) ?? clickedIdx
            let range = min(anchorIdx, clickedIdx)...max(anchorIdx, clickedIdx)
            let rangeIDs = Set(list[range].map(\.id))
            if modifiers.contains(.command) {
                selection.formUnion(rangeIDs)
            } else {
                selection = rangeIDs
            }
            if selectionAnchorID == nil {
                selectionAnchorID = anchorID
            }
        } else if modifiers.contains(.command) {
            if selection.contains(item.id) {
                selection.remove(item.id)
            } else {
                selection.insert(item.id)
            }
            selectionAnchorID = item.id
        } else {
            selection = [item.id]
            selectionAnchorID = item.id
        }

        if clickCount >= 2 {
            Task { await openItem(item) }
        }
    }

    func navigateToBreadcrumb(_ entry: BreadcrumbEntry) async {
        guard let idx = breadcrumbs.firstIndex(of: entry) else { return }
        let next = Array(breadcrumbs.prefix(idx + 1))
        navigate(to: next, historyMode: .push)
    }

    func goBack() async {
        guard let prev = backStack.popLast() else { return }
        navigate(to: prev, historyMode: .back)
    }

    func goForward() async {
        guard let next = forwardStack.popLast() else { return }
        navigate(to: next, historyMode: .forward)
    }

    // MARK: - Throttled Thumbnails

    private func enqueueVisibleThumbnails(for list: [RemoteItem], token: UInt64) {
        let candidates = list.filter { ($0.isImage || $0.isVideo) && thumbnails[$0.id] == nil }.prefix(60)
        for item in candidates where !queuedThumbnailIDs.contains(item.id) {
            queuedThumbnailIDs.insert(item.id)
            pendingThumbnailQueue.append(item)
        }
        startThumbnailDrainIfNeeded(token: token)
    }

    func loadThumbnailIfNeeded(for item: RemoteItem) {
        guard item.isImage || item.isVideo, !isLoadingDirectory else { return }
        guard thumbnails[item.id] == nil, !queuedThumbnailIDs.contains(item.id) else { return }
        queuedThumbnailIDs.insert(item.id)
        pendingThumbnailQueue.append(item)
        startThumbnailDrainIfNeeded(token: navigationToken)
    }

    private func startThumbnailDrainIfNeeded(token: UInt64) {
        guard thumbnailTask == nil, !pendingThumbnailQueue.isEmpty, let transport else { return }
        thumbnailTask = Task { [weak self] in
            while let self {
                let nextItem: RemoteItem? = await MainActor.run {
                    guard !Task.isCancelled, self.navigationToken == token, !self.isLoadingDirectory else {
                        return nil
                    }
                    guard !self.pendingThumbnailQueue.isEmpty else { return nil }
                    return self.pendingThumbnailQueue.removeFirst()
                }
                guard let item = nextItem else { break }
                if let data = try? await transport.fetchThumbnail(for: item),
                   let img = NSImage(data: data) {
                    await MainActor.run {
                        if self.navigationToken == token {
                            self.thumbnails[item.id] = img
                        }
                    }
                }
                await Task.yield()
            }
            await MainActor.run { [weak self] in
                if self?.navigationToken == token {
                    self?.thumbnailTask = nil
                }
            }
        }
    }

    // MARK: - Open, Quick Look & Edit-Back

    func quickLookSelected() async {
        guard let first = selectedItems.first else { return }
        if folderQuickLook != nil {
            folderQuickLook = nil
            return
        }
        if NativeMediaWindowController.shared.isVisible {
            NativeMediaWindowController.shared.close()
            return
        }
        if QuickLookCoordinator.shared.isVisible {
            QuickLookCoordinator.shared.close()
            return
        }
        if first.isDirectory {
            await quickLookFolder(first)
            return
        }
        if first.isVideo || MediaFormatSupport.requiresExternalPlayer(first) {
            await openVideo(first)
            return
        }
        guard let url = await ensurePreviewCached(first) else { return }
        QuickLookCoordinator.shared.show(urls: [url])
    }

    private func quickLookFolder(_ folder: RemoteItem) async {
        guard let transport, let storage = activeStorage else { return }
        let target: DirectoryRef = transport.mode == .mtp
            ? .mtp(storageId: storage.storageId, handle: folder.objectHandle)
            : .path(folder.remotePath ?? "/sdcard/\(folder.name)")

        if let cached = directoryCache[target] {
            let folders = cached.filter(\.isDirectory).count
            let files = cached.count - folders
            let bytes = cached.filter { !$0.isDirectory }.reduce(UInt64(0)) { $0 + $1.size }
            folderQuickLook = FolderQuickLookState(
                item: folder,
                location: currentPathDisplay,
                folderCount: folders,
                fileCount: files,
                totalBytes: bytes,
                isCalculating: false
            )
            return
        }

        let state = FolderQuickLookState(
            item: folder,
            location: currentPathDisplay,
            folderCount: nil,
            fileCount: nil,
            totalBytes: nil,
            isCalculating: true
        )
        folderQuickLook = state
        let stateID = state.id

        if let fetched = try? await transport.listDirectory(target) {
            directoryCache[target] = fetched
            guard folderQuickLook?.id == stateID else { return }
            let folders = fetched.filter(\.isDirectory).count
            let files = fetched.count - folders
            let bytes = fetched.filter { !$0.isDirectory }.reduce(UInt64(0)) { $0 + $1.size }
            folderQuickLook = FolderQuickLookState(
                item: folder,
                location: currentPathDisplay,
                folderCount: folders,
                fileCount: files,
                totalBytes: bytes,
                isCalculating: false
            )
        } else if folderQuickLook?.id == stateID {
            folderQuickLook?.isCalculating = false
        }
    }

    func openFile(_ item: RemoteItem) async {
        if item.isVideo || MediaFormatSupport.requiresExternalPlayer(item) {
            await openVideo(item)
            return
        }
        guard let url = await ensurePreviewCached(item) else { return }
        editWatcher?.watch(item: item, at: url)
        NSWorkspace.shared.open(url)
    }

    private func openVideo(_ item: RemoteItem) async {
        guard let transport else { return }

        thumbnailTask?.cancel()
        thumbnailTask = nil

        if MediaFormatSupport.requiresExternalPlayer(item) {
            var streamURL: URL?
            if transport.summary.supportsPartial64 {
                streamURL = try? await rangeServer.register(item: item, transport: transport)
            }
            if let player = MediaFormatSupport.detectExternalStreamingPlayer(), let streamURL {
                openURL(streamURL, inApp: player.appURL)
                return
            }
            unsupportedMediaRequest = UnsupportedMediaSheet(item: item, streamURL: streamURL)
            return
        }

        // For smaller clips (<= 40 MB), cache locally first for instant reliable playback & scrubbing.
        if item.size <= 40 * 1024 * 1024 || !transport.summary.supportsPartial64 {
            if let localURL = await ensurePreviewCached(item) {
                NativeMediaWindowController.shared.play(item: item, url: localURL, isStreamed: false)
            }
            return
        }

        // Larger videos stream via the loopback HTTP range server with automatic cache fallback on error.
        do {
            let url = try await rangeServer.register(item: item, transport: transport)
            NativeMediaWindowController.shared.play(item: item, url: url, isStreamed: true) { [weak self] in
                guard let self else { return }
                Task { @MainActor in
                    if let localURL = await self.ensurePreviewCached(item) {
                        NativeMediaWindowController.shared.play(item: item, url: localURL, isStreamed: false)
                    }
                }
            }
        } catch {
            if let localURL = await ensurePreviewCached(item) {
                NativeMediaWindowController.shared.play(item: item, url: localURL, isStreamed: false)
            }
        }
    }

    func openURL(_ url: URL, inApp appURL: URL) {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: config)
    }

    func ensurePreviewCached(_ item: RemoteItem) async -> URL? {
        guard let transport else { return nil }
        let serial = transport.summary.serial
        if let hit = await previewCache.existingCachedFile(for: item, deviceSerial: serial) {
            return hit
        }
        let dest = await previewCache.localURL(for: item, deviceSerial: serial)
        do {
            try await transport.download(item: item, to: dest, cancellation: TransferCancellation()) { _, _ in }
            await previewCache.registerCachedFile(at: dest, for: item, deviceSerial: serial)
            await refreshCacheSize()
            return dest
        } catch {
            showToast("Could not open file: \(error.localizedDescription)", isError: true)
            return nil
        }
    }

    func syncEditedFileBack(item: RemoteItem, localURL: URL) async {
        guard let transport else { return }
        do {
            try await transport.replaceContents(of: item, with: localURL)
            pendingEditSync = nil
            showToast("Saved changes back to \(item.name)")
            await reloadCurrentDirectory()
        } catch {
            showToast("Failed to save back: \(error.localizedDescription)", isError: true)
        }
    }

    func refreshCacheSize() async {
        cacheSizeBytes = await previewCache.totalSizeBytes()
    }

    func clearPreviewCache() async {
        await previewCache.clearAll()
        await refreshCacheSize()
        showToast("Preview cache cleared")
    }

    /// Starts a true AppKit `NSFilePromiseProvider` drag session when dragging a row or grid tile.
    /// Avoids SwiftUI `.onDrag()` truncating or timing out multi-GB files dragged to Desktop/Finder.
    private func installFilePromiseDragMonitor() {
        dragMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]) { [weak self] event in
            guard let self else { return event }
            let isSheet = (event.window?.isSheet == true) || (event.window?.title == "Greencord Settings")
            guard !isSheet else { return event }
            let type = event.type
            let loc = event.locationInWindow

            if type == .leftMouseDown {
                let hasItem: Bool = MainActor.assumeIsolated {
                    self.dragStartItem = self.hoveredItem
                    self.dragStartPoint = loc
                    return self.hoveredItem != nil
                }
                self.dragStartEvent = hasItem ? event : nil
                return event
            }

            if type == .leftMouseUp {
                self.dragStartEvent = nil
                MainActor.assumeIsolated {
                    self.dragStartItem = nil
                    self.dragStartPoint = nil
                }
                return event
            }

            // .leftMouseDragged
            let itemsToDrag: [RemoteItem]? = MainActor.assumeIsolated {
                guard let startItem = self.dragStartItem,
                      let startPt = self.dragStartPoint,
                      self.dragStartEvent != nil,
                      self.transport != nil else {
                    return nil
                }
                let dist = hypot(loc.x - startPt.x, loc.y - startPt.y)
                guard dist > 6 else { return nil }
                self.dragStartItem = nil
                self.dragStartPoint = nil

                if self.selection.contains(startItem.id) {
                    return self.selectedItems
                } else {
                    self.selection = [startItem.id]
                    return [startItem]
                }
            }

            if let itemsToDrag, let downEvent = self.dragStartEvent {
                self.dragStartEvent = nil
                FilePromiseDragCoordinator.shared.beginDrag(items: itemsToDrag, event: downEvent, model: self)
                return nil
            }
            return event
        }
    }

    /// Streams a promised file straight to Finder's target URL with live progress in Transfers popover.
    func downloadPromisedFile(item: RemoteItem, to destinationURL: URL) async throws {
        guard let transport else { throw TransportError.disconnected }
        showTransfersPopover = true
        let cancel = TransferCancellation()
        let record = TransferRecord(
            name: item.name,
            direction: .download,
            bytesDone: 0,
            bytesTotal: item.size,
            speedBytesPerSec: 0,
            status: .active,
            startedAt: Date(),
            cancellation: cancel
        )
        transfers.insert(record, at: 0)
        let id = record.id
        let started = record.startedAt

        do {
            try await transport.download(item: item, to: destinationURL, cancellation: cancel) { [weak self] done, total in
                Task { @MainActor [weak self] in
                    self?.updateTransfer(id: id, done: done, total: total, started: started)
                }
            }
            markTransfer(id: id, status: .completed)
            showToast("Copied \(item.name)")
        } catch TransportError.cancelled {
            markTransfer(id: id, status: .cancelled)
            throw TransportError.cancelled
        } catch {
            markTransfer(id: id, status: .failed(error.localizedDescription))
            showToast("Copy failed: \(error.localizedDescription)", isError: true)
            throw error
        }
    }

    // MARK: - Drag & Drop (Move inside phone)

    func directoryRef(for folder: RemoteItem) -> DirectoryRef? {
        guard folder.isDirectory else { return nil }
        if transport?.mode == .mtp {
            guard let storage = activeStorage else { return nil }
            return .mtp(storageId: storage.storageId, handle: folder.objectHandle)
        }
        return .path(folder.remotePath ?? "/sdcard/\(folder.name)")
    }

    func moveItems(withIDs ids: [String], into destination: DirectoryRef, destinationName: String) {
        guard let transport, let currentDir = currentDirectory else { return }
        if destination == currentDir { return }
        let targets = items.filter { ids.contains($0.id) }
        guard !targets.isEmpty else { return }
        // Never move a folder into itself.
        let validTargets = targets.filter { item in
            guard item.isDirectory else { return true }
            return directoryRef(for: item) != destination
        }
        guard !validTargets.isEmpty else { return }

        Task {
            var movedIDs: Set<String> = []
            for item in validTargets {
                do {
                    try await transport.move(item: item, into: destination)
                    movedIDs.insert(item.id)
                } catch {
                    showToast("Could not move \(item.name): \(error.localizedDescription)", isError: true)
                }
            }
            guard !movedIDs.isEmpty else { return }
            withAnimation(.easeOut(duration: 0.16)) {
                items.removeAll { movedIDs.contains($0.id) }
            }
            selection.subtract(movedIDs)
            for id in movedIDs {
                thumbnails.removeValue(forKey: id)
            }
            directoryCache[currentDir] = items
            directoryCache.removeValue(forKey: destination)
            let label = movedIDs.count == 1 ? validTargets.first(where: { movedIDs.contains($0.id) })?.name ?? "item" : "\(movedIDs.count) items"
            showToast("Moved \(label) to \(destinationName)")
        }
    }

    func copyRemoteItems(withIDs ids: [String], toLocalFolder folderURL: URL) {
        let targets = items.filter { ids.contains($0.id) }
        guard !targets.isEmpty else { return }
        copyItems(targets, toFolder: folderURL)
    }

    // MARK: - Copy / Paste / File Transfers

    func copyToClipboard(_ targets: [RemoteItem]) {
        let files = targets.filter { !$0.isDirectory }
        guard !files.isEmpty, let transport else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        let label = files.count == 1 ? files[0].name : "\(files.count) files"
        showToast("Preparing \(label)…")

        Task {
            var localURLs: [URL] = []
            for item in files {
                let serial = transport.summary.serial
                let url: URL
                if let hit = await previewCache.existingCachedFile(for: item, deviceSerial: serial) {
                    url = hit
                } else {
                    let dest = await previewCache.localURL(for: item, deviceSerial: serial)
                    do {
                        try await transport.download(item: item, to: dest, cancellation: TransferCancellation()) { _, _ in }
                        await previewCache.registerCachedFile(at: dest, for: item, deviceSerial: serial)
                        url = dest
                    } catch {
                        showToast("Could not copy \(item.name): \(error.localizedDescription)", isError: true)
                        continue
                    }
                }
                if FileManager.default.fileExists(atPath: url.path) {
                    localURLs.append(url)
                }
            }
            await refreshCacheSize()
            guard !localURLs.isEmpty else { return }

            pb.clearContents()
            let pasteItems: [NSPasteboardItem] = localURLs.map { url in
                let pItem = NSPasteboardItem()
                // Strictly write public.file-url (never plain text filename).
                pItem.setString(url.absoluteString, forType: .fileURL)
                return pItem
            }
            pb.writeObjects(pasteItems)
            let doneLabel = localURLs.count == 1 ? localURLs[0].lastPathComponent : "\(localURLs.count) files"
            showToast("Copied \(doneLabel)")
        }
    }

    func pasteFromClipboard() {
        guard transport != nil, currentDirectory != nil else { return }
        let pb = NSPasteboard.general
        guard let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
              !urls.isEmpty else {
            return
        }
        uploadURLs(urls)
    }

    func canPasteFiles() -> Bool {
        let pb = NSPasteboard.general
        return pb.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
    }

    func copyItems(_ itemsToCopy: [RemoteItem], toFolder folderURL: URL) {
        guard let transport else { return }
        let filesOnly = itemsToCopy.filter { !$0.isDirectory }
        guard !filesOnly.isEmpty else {
            showToast("Select one or more files to copy.")
            return
        }
        showTransfersPopover = true
        Task {
            for item in filesOnly {
                var targetURL = folderURL.appendingPathComponent(PreviewCache.sanitizedFilename(item.name))
                if FileManager.default.fileExists(atPath: targetURL.path) {
                    let choice = await resolveConflict(filename: targetURL.lastPathComponent, destinationLabel: folderURL.lastPathComponent)
                    switch choice {
                    case .skip: continue
                    case .replace: break
                    case .keepBoth: targetURL = uniqueLocalURL(for: targetURL)
                    }
                }
                await enqueueDownload(item: item, to: targetURL, transport: transport)
            }
            rememberedConflictChoice = nil
        }
    }

    func uploadURLs(_ urls: [URL], into directory: DirectoryRef? = nil) {
        guard let transport, let destDir = directory ?? currentDirectory else { return }
        showTransfersPopover = true
        Task {
            let existingNames = Set(items.map(\.name))
            for url in urls {
                var isDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else {
                    continue
                }
                var filename = url.lastPathComponent
                if existingNames.contains(filename) {
                    let choice = await resolveConflict(filename: filename, destinationLabel: breadcrumbs.last?.name ?? "phone")
                    switch choice {
                    case .skip: continue
                    case .replace:
                        if let existing = items.first(where: { $0.name == filename }) {
                            try? await transport.delete(item: existing)
                        }
                    case .keepBoth:
                        filename = uniqueRemoteName(for: filename, existing: existingNames)
                    }
                }
                if let uploaded = await enqueueUpload(url: url, filename: filename, into: destDir, transport: transport) {
                    if destDir == currentDirectory && !items.contains(where: { $0.id == uploaded.id }) {
                        items.append(uploaded)
                        directoryCache[destDir] = items
                    }
                }
            }
            rememberedConflictChoice = nil
            directoryCache.removeValue(forKey: destDir)
            if destDir == currentDirectory {
                await reloadCurrentDirectory()
            }
        }
    }

    private func enqueueDownload(item: RemoteItem, to destURL: URL, transport: any DeviceTransport) async {
        let cancel = TransferCancellation()
        let record = TransferRecord(
            name: item.name,
            direction: .download,
            bytesDone: 0,
            bytesTotal: item.size,
            speedBytesPerSec: 0,
            status: .active,
            startedAt: Date(),
            cancellation: cancel
        )
        transfers.insert(record, at: 0)
        let id = record.id
        let started = record.startedAt

        do {
            try await transport.download(item: item, to: destURL, cancellation: cancel) { [weak self] done, total in
                Task { @MainActor [weak self] in
                    self?.updateTransfer(id: id, done: done, total: total, started: started)
                }
            }
            markTransfer(id: id, status: .completed)
        } catch TransportError.cancelled {
            markTransfer(id: id, status: .cancelled)
        } catch {
            markTransfer(id: id, status: .failed(error.localizedDescription))
        }
    }

    @discardableResult
    private func enqueueUpload(url: URL, filename: String, into dir: DirectoryRef, transport: any DeviceTransport) async -> RemoteItem? {
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? UInt64) ?? 0
        let cancel = TransferCancellation()
        let record = TransferRecord(
            name: filename,
            direction: .upload,
            bytesDone: 0,
            bytesTotal: size,
            speedBytesPerSec: 0,
            status: .active,
            startedAt: Date(),
            cancellation: cancel
        )
        transfers.insert(record, at: 0)
        let id = record.id
        let started = record.startedAt

        do {
            let created = try await transport.upload(localURL: url, filename: filename, into: dir, cancellation: cancel) { [weak self] done, total in
                Task { @MainActor [weak self] in
                    self?.updateTransfer(id: id, done: done, total: total, started: started)
                }
            }
            markTransfer(id: id, status: .completed)
            return created
        } catch TransportError.cancelled {
            markTransfer(id: id, status: .cancelled)
            return nil
        } catch {
            markTransfer(id: id, status: .failed(error.localizedDescription))
            return nil
        }
    }

    private func updateTransfer(id: UUID, done: UInt64, total: UInt64, started: Date) {
        guard let idx = transfers.firstIndex(where: { $0.id == id }) else { return }
        transfers[idx].bytesDone = done
        transfers[idx].bytesTotal = max(total, done)
        let elapsed = max(0.05, Date().timeIntervalSince(started))
        transfers[idx].speedBytesPerSec = Double(done) / elapsed
    }

    private func markTransfer(id: UUID, status: TransferStatus) {
        guard let idx = transfers.firstIndex(where: { $0.id == id }) else { return }
        transfers[idx].status = status
        if status == .completed {
            transfers[idx].bytesDone = transfers[idx].bytesTotal
        }
    }

    func cancelTransfer(_ record: TransferRecord) {
        if let qsID = record.quickShareID {
            quickShareService.cancelTransfer(id: qsID)
            if quickShareOutgoingWaiting?.id == qsID {
                quickShareOutgoingWaiting = nil
            }
        }
        record.cancellation.cancel()
        markTransfer(id: record.id, status: .cancelled)
    }

    func clearCompletedTransfers() {
        transfers.removeAll { $0.status.isTerminal }
    }

    private func resolveConflict(filename: String, destinationLabel: String) async -> ConflictChoice {
        if let remembered = rememberedConflictChoice { return remembered }
        return await withCheckedContinuation { cont in
            conflictRequest = TransferConflictRequest(filename: filename, destinationLabel: destinationLabel) { [weak self] choice, applyAll in
                if applyAll {
                    self?.rememberedConflictChoice = choice
                }
                self?.conflictRequest = nil
                cont.resume(returning: choice)
            }
        }
    }

    private func uniqueLocalURL(for url: URL) -> URL {
        let dir = url.deletingLastPathComponent()
        let ext = url.pathExtension
        let stem = url.deletingPathExtension().lastPathComponent
        var n = 2
        while true {
            let name = ext.isEmpty ? "\(stem) (\(n))" : "\(stem) (\(n)).\(ext)"
            let candidate = dir.appendingPathComponent(name)
            if !FileManager.default.fileExists(atPath: candidate.path) { return candidate }
            n += 1
        }
    }

    private func uniqueRemoteName(for filename: String, existing: Set<String>) -> String {
        let ext = (filename as NSString).pathExtension
        let stem = (filename as NSString).deletingPathExtension
        var n = 2
        while true {
            let candidate = ext.isEmpty ? "\(stem) (\(n))" : "\(stem) (\(n)).\(ext)"
            if !existing.contains(candidate) { return candidate }
            n += 1
        }
    }

    // MARK: - File Mutations

    func createFolder() async {
        let name = newFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let transport, let dir = currentDirectory else { return }
        showNewFolderSheet = false
        newFolderName = ""
        do {
            try await transport.createFolder(named: name, in: dir)
            directoryCache.removeValue(forKey: dir)
            await reloadCurrentDirectory()
            showToast("Created folder \"\(name)\"")
        } catch {
            showToast(error.localizedDescription, isError: true)
        }
    }

    func commitRename() async {
        guard let target = renameTarget, let transport, let dir = currentDirectory else { return }
        let name = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
        renameTarget = nil
        guard !name.isEmpty, name != target.name else { return }
        do {
            try await transport.rename(item: target, to: name)
            if let idx = items.firstIndex(where: { $0.id == target.id }) {
                var updated = items[idx]
                updated.name = name
                if let oldPath = updated.remotePath {
                    let parent = (oldPath as NSString).deletingLastPathComponent
                    updated.remotePath = (parent as NSString).appendingPathComponent(name)
                }
                items[idx] = updated
                directoryCache[dir] = items
                if selection.remove(target.id) != nil {
                    selection.insert(updated.id)
                }
                if let thumb = thumbnails.removeValue(forKey: target.id) {
                    thumbnails[updated.id] = thumb
                }
            }
            showToast("Renamed to \"\(name)\"")
        } catch {
            showToast(error.localizedDescription, isError: true)
        }
    }

    func confirmDeleteSelected() {
        let targets = selectedItems
        guard !targets.isEmpty else { return }
        deleteTargets = targets
        showDeleteConfirm = true
    }

    func executeDelete() async {
        guard let transport, let dir = currentDirectory else { return }
        let targets = deleteTargets
        deleteTargets = []
        showDeleteConfirm = false
        var deletedIDs: Set<String> = []
        for item in targets {
            do {
                try await transport.delete(item: item)
                deletedIDs.insert(item.id)
            } catch {
                showToast("Could not delete \(item.name): \(error.localizedDescription)", isError: true)
            }
        }
        guard !deletedIDs.isEmpty else { return }
        withAnimation(.easeOut(duration: 0.16)) {
            items.removeAll { deletedIDs.contains($0.id) }
        }
        selection.subtract(deletedIDs)
        for id in deletedIDs {
            thumbnails.removeValue(forKey: id)
        }
        directoryCache[dir] = items
    }

    func chooseFilesToAdd() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.prompt = "Copy to Phone"
        if panel.runModal() == .OK {
            uploadURLs(panel.urls)
        }
    }

    // MARK: - Quick Share (Wi-Fi LAN)

    private func configureQuickShareCallbacks() {
        quickShareService.onPeersChanged = { [weak self] peers in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.quickSharePeers = peers
                // If user already dropped/picked files while waiting for their phone to appear and 1 phone appears, keep picker open or let them click.
                if !self.quickSharePendingFiles.isEmpty && self.showQuickSharePeerPicker == false && peers.count == 1 && self.transport == nil {
                    // Ready in card; user can click Send or it's shown cleanly.
                }
            }
        }
        quickShareService.onStatusChanged = { [weak self] ready, err in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.quickShareReady = ready
                self.quickShareError = err
            }
        }
        quickShareService.onPeerNameLearned = { [weak self] ip, name in
            Task { @MainActor [weak self] in
                guard let self else { return }
                var learned = self.prefsDefaults?.dictionary(forKey: "quickShareLearnedPeerNames") as? [String: String] ?? [:]
                learned[ip] = name
                self.prefsDefaults?.set(learned, forKey: "quickShareLearnedPeerNames")
            }
        }
        quickShareService.onIncomingRequest = { [weak self] req in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.quickShareIncomingRequest = req
                NSApp.requestUserAttention(.informationalRequest)
                self.showMainWindow()
            }
        }
        quickShareService.onTransferEvent = { [weak self] event in
            Task { @MainActor [weak self] in
                self?.handleQuickShareEvent(event)
            }
        }
    }

    private func handleQuickShareEvent(_ event: QuickShareTransferEvent) {
        switch event {
        case let .awaitingConsent(id, peerName, pinCode):
            quickShareOutgoingWaiting = (id: id, peerName: peerName, pinCode: pinCode)
        case let .accepted(id):
            if quickShareOutgoingWaiting?.id == id {
                quickShareOutgoingWaiting = nil
            }
        case let .started(id, direction, label, peerName, totalBytes):
            let record = TransferRecord(
                name: label,
                direction: direction == .receive ? .download : .upload,
                bytesDone: 0,
                bytesTotal: totalBytes,
                speedBytesPerSec: 0,
                status: .active,
                startedAt: Date(),
                cancellation: TransferCancellation(),
                quickShareID: id,
                subtitle: "Quick Share • \(peerName)"
            )
            quickShareTransferMap[id] = record.id
            transfers.insert(record, at: 0)
            showTransfersPopover = true
        case let .progress(id, bytesDone, totalBytes):
            guard let localID = quickShareTransferMap[id],
                  let record = transfers.first(where: { $0.id == localID }) else { return }
            updateTransfer(id: localID, done: bytesDone, total: totalBytes, started: record.startedAt)
        case let .finished(id, savedURLs, openedURL):
            if quickShareOutgoingWaiting?.id == id {
                quickShareOutgoingWaiting = nil
            }
            if let localID = quickShareTransferMap.removeValue(forKey: id),
               let idx = transfers.firstIndex(where: { $0.id == localID }) {
                transfers[idx].status = .completed
                transfers[idx].bytesDone = transfers[idx].bytesTotal
                transfers[idx].revealedURL = savedURLs.first
            }
            if let url = openedURL {
                NSWorkspace.shared.open(url)
                showToast("Opened link from Quick Share")
            } else if !savedURLs.isEmpty {
                let folderName = savedURLs[0].deletingLastPathComponent().lastPathComponent
                showToast(savedURLs.count == 1
                    ? "Saved \"\(savedURLs[0].lastPathComponent)\" to \(folderName)"
                    : "Saved \(savedURLs.count) files to \(folderName)")
            } else {
                showToast("Sent via Quick Share")
            }
        case let .failed(id, message):
            if quickShareOutgoingWaiting?.id == id {
                quickShareOutgoingWaiting = nil
            }
            if let localID = quickShareTransferMap.removeValue(forKey: id) {
                markTransfer(id: localID, status: .failed(message))
            }
            showToast(message, isError: true)
        case let .cancelled(id):
            if quickShareOutgoingWaiting?.id == id {
                quickShareOutgoingWaiting = nil
            }
            if let localID = quickShareTransferMap.removeValue(forKey: id) {
                markTransfer(id: localID, status: .cancelled)
            }
        }
    }

    var shouldRunInMenuBarOnly: Bool {
        quickShareEnabled && showMenuBarExtra
    }

    func showMainWindow() {
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
        if let win = NSApp.windows.first(where: { $0.canBecomeMain && $0.title != "Greencord Settings" }) {
            win.makeKeyAndOrderFront(nil)
        } else {
            onOpenMainWindow?()
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        guard Bundle.main.bundleURL.pathExtension == "app" else {
            launchAtLoginError = "Install Greencord.app in /Applications to enable Launch at Login."
            return
        }
        launchAtLoginError = nil
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            launchAtLogin = (SMAppService.mainApp.status == .enabled)
            if enabled && SMAppService.mainApp.status == .requiresApproval {
                launchAtLoginError = "Approve Greencord in System Settings → General → Login Items."
            }
        } catch {
            launchAtLogin = (SMAppService.mainApp.status == .enabled)
            launchAtLoginError = error.localizedDescription
        }
    }

    func updateQuickShareEnabled(_ enabled: Bool) {
        quickShareEnabled = enabled
        prefsDefaults?.set(enabled, forKey: "quickShareEnabled")
        if enabled {
            quickShareService.start()
        } else {
            quickShareService.stop()
            quickSharePeers = []
            quickShareReady = false
            quickShareError = nil
        }
    }

    func restartQuickShare() {
        quickShareError = nil
        quickShareReady = false
        quickShareService.restart()
    }

    func refreshQuickSharePeers() {
        quickShareService.refreshPeers()
    }

    func commitQuickSharePeerRename() {
        guard let target = quickShareRenameTarget else { return }
        quickShareRenameTarget = nil
        guard let ip = target.ipAddress else { return }
        let trimmed = quickShareRenameText.trimmingCharacters(in: .whitespacesAndNewlines)
        var custom = prefsDefaults?.dictionary(forKey: "quickShareCustomPeerNames") as? [String: String] ?? [:]
        if trimmed.isEmpty {
            custom.removeValue(forKey: ip)
        } else {
            custom[ip] = trimmed
        }
        prefsDefaults?.set(custom, forKey: "quickShareCustomPeerNames")
        quickShareService.setCustomPeerName(trimmed.isEmpty ? nil : trimmed, forIP: ip)
    }

    func resetQuickSharePeerName(for peer: QuickSharePeer) {
        guard let ip = peer.ipAddress else { return }
        var custom = prefsDefaults?.dictionary(forKey: "quickShareCustomPeerNames") as? [String: String] ?? [:]
        custom.removeValue(forKey: ip)
        prefsDefaults?.set(custom, forKey: "quickShareCustomPeerNames")
        quickShareService.setCustomPeerName(nil, forIP: ip)
    }

    func updateQuickShareDeviceName(_ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let effective = trimmed.isEmpty ? (Host.current().localizedName ?? "Mac") : trimmed
        quickShareDeviceName = effective
        prefsDefaults?.set(effective, forKey: "quickShareDeviceName")
        quickShareService.updateDeviceName(effective)
    }

    func chooseQuickShareSaveFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = quickShareSaveFolder
        panel.prompt = "Select Folder"
        if panel.runModal() == .OK, let url = panel.url {
            quickShareSaveFolder = url
            prefsDefaults?.set(url.path, forKey: "quickShareSaveFolder")
            quickShareService.updateSaveDirectory(url)
            showToast("Quick Share downloads set to \(url.lastPathComponent)")
        }
    }

    func resetQuickShareSaveFolder() {
        let downloads = QuickShareService.defaultDownloadsDirectory()
        quickShareSaveFolder = downloads
        prefsDefaults?.removeObject(forKey: "quickShareSaveFolder")
        quickShareService.updateSaveDirectory(downloads)
    }

    func respondToQuickShareIncoming(accept: Bool) {
        guard let req = quickShareIncomingRequest else { return }
        quickShareIncomingRequest = nil
        quickShareService.respondToIncoming(id: req.id, accept: accept)
    }

    func cancelQuickShareOutgoingWaiting() {
        guard let waiting = quickShareOutgoingWaiting else { return }
        quickShareOutgoingWaiting = nil
        quickShareService.cancelTransfer(id: waiting.id)
    }

    func promptQuickShareSend(to peer: QuickSharePeer?) {
        let urlsToSend: [URL]
        if !quickSharePendingFiles.isEmpty && peer != nil {
            urlsToSend = quickSharePendingFiles
            quickSharePendingFiles.removeAll()
        } else {
            let panel = NSOpenPanel()
            panel.canChooseDirectories = false
            panel.canChooseFiles = true
            panel.allowsMultipleSelection = true
            panel.prompt = peer.map { "Send to \($0.name)" } ?? "Send via Quick Share"
            guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
            urlsToSend = panel.urls
        }

        if let peer {
            sendFilesViaQuickShare(urlsToSend, to: peer)
        } else {
            queueOrSendViaQuickShare(urlsToSend)
        }
    }

    func queueOrSendViaQuickShare(_ urls: [URL]) {
        let files = urls.filter(\.isFileURL)
        guard !files.isEmpty else { return }
        if !quickShareEnabled {
            updateQuickShareEnabled(true)
        }
        if quickSharePeers.count == 1 {
            sendFilesViaQuickShare(files, to: quickSharePeers[0])
        } else {
            showMainWindow()
            quickSharePendingFiles = files
            showQuickSharePeerPicker = true
        }
    }

    func sendFilesViaQuickShare(_ urls: [URL], to peer: QuickSharePeer) {
        showMainWindow()
        quickShareService.sendFiles(urls, toPeerID: peer.id)
    }

    // MARK: - Toasts

    func showToast(_ text: String, isError: Bool = false) {
        toastTask?.cancel()
        toast = ToastMessage(text: text, isError: isError)
        toastTask = Task {
            try? await Task.sleep(for: .seconds(3.5))
            if !Task.isCancelled { toast = nil }
        }
    }
}
