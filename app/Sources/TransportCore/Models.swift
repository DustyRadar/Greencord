import Foundation

public enum TransportMode: String, Codable, Sendable, CaseIterable, Identifiable {
    case mtp = "mtp"
    case adb = "adb"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .mtp: return "MTP"
        case .adb: return "ADB"
        }
    }

    public var badgeSymbol: String {
        switch self {
        case .mtp: return "cable.connector"
        case .adb: return "bolt.fill"
        }
    }
}

public enum UsbSpeed: String, Codable, Sendable {
    case unknown
    case low
    case full
    case high
    case `super`
    case superPlus = "super_plus"

    public var label: String {
        switch self {
        case .unknown: return "USB"
        case .low: return "USB 1.0 (1.5 Mbps)"
        case .full: return "USB 1.1 (12 Mbps)"
        case .high: return "USB 2.0 (480 Mbps)"
        case .super: return "USB 3.0 / 3.1 (5 Gbps)"
        case .superPlus: return "USB 3.2 Gen 2 (10 Gbps)"
        }
    }

    public var isSlowCable: Bool {
        switch self {
        case .low, .full, .high: return true
        default: return false
        }
    }
}

public struct DiscoveredDevice: Codable, Sendable, Identifiable, Equatable {
    public var busId: String
    public var deviceAddress: UInt8
    public var vendorId: UInt16
    public var productId: UInt16
    public var manufacturer: String
    public var product: String
    public var serialNumber: String
    public var speed: UsbSpeed
    public var interfaceNumber: UInt8?
    public var isMtpCandidate: Bool
    public var hasAdbInterface: Bool
    public var interfaceName: String

    public var id: String {
        serialNumber.isEmpty ? "\(busId)-\(deviceAddress)" : serialNumber
    }

    enum CodingKeys: String, CodingKey {
        case busId = "bus_id"
        case deviceAddress = "device_address"
        case vendorId = "vendor_id"
        case productId = "product_id"
        case manufacturer
        case product
        case serialNumber = "serial_number"
        case speed
        case interfaceNumber = "interface_number"
        case isMtpCandidate = "is_mtp_candidate"
        case hasAdbInterface = "has_adb_interface"
        case interfaceName = "interface_name"
    }
}

public struct MtpDeviceInfo: Codable, Sendable, Equatable {
    public var manufacturer: String
    public var model: String
    public var deviceVersion: String
    public var serialNumber: String

    enum CodingKeys: String, CodingKey {
        case manufacturer
        case model
        case deviceVersion = "device_version"
        case serialNumber = "serial_number"
    }
}

public struct SessionCapabilities: Codable, Sendable, Equatable {
    public var usb: DiscoveredDevice
    public var mtp: MtpDeviceInfo?
    public var supportsPartial64: Bool
    public var supportsPropList: Bool
    public var supportsAndroidEdit: Bool

    enum CodingKeys: String, CodingKey {
        case usb
        case mtp
        case supportsPartial64 = "supports_partial_64"
        case supportsPropList = "supports_prop_list"
        case supportsAndroidEdit = "supports_android_edit"
    }
}

public struct StorageVolume: Codable, Sendable, Identifiable, Equatable {
    public var storageId: UInt32
    public var maxCapacity: UInt64
    public var freeSpaceBytes: UInt64
    public var description: String
    public var volumeIdentifier: String

    public var id: UInt32 { storageId }

    public var displayName: String {
        description.isEmpty ? "Internal Shared Storage" : description
    }

    public var usedBytes: UInt64 {
        maxCapacity >= freeSpaceBytes ? (maxCapacity - freeSpaceBytes) : 0
    }

    public var usedFraction: Double {
        guard maxCapacity > 0 else { return 0 }
        return min(1.0, max(0.0, Double(usedBytes) / Double(maxCapacity)))
    }

    enum CodingKeys: String, CodingKey {
        case storageId = "storage_id"
        case maxCapacity = "max_capacity"
        case freeSpaceBytes = "free_space_bytes"
        case description
        case volumeIdentifier = "volume_identifier"
    }

    public init(
        storageId: UInt32,
        maxCapacity: UInt64,
        freeSpaceBytes: UInt64,
        description: String,
        volumeIdentifier: String = ""
    ) {
        self.storageId = storageId
        self.maxCapacity = maxCapacity
        self.freeSpaceBytes = freeSpaceBytes
        self.description = description
        self.volumeIdentifier = volumeIdentifier
    }
}

public struct RemoteItem: Codable, Sendable, Identifiable, Hashable {
    public var objectHandle: UInt32
    public var storageId: UInt32
    public var parentHandle: UInt32
    public var name: String
    public var format: UInt16
    public var isDirectory: Bool
    public var size: UInt64
    public var modifiedAt: Int64?
    public var createdAt: Int64?
    public var mimeType: String
    public var hasThumbnail: Bool
    public var thumbWidth: UInt32
    public var thumbHeight: UInt32
    /// Full path populated for the ADB transport (optional on MTP).
    public var remotePath: String?

    public var id: String {
        if let path = remotePath, !path.isEmpty {
            return path
        }
        return "\(storageId):\(objectHandle)"
    }

    public var fileExtension: String {
        (name as NSString).pathExtension.lowercased()
    }

    public var modifiedDate: Date? {
        guard let modifiedAt else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(modifiedAt))
    }

    public var isImage: Bool {
        mimeType.hasPrefix("image/")
    }

    public var isVideo: Bool {
        mimeType.hasPrefix("video/")
    }

    public var isAudio: Bool {
        mimeType.hasPrefix("audio/")
    }

    public var isDocument: Bool {
        let docExts: Set<String> = ["pdf", "txt", "md", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "csv", "json", "xml", "rtf", "pages", "numbers", "key", "log"]
        return docExts.contains(fileExtension) || mimeType.hasPrefix("text/") || mimeType == "application/pdf"
    }

    public var isArchive: Bool {
        let archExts: Set<String> = ["zip", "tar", "gz", "7z", "rar", "xz", "bz2", "apk"]
        return archExts.contains(fileExtension)
    }

    public var sfSymbol: String {
        if isDirectory { return "folder.fill" }
        if isImage { return "photo.fill" }
        if isVideo { return "film.fill" }
        if isAudio { return "waveform" }
        if fileExtension == "pdf" { return "doc.richtext.fill" }
        if isDocument { return "doc.text.fill" }
        if fileExtension == "apk" { return "shippingbox.fill" }
        if isArchive { return "doc.zipper" }
        return "doc.fill"
    }

    enum CodingKeys: String, CodingKey {
        case objectHandle = "object_handle"
        case storageId = "storage_id"
        case parentHandle = "parent_handle"
        case name
        case format
        case isDirectory = "is_directory"
        case size
        case modifiedAt = "modified_at"
        case createdAt = "created_at"
        case mimeType = "mime_type"
        case hasThumbnail = "has_thumbnail"
        case thumbWidth = "thumb_width"
        case thumbHeight = "thumb_height"
        case remotePath = "remote_path"
    }

    public init(
        objectHandle: UInt32,
        storageId: UInt32,
        parentHandle: UInt32,
        name: String,
        format: UInt16 = 0x3000,
        isDirectory: Bool,
        size: UInt64,
        modifiedAt: Int64? = nil,
        createdAt: Int64? = nil,
        mimeType: String = "application/octet-stream",
        hasThumbnail: Bool = false,
        thumbWidth: UInt32 = 0,
        thumbHeight: UInt32 = 0,
        remotePath: String? = nil
    ) {
        self.objectHandle = objectHandle
        self.storageId = storageId
        self.parentHandle = parentHandle
        self.name = name
        self.format = format
        self.isDirectory = isDirectory
        self.size = size
        self.modifiedAt = modifiedAt
        self.createdAt = createdAt
        self.mimeType = mimeType
        self.hasThumbnail = hasThumbnail
        self.thumbWidth = thumbWidth
        self.thumbHeight = thumbHeight
        self.remotePath = remotePath
    }
}

public struct ConflictProcess: Codable, Sendable, Identifiable, Equatable {
    public var pid: UInt32
    public var name: String
    public var advice: String
    public var id: UInt32 { pid }
}

public struct DiagnosticsReport: Codable, Sendable, Equatable {
    public var devices: [DiscoveredDevice]
    public var conflictingProcesses: [ConflictProcess]
    public var recommendations: [String]

    enum CodingKeys: String, CodingKey {
        case devices
        case conflictingProcesses = "conflicting_processes"
        case recommendations
    }

    public static let empty = DiagnosticsReport(devices: [], conflictingProcesses: [], recommendations: [])
}

public struct ConnectedDeviceSummary: Sendable, Equatable {
    public var name: String
    public var manufacturer: String
    public var serial: String
    public var speed: UsbSpeed
    public var mode: TransportMode
    public var supportsPartial64: Bool
    public var supportsAndroidEdit: Bool

    public init(
        name: String,
        manufacturer: String,
        serial: String,
        speed: UsbSpeed,
        mode: TransportMode,
        supportsPartial64: Bool,
        supportsAndroidEdit: Bool
    ) {
        self.name = name
        self.manufacturer = manufacturer
        self.serial = serial
        self.speed = speed
        self.mode = mode
        self.supportsPartial64 = supportsPartial64
        self.supportsAndroidEdit = supportsAndroidEdit
    }
}

public enum TransportError: LocalizedError, Sendable {
    case notFound
    case interfaceBusy(String)
    case permissionDenied(String)
    case disconnected
    case timeout
    case cancelled
    case unsupported(String)
    case remote(code: UInt16?, message: String)

    public var errorDescription: String? {
        switch self {
        case .notFound:
            return "No compatible Android phone found. Connect via USB-C and choose File Transfer."
        case .interfaceBusy(let msg):
            return msg.isEmpty ? "Another app (such as ptpcamerad, Image Capture, or Android File Transfer) is using the USB connection." : msg
        case .permissionDenied(let msg):
            return "USB permission denied: \(msg)"
        case .disconnected:
            return "Your Android phone was disconnected."
        case .timeout:
            return "USB transfer timed out. Check the cable and keep your phone unlocked."
        case .cancelled:
            return "Transfer cancelled."
        case .unsupported(let msg):
            return msg
        case .remote(_, let msg):
            return msg
        }
    }
}

public enum DirectoryRef: Hashable, Sendable {
    case mtp(storageId: UInt32, handle: UInt32)
    case path(String)
}

public struct BreadcrumbEntry: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let directory: DirectoryRef

    public init(id: String, name: String, directory: DirectoryRef) {
        self.id = id
        self.name = name
        self.directory = directory
    }
}
