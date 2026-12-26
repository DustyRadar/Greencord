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

    private let queue = DispatchQueue(label: "io.github.greencord.quickshare", qos: .utility)
    private let endpointID: String

    private var deviceName: String
    private var saveDirectory: URL
    private var isEnabled = false
    private var listener: NWListener?
    private var browser: NWBrowser?

    private var foundServices: [String: (result: NWBrowser.Result, peer: QuickSharePeer)] = [:]
    private var inboundConnections: [String: InboundQuickShareConnection] = [:]
    private var outboundConnections: [String: OutboundQuickShareConnection] = [:]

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
            self.stopListenerLocked()
            self.stopBrowserLocked()
            self.foundServices.removeAll()
            self.emitPeers()
            self.onStatusChanged?(false, nil)
        }
    }

    public func restart() {
        queue.async { [weak self] in
            guard let self else { return }
            self.isEnabled = false
            self.stopListenerLocked()
            self.stopBrowserLocked()
            self.foundServices.removeAll()
            self.emitPeers()
            self.onStatusChanged?(false, nil)
            self.isEnabled = true
            self.startListenerLocked()
            self.startBrowserLocked()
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
            let outbound = OutboundQuickShareConnection(
                connection: conn,
                id: transferID,
                queue: self.queue,
                localEndpointID: self.endpointID,
                localDeviceName: self.deviceName,
                peerName: found.peer.name,
                urlsToSend: fileURLs
            )
            outbound.delegate = self
            self.outboundConnections[transferID] = outbound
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
        nwBrowser.browseResultsChangedHandler = { [weak self] _, changes in
            guard let self, self.isEnabled else { return }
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
        let displayName: String
        if let name = info.name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            displayName = name
        } else {
            // Modern Android Quick Share omits the plaintext name in mDNS ("hasName" bit = 0).
            switch info.deviceType {
            case .phone: displayName = "Android Phone"
            case .tablet: displayName = "Android Tablet"
            case .computer: displayName = "Nearby Computer"
            case .unknown: displayName = "Nearby Android Device"
            }
        }
        let peer = QuickSharePeer(id: peerID, name: displayName, deviceType: info.deviceType)
        foundServices[peerID] = (result: result, peer: peer)
        emitPeers()
    }

    private func handleServiceRemoved(_ result: NWBrowser.Result) {
        guard let peerID = parseEndpointID(from: result) else { return }
        if foundServices.removeValue(forKey: peerID) != nil {
            emitPeers()
        }
    }

    private func emitPeers() {
        let peers = foundServices.values.map(\.peer).sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
        onPeersChanged?(peers)
    }

    // MARK: - Connection Delegates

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
        onTransferEvent?(event)
    }

    func outboundDidClose(id: String) {
        outboundConnections.removeValue(forKey: id)
    }
}
