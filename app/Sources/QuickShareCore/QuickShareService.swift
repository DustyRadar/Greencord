import dnssd
import Foundation
import Network

/// Native macOS Wi-Fi LAN Quick Share (Nearby Share) engine using Bonjour (`_FC9F5ED42C8A._tcp`)
/// and Apple's `Network.framework` + `CryptoKit` + `CommonCrypto`.
/// Zero external dependencies, 100% MIT licensed.
public final class QuickShareService: NSObject, InboundQuickShareDelegate, OutboundQuickShareDelegate, @unchecked Sendable {
    public static let bonjourServiceType = "_FC9F5ED42C8A._tcp"
    private static let serviceIDHash = Data([0xFC, 0x9F, 0x5E])
    private static let pcpByte: UInt8 = 0x23

    public var onPeersChanged: (@Sendable ([QuickSharePeer]) -> Void)?
    public var onIncomingRequest: (@Sendable (QuickShareIncomingRequest) -> Void)?
    public var onTransferEvent: (@Sendable (QuickShareTransferEvent) -> Void)?
    public var onStatusChanged: (@Sendable (Bool, String?) -> Void)?
    public var onPeerNameLearned: (@Sendable (String, String) -> Void)?

    private let queue = DispatchQueue(label: "io.github.greencord.quickshare", qos: .utility)
    private let endpointID: String

    private var deviceName: String
    private var saveDirectory: URL
    private var isEnabled = false
    private var listener: NWListener?
    private var browser: NWBrowser?
    private var learnedNamesByIP: [String: String] = [:]
    private var customNamesByIP: [String: String] = [:]

    private struct DiscoveredService {
        var result: NWBrowser.Result
        var advertisedName: String?
        var deviceType: QuickShareDeviceType
        var ipAddress: String?
        var peerID: String
        var txtToken: String
        var isReachable: Bool
        var isProbing: Bool
        var suppressedToken: String?
    }

    private var foundServices: [String: DiscoveredService] = [:]
    private var inboundConnections: [String: InboundQuickShareConnection] = [:]
    private var outboundConnections: [String: OutboundQuickShareConnection] = [:]
    private var probeConnections: [String: OutboundQuickShareConnection] = [:]
    private var outboundPeerByTransferID: [String: String] = [:]
    private var acceptedTransferIDs: Set<String> = []
    private var peerProbeTimer: DispatchSourceTimer?
    private static let peerProbeInterval: TimeInterval = 3.0
    private static let peerProbeTimeout: TimeInterval = 1.5

    public init(
        deviceName: String? = nil,
        saveDirectory: URL? = nil
    ) {
        self.endpointID = Self.generateEndpointID()
        self.deviceName = Self.resolvedDeviceName(deviceName)
        self.saveDirectory = saveDirectory ?? Self.defaultDownloadsDirectory()
        super.init()
    }

    public static func defaultDownloadsDirectory() -> URL {
        FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")
    }

    private static func resolvedDeviceName(_ override: String?) -> String {
        let trimmed = override?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmed.isEmpty { return trimmed }
        return Host.current().localizedName ?? "Mac"
    }

    private static func generateEndpointID() -> String {
        let alphabet = Array("0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ")
        return String((0..<4).map { _ in alphabet.randomElement()! })
    }

    public func start() {
        queue.async { [weak self] in
            guard let self, !self.isEnabled else { return }
            self.isEnabled = true
            self.startListenerLocked()
            self.startBrowserLocked()
        }
    }

    public func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.isEnabled = false
            self.stopPeerProbeTimerLocked()
            self.stopListenerLocked()
            self.stopBrowserLocked()
            self.probeConnections.values.forEach { $0.cancelTransfer() }
            self.probeConnections.removeAll()
            self.foundServices.removeAll()
            self.emitPeers()
            self.onStatusChanged?(false, nil)
        }
    }

    public func restart() {
        queue.async { [weak self] in
            guard let self else { return }
            self.isEnabled = false
            self.stopPeerProbeTimerLocked()
            self.stopListenerLocked()
            self.stopBrowserLocked()
            self.probeConnections.values.forEach { $0.cancelTransfer() }
            self.probeConnections.removeAll()
            self.foundServices.removeAll()
            self.emitPeers()
            self.onStatusChanged?(false, nil)
            self.isEnabled = true
            self.startListenerLocked()
            self.startBrowserLocked()
        }
    }

    public func loadKnownPeerNames(learned: [String: String], custom: [String: String]) {
        queue.async { [weak self] in
            guard let self else { return }
            self.learnedNamesByIP = learned
            self.customNamesByIP = custom
            self.emitPeers()
        }
    }

    public func setCustomPeerName(_ name: String?, forIP ip: String) {
        queue.async { [weak self] in
            guard let self, let normalized = QuickShareNetworkUtils.normalizeIP(ip) else { return }
            let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if trimmed.isEmpty {
                self.customNamesByIP.removeValue(forKey: normalized)
            } else {
                self.customNamesByIP[normalized] = trimmed
            }
            self.emitPeers()
        }
    }

    public func refreshPeers() {
        queue.async { [weak self] in
            guard let self, self.isEnabled else { return }
            for id in Array(self.foundServices.keys) {
                self.foundServices[id]?.suppressedToken = nil
                self.foundServices[id]?.isReachable = false
            }
            self.emitPeers()
            self.startBrowserLocked()
            for id in Array(self.foundServices.keys) {
                if self.foundServices[id]?.advertisedName == nil {
                    self.probeHandshakeAvailabilityLocked(id: id)
                } else {
                    self.probePeerLocked(id: id)
                }
            }
        }
    }

    public func updateSaveDirectory(_ url: URL) {
        queue.async { [weak self] in
            self?.saveDirectory = url
        }
    }

    public func updateDeviceName(_ name: String) {
        queue.async { [weak self] in
            guard let self else { return }
            let next = Self.resolvedDeviceName(name)
            guard next != self.deviceName else { return }
            self.deviceName = next
            if self.isEnabled {
                self.listener?.service = self.makeBonjourService()
            }
        }
    }

    public func respondToIncoming(id: String, accept: Bool) {
        queue.async { [weak self] in
            self?.inboundConnections[id]?.submitConsent(accepted: accept)
        }
    }

    public func sendFiles(_ urls: [URL], toPeerID peerID: String) {
        queue.async { [weak self] in
            guard let self else { return }
            guard let found = self.foundServices[peerID] else {
                let failID = UUID().uuidString
                self.onTransferEvent?(.failed(id: failID, message: QuickShareError.peerNotFound.localizedDescription))
                return
            }
            let fileURLs = urls.filter(\.isFileURL)
            guard !fileURLs.isEmpty else { return }

            let transferID = UUID().uuidString
            let tcp = NWProtocolTCP.Options()
            tcp.noDelay = true
            let conn = NWConnection(to: found.result.endpoint, using: NWParameters(tls: .none, tcp: tcp))
            let peerName = self.resolveDisplayName(for: found, multipleUnnamed: false).name
            let outbound = OutboundQuickShareConnection(
                connection: conn,
                id: transferID,
                queue: self.queue,
                localEndpointID: self.endpointID,
                localDeviceName: self.deviceName,
                peerName: peerName,
                urlsToSend: fileURLs
            )
            outbound.delegate = self
            self.outboundConnections[transferID] = outbound
            self.outboundPeerByTransferID[transferID] = peerID
            outbound.start()
        }
    }

    public func cancelTransfer(id: String) {
        queue.async { [weak self] in
            guard let self else { return }
            if let inbound = self.inboundConnections[id] {
                inbound.cancelTransfer()
            } else if let outbound = self.outboundConnections[id] {
                outbound.cancelTransfer()
            }
        }
    }

    // MARK: - Listener & Bonjour Advertising

    private func startListenerLocked() {
        stopListenerLocked()
        do {
            let tcp = NWProtocolTCP.Options()
            tcp.noDelay = true
            let params = NWParameters(tls: .none, tcp: tcp)
            params.includePeerToPeer = false
            let nwListener = try NWListener(using: params)
            nwListener.service = makeBonjourService()
            nwListener.serviceRegistrationUpdateHandler = { [weak self] change in
                guard let self else { return }
                switch change {
                case .add:
                    self.onStatusChanged?(true, nil)
                case .remove:
                    if self.isEnabled {
                        self.onStatusChanged?(false, "Bonjour service unregistered")
                    }
                @unknown default:
                    break
                }
            }
            nwListener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    break
                case let .waiting(err):
                    self.reportNetworkError(err, prefix: "Waiting for network")
                case let .failed(err):
                    self.reportNetworkError(err, prefix: "Network error")
                default:
                    break
                }
            }
            nwListener.newConnectionHandler = { [weak self] conn in
                guard let self, self.isEnabled else {
                    conn.cancel()
                    return
                }
                let id = UUID().uuidString
                let inbound = InboundQuickShareConnection(
                    connection: conn,
                    id: id,
                    queue: self.queue,
                    saveDirectoryProvider: { [weak self] in
                        self?.saveDirectory ?? Self.defaultDownloadsDirectory()
                    }
                )
                inbound.delegate = self
                self.inboundConnections[id] = inbound
                inbound.start()
            }
            listener = nwListener
            nwListener.start(queue: queue)
        } catch {
            onStatusChanged?(false, error.localizedDescription)
        }
    }

    private func stopListenerLocked() {
        listener?.service = nil
        listener?.cancel()
        listener = nil
    }

    private func makeBonjourService() -> NWListener.Service {
        let idBytes = Array(endpointID.utf8)
        var serviceNameBytes: [UInt8] = [Self.pcpByte]
        serviceNameBytes.append(contentsOf: idBytes.prefix(4))
        serviceNameBytes.append(contentsOf: [0xFC, 0x9F, 0x5E, 0x00, 0x00])

        let serviceName = QuickShareBase64.encodeURLSafe(Data(serviceNameBytes))
        let endpointInfo = QuickShareEndpointInfo(name: deviceName, deviceType: .computer)
        let txtValue = QuickShareBase64.encodeURLSafe(endpointInfo.serialize())

        var txt = NWTXTRecord()
        txt["n"] = txtValue
        return NWListener.Service(
            name: serviceName,
            type: Self.bonjourServiceType,
            domain: "local.",
            txtRecord: txt
        )
    }

    // MARK: - Peer Discovery

    private func startBrowserLocked() {
        stopBrowserLocked()
        let descriptor = NWBrowser.Descriptor.bonjourWithTXTRecord(type: Self.bonjourServiceType, domain: nil)
        let params = NWParameters.tcp
        params.includePeerToPeer = false
        let nwBrowser = NWBrowser(for: descriptor, using: params)
        nwBrowser.browseResultsChangedHandler = { [weak self] allResults, changes in
            guard let self, self.isEnabled else { return }
            // Reconcile against the full live set so removed peers never linger if a delta is missed.
            let liveIDs = Set(allResults.compactMap { self.parseEndpointID(from: $0) }.filter { $0 != self.endpointID })
            var removedAny = false
            for existingID in Array(self.foundServices.keys) where !liveIDs.contains(existingID) {
                self.foundServices.removeValue(forKey: existingID)
                removedAny = true
            }
            if removedAny {
                self.emitPeers()
            }
            if self.foundServices.isEmpty {
                self.stopPeerProbeTimerLocked()
            }
            for change in changes {
                switch change {
                case let .added(result):
                    self.handleServiceAdded(result)
                case let .changed(old: _, new: newResult, flags: _):
                    self.handleServiceAdded(newResult)
                case let .removed(result):
                    self.handleServiceRemoved(result)
                case .identical:
                    break
                @unknown default:
                    break
                }
            }
        }
        nwBrowser.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case let .waiting(err):
                self.reportNetworkError(err, prefix: "Waiting for discovery")
            case let .failed(err):
                self.reportNetworkError(err, prefix: "Discovery error")
            default:
                break
            }
        }
        browser = nwBrowser
        nwBrowser.start(queue: queue)
    }

    private func reportNetworkError(_ err: NWError, prefix: String) {
        if case let .dns(code) = err, code == DNSServiceErrorType(kDNSServiceErr_PolicyDenied) {
            onStatusChanged?(false, "Local Network permission denied. Allow Greencord in System Settings → Privacy & Security → Local Network, then click Retry.")
            return
        }
        onStatusChanged?(false, "\(prefix): \(err.localizedDescription)")
    }

    private func stopBrowserLocked() {
        browser?.cancel()
        browser = nil
    }

    private func parseEndpointID(from result: NWBrowser.Result) -> String? {
        guard case let .service(name: name, type: _, domain: _, interface: _) = result.endpoint,
              let raw = QuickShareBase64.decodeURLSafe(name),
              raw.count >= 10,
              raw[0] == Self.pcpByte,
              raw.subdata(in: 5..<8) == Self.serviceIDHash,
              let id = String(data: raw.subdata(in: 1..<5), encoding: .ascii) else {
            return nil
        }
        return id
    }

    private func handleServiceAdded(_ result: NWBrowser.Result) {
        if result.interfaces.contains(where: { $0.type == .loopback }) {
            return
        }
        guard let peerID = parseEndpointID(from: result), peerID != endpointID else {
            return
        }
        guard case let .bonjour(txt) = result.metadata,
              let encodedInfo = txt.dictionary["n"],
              let infoData = QuickShareBase64.decodeURLSafe(encodedInfo),
              let info = QuickShareEndpointInfo(data: infoData) else {
            return
        }
        let advertisedName = info.name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveAdvertised = (advertisedName?.isEmpty == false) ? advertisedName : nil
        let txtIP = txt.dictionary["IPv4"].flatMap(QuickShareNetworkUtils.normalizeIP)
        let isHiddenName = (effectiveAdvertised == nil)

        if var existing = foundServices[peerID], existing.txtToken == encodedInfo {
            existing.result = result
            existing.advertisedName = effectiveAdvertised
            existing.deviceType = info.deviceType
            if let txtIP { existing.ipAddress = txtIP }
            foundServices[peerID] = existing
            if !existing.isReachable && !existing.isProbing && existing.suppressedToken != encodedInfo {
                if isHiddenName {
                    probeHandshakeAvailabilityLocked(id: peerID)
                } else {
                    probePeerLocked(id: peerID)
                }
            }
        } else {
            foundServices[peerID] = DiscoveredService(
                result: result,
                advertisedName: effectiveAdvertised,
                deviceType: info.deviceType,
                ipAddress: txtIP,
                peerID: peerID,
                txtToken: encodedInfo,
                isReachable: false,
                isProbing: false,
                suppressedToken: nil
            )
            emitPeers()
            if isHiddenName {
                // Hidden-name 0x32 records are sent in both Contacts Only and Everyone mode;
                // run one silent pre-Introduction handshake check so Contacts Only phones stay hidden.
                probeHandshakeAvailabilityLocked(id: peerID)
            } else {
                probePeerLocked(id: peerID)
            }
        }
        startPeerProbeTimerLocked()
    }

    private func handleServiceRemoved(_ result: NWBrowser.Result) {
        guard let peerID = parseEndpointID(from: result) else { return }
        if foundServices.removeValue(forKey: peerID) != nil {
            emitPeers()
        }
        if foundServices.isEmpty {
            stopPeerProbeTimerLocked()
        }
    }

    private func startPeerProbeTimerLocked() {
        guard peerProbeTimer == nil, isEnabled, !foundServices.isEmpty else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + Self.peerProbeInterval, repeating: Self.peerProbeInterval)
        timer.setEventHandler { [weak self] in
            self?.probeAllPeersLocked()
        }
        timer.resume()
        peerProbeTimer = timer
    }

    private func stopPeerProbeTimerLocked() {
        peerProbeTimer?.cancel()
        peerProbeTimer = nil
    }

    private func probeAllPeersLocked() {
        guard isEnabled else {
            stopPeerProbeTimerLocked()
            return
        }
        if foundServices.isEmpty {
            stopPeerProbeTimerLocked()
            return
        }
        for peerID in Array(foundServices.keys) {
            probePeerLocked(id: peerID)
        }
    }

    /// Verifies in real time that the peer's advertised TCP endpoint is actually reachable
    /// (no protocol bytes sent, so zero popups on the phone).
    private func probePeerLocked(id peerID: String) {
        guard isEnabled,
              var entry = foundServices[peerID],
              !entry.isProbing,
              entry.suppressedToken != entry.txtToken else {
            return
        }
        // Skip probing while an active transfer is already using this peer.
        if outboundPeerByTransferID.values.contains(peerID) {
            return
        }

        entry.isProbing = true
        foundServices[peerID] = entry
        let token = entry.txtToken

        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let probeConn = NWConnection(to: entry.result.endpoint, using: NWParameters(tls: .none, tcp: tcp))
        let stateBox = ProbeFinishFlag()

        let finish: @Sendable (Bool, String?) -> Void = { [weak self] reachable, resolvedIP in
            guard stateBox.claim() else { return }
            probeConn.cancel()
            guard let self else { return }
            self.queue.async {
                guard var current = self.foundServices[peerID], current.txtToken == token else { return }
                current.isProbing = false
                let ipChanged = (resolvedIP != nil && current.ipAddress != resolvedIP)
                if let resolvedIP { current.ipAddress = resolvedIP }
                let changed = (current.isReachable != reachable) || ipChanged
                current.isReachable = reachable
                self.foundServices[peerID] = current
                if changed {
                    self.emitPeers()
                }
            }
        }

        probeConn.stateUpdateHandler = { state in
            switch state {
            case .ready:
                var resolvedIP: String?
                if case let .hostPort(host: host, port: _) = probeConn.currentPath?.remoteEndpoint {
                    resolvedIP = QuickShareNetworkUtils.normalizeIP("\(host)")
                }
                finish(true, resolvedIP)
            case .failed, .cancelled:
                finish(false, nil)
            default:
                break
            }
        }
        probeConn.start(queue: queue)
        queue.asyncAfter(deadline: .now() + Self.peerProbeTimeout) {
            finish(false, nil)
        }
    }

    private func resolveDisplayName(for entry: DiscoveredService, multipleUnnamed: Bool) -> (name: String, hasCustom: Bool, isHidden: Bool) {
        if let advertised = entry.advertisedName, !advertised.isEmpty {
            return (advertised, false, false)
        }
        if let ip = entry.ipAddress {
            if let custom = customNamesByIP[ip], !custom.isEmpty {
                return (custom, true, false)
            }
            if let learned = learnedNamesByIP[ip], !learned.isEmpty {
                return (learned, false, false)
            }
        }
        let base: String
        switch entry.deviceType {
        case .phone: base = "Android Phone"
        case .tablet: base = "Android Tablet"
        case .computer: base = "Nearby Computer"
        case .unknown: base = "Nearby Android Device"
        }
        return (multipleUnnamed ? "\(base) (\(entry.peerID))" : base, false, true)
    }

    private func emitPeers() {
        let visibleEntries = foundServices.values.filter { $0.isReachable && $0.suppressedToken != $0.txtToken }
        let unnamedCount = visibleEntries.filter { entry in
            if entry.advertisedName != nil { return false }
            if let ip = entry.ipAddress, (customNamesByIP[ip] != nil || learnedNamesByIP[ip] != nil) { return false }
            return true
        }.count
        let peers = visibleEntries.map { entry in
            let resolved = resolveDisplayName(for: entry, multipleUnnamed: unnamedCount > 1)
            return QuickSharePeer(
                id: entry.peerID,
                name: resolved.name,
                deviceType: entry.deviceType,
                isHiddenName: resolved.isHidden,
                ipAddress: entry.ipAddress,
                hasCustomName: resolved.hasCustom
            )
        }.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
        onPeersChanged?(peers)
    }

    // MARK: - Connection Delegates

    func inboundDidIdentifyPeer(name: String, ip: String?) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let ip = ip.flatMap(QuickShareNetworkUtils.normalizeIP),
              trimmed != "Android Phone" else {
            return
        }
        // Automatically remember the real phone name sent during Phone → Mac Quick Share
        // so future Mac → Phone discovery displays it even when Android hides its mDNS name.
        if learnedNamesByIP[ip] != trimmed {
            learnedNamesByIP[ip] = trimmed
            onPeerNameLearned?(ip, trimmed)
            emitPeers()
        }
    }

    func inboundDidRequestConsent(_ request: QuickShareIncomingRequest, connection: InboundQuickShareConnection) {
        onIncomingRequest?(request)
    }

    func inboundDidEmitEvent(_ event: QuickShareTransferEvent) {
        onTransferEvent?(event)
    }

    func inboundDidClose(id: String) {
        inboundConnections.removeValue(forKey: id)
    }

    func outboundDidEmitEvent(_ event: QuickShareTransferEvent) {
        switch event {
        case let .accepted(id):
            acceptedTransferIDs.insert(id)
        case let .failed(id, _):
            // If the phone rejected/dropped/timed out before accepting (e.g. switched to Contacts Only),
            // hide this stale advertisement until it updates its TXT record or the user refreshes.
            if !acceptedTransferIDs.contains(id),
               let peerID = outboundPeerByTransferID[id],
               var entry = foundServices[peerID] {
                entry.suppressedToken = entry.txtToken
                entry.isReachable = false
                foundServices[peerID] = entry
                emitPeers()
            }
        default:
            break
        }
        onTransferEvent?(event)
    }

    /// Performs a single silent Quick Share handshake stopping BEFORE IntroductionFrame
    /// (zero popup / zero filename sent) to filter out Contacts Only peers that still
    /// advertise a hidden-name 0x32 mDNS record and keep TCP port 53601 open.
    private func probeHandshakeAvailabilityLocked(id peerID: String) {
        guard isEnabled,
              var entry = foundServices[peerID],
              !entry.isProbing,
              entry.suppressedToken != entry.txtToken else {
            return
        }
        if outboundPeerByTransferID.values.contains(peerID) {
            return
        }
        entry.isProbing = true
        foundServices[peerID] = entry
        let token = entry.txtToken
        let probeID = "probe-\(UUID().uuidString)"

        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let conn = NWConnection(to: entry.result.endpoint, using: NWParameters(tls: .none, tcp: tcp))
        let probeName = resolveDisplayName(for: entry, multipleUnnamed: false).name
        let probe = OutboundQuickShareConnection(
            connection: conn,
            id: probeID,
            queue: queue,
            localEndpointID: endpointID,
            localDeviceName: deviceName,
            peerName: probeName,
            urlsToSend: [],
            probeOnly: true,
            onProbeResult: { [weak self] accepting in
                guard let self else { return }
                self.queue.async {
                    self.probeConnections.removeValue(forKey: probeID)
                    guard var current = self.foundServices[peerID], current.txtToken == token else { return }
                    current.isProbing = false
                    if accepting {
                        current.suppressedToken = nil
                        let changed = !current.isReachable
                        current.isReachable = true
                        self.foundServices[peerID] = current
                        if changed { self.emitPeers() }
                    } else {
                        current.suppressedToken = token
                        let changed = current.isReachable
                        current.isReachable = false
                        self.foundServices[peerID] = current
                        if changed { self.emitPeers() }
                    }
                }
            }
        )
        probe.delegate = self
        probeConnections[probeID] = probe
        probe.start()
    }

    func outboundDidClose(id: String) {
        probeConnections.removeValue(forKey: id)
        outboundConnections.removeValue(forKey: id)
        outboundPeerByTransferID.removeValue(forKey: id)
        acceptedTransferIDs.remove(id)
    }
}

private final class ProbeFinishFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var finished = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if finished { return false }
        finished = true
        return true
    }
}
