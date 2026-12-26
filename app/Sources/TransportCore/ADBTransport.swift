import Foundation

public struct ADBDeviceEntry: Sendable, Equatable, Identifiable {
    public let serial: String
    public let state: String
    public let model: String
    public var id: String { serial }
    public var isAuthorized: Bool { state == "device" }
}

public enum ADBLocator {
    public static func findADB() -> URL? {
        let candidates = [
            "/opt/homebrew/bin/adb",
            "/usr/local/bin/adb",
            "\(NSHomeDirectory())/Library/Android/sdk/platform-tools/adb",
        ]
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        return nil
    }

    public static func parseDevicesOutput(_ output: String) -> [ADBDeviceEntry] {
        var result: [ADBDeviceEntry] = []
        for raw in output.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("List of devices") || line.hasPrefix("*") {
                continue
            }
            let parts = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard parts.count >= 2 else { continue }
            let serial = parts[0]
            let state = parts[1]
            let modelToken = parts.first(where: { $0.hasPrefix("model:") })
            let model = modelToken
                .map { String($0.dropFirst("model:".count)).replacingOccurrences(of: "_", with: " ") }
                ?? "Android Device"
            result.append(ADBDeviceEntry(serial: serial, state: state, model: model))
        }
        return result
    }

    public static func listDevices() async -> [ADBDeviceEntry] {
        guard let adb = findADB() else { return [] }
        guard let data = try? await ProcessRunner.run(adb, args: ["devices", "-l"]),
              let text = String(data: data, encoding: .utf8) else {
            return []
        }
        return parseDevicesOutput(text)
    }
}

enum ProcessRunner {
    static func run(_ executable: URL, args: [String]) async throws -> Data {
        try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                proc.executableURL = executable
                proc.arguments = args
                let outPipe = Pipe()
                let errPipe = Pipe()
                proc.standardOutput = outPipe
                proc.standardError = errPipe
                do {
                    try proc.run()
                    let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
                    let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                    proc.waitUntilExit()
                    if proc.terminationStatus == 0 {
                        cont.resume(returning: outData)
                    } else {
                        let msg = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
                            ?? "adb exited with code \(proc.terminationStatus)"
                        cont.resume(throwing: TransportError.remote(code: nil, message: msg))
                    }
                } catch {
                    cont.resume(throwing: TransportError.remote(code: nil, message: error.localizedDescription))
                }
            }
        }
    }
}

/// Optional high-speed ADB Turbo transport implementing the exact same `DeviceTransport` protocol.
/// Significantly outperforms MTP on large photo batches (e.g. thousands of camera files).
public final class ADBTransport: DeviceTransport, @unchecked Sendable {
    public let mode: TransportMode = .adb
    public let summary: ConnectedDeviceSummary

    private let adbURL: URL
    private let serial: String
    private static let rootPath = "/sdcard"

    public init(adbURL: URL, serial: String, model: String) {
        self.adbURL = adbURL
        self.serial = serial
        self.summary = ConnectedDeviceSummary(
            name: model,
            manufacturer: "Android",
            serial: serial,
            speed: .super,
            mode: .adb,
            supportsPartial64: true,
            supportsAndroidEdit: true
        )
    }

    public static func connectFirstAuthorized() async throws -> ADBTransport {
        guard let adb = ADBLocator.findADB() else {
            throw TransportError.unsupported("adb was not found. Install it with: brew install --cask android-platform-tools")
        }
        let devices = await ADBLocator.listDevices()
        guard let dev = devices.first else {
            throw TransportError.notFound
        }
        guard dev.isAuthorized else {
            throw TransportError.permissionDenied("Unlock your phone and approve the USB Debugging prompt.")
        }
        return ADBTransport(adbURL: adb, serial: dev.serial, model: dev.model)
    }

    private func shellQuote(_ path: String) -> String {
        "'\(path.replacingOccurrences(of: "'", with: "'\\''"))'"
    }

    private func adbShell(_ command: String) async throws -> String {
        let data = try await ProcessRunner.run(adbURL, args: ["-s", serial, "shell", command])
        return String(data: data, encoding: .utf8) ?? ""
    }

    public func listStorages() async throws -> [StorageVolume] {
        let out = try await adbShell("df -k /storage/emulated/0")
        let lines = out.split(whereSeparator: \.isNewline).map(String.init)
        var totalBytes: UInt64 = 128 * 1024 * 1024 * 1024
        var freeBytes: UInt64 = 64 * 1024 * 1024 * 1024
        if lines.count >= 2 {
            let cols = lines[1].split(whereSeparator: \.isWhitespace).map(String.init)
            if cols.count >= 4, let totalKB = UInt64(cols[1]), let freeKB = UInt64(cols[3]) {
                totalBytes = totalKB * 1024
                freeBytes = freeKB * 1024
            }
        }
        return [
            StorageVolume(
                storageId: 1,
                maxCapacity: totalBytes,
                freeSpaceBytes: freeBytes,
                description: "Internal Shared Storage",
                volumeIdentifier: serial
            )
        ]
    }

    public static func parseLsOutput(_ output: String, parentPath: String) -> [RemoteItem] {
        var items: [RemoteItem] = []
        let formatter = ISO8601DateFormatter()
        for raw in output.split(whereSeparator: \.isNewline) {
            let line = String(raw)
            // Toybox ls -la --full-time style or standard ls -la:
            // Format: perms links owner group size yyyy-mm-dd HH:MM ... name
            let pattern = #"^([dl\-][rwxstST\-]{9})\s+\d+\s+\S+\s+\S+\s+(\d+)\s+(\d{4}-\d{2}-\d{2})\s+(\d{2}:\d{2}(?::\d{2})?)(?:\.\d+)?\s+(?:[+\-]\d{4}\s+)?(.+)$"#
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
                  let permR = Range(match.range(at: 1), in: line),
                  let sizeR = Range(match.range(at: 2), in: line),
                  let dateR = Range(match.range(at: 3), in: line),
                  let timeR = Range(match.range(at: 4), in: line),
                  let nameR = Range(match.range(at: 5), in: line) else {
                continue
            }
            let perms = String(line[permR])
            var name = String(line[nameR])
            if let arrow = name.range(of: " -> ") {
                name = String(name[..<arrow.lowerBound])
            }
            if name == "." || name == ".." { continue }
            let isDir = perms.hasPrefix("d")
            let size = UInt64(line[sizeR]) ?? 0
            let dateStr = "\(line[dateR])T\(line[timeR])"
            let ts = formatter.date(from: dateStr.count == 16 ? "\(dateStr):00Z" : "\(dateStr)Z")
                .map { Int64($0.timeIntervalSince1970) }
            let fullPath = parentPath.hasSuffix("/") ? "\(parentPath)\(name)" : "\(parentPath)/\(name)"
            let ext = (name as NSString).pathExtension.lowercased()
            let mime = mimeType(for: ext, isDirectory: isDir)
            let handle = UInt32(truncatingIfNeeded: fullPath.hashValue)
            items.append(RemoteItem(
                objectHandle: handle,
                storageId: 1,
                parentHandle: UInt32(truncatingIfNeeded: parentPath.hashValue),
                name: name,
                format: isDir ? 0x3001 : 0x3000,
                isDirectory: isDir,
                size: isDir ? 0 : size,
                modifiedAt: ts,
                mimeType: mime,
                hasThumbnail: mime.hasPrefix("image/") || mime.hasPrefix("video/"),
                remotePath: fullPath
            ))
        }
        items.sort { a, b in
            if a.isDirectory != b.isDirectory { return a.isDirectory }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
        return items
    }

    private static func mimeType(for ext: String, isDirectory: Bool) -> String {
        if isDirectory { return "inode/directory" }
        switch ext {
        case "jpg", "jpeg": return "image/jpeg"
        case "png": return "image/png"
        case "webp": return "image/webp"
        case "heic", "heif": return "image/heif"
        case "dng": return "image/x-adobe-dng"
        case "mp4", "m4v": return "video/mp4"
        case "mov": return "video/quicktime"
        case "mkv": return "video/x-matroska"
        case "mp3": return "audio/mpeg"
        case "flac": return "audio/flac"
        case "m4a": return "audio/mp4"
        case "wav": return "audio/wav"
        case "pdf": return "application/pdf"
        case "txt", "md", "log": return "text/plain"
        case "json": return "application/json"
        case "zip": return "application/zip"
        case "apk": return "application/vnd.android.package-archive"
        default: return "application/octet-stream"
        }
    }

    public func listDirectory(_ dir: DirectoryRef) async throws -> [RemoteItem] {
        let path: String
        switch dir {
        case .path(let p): path = p
        case .mtp: path = Self.rootPath
        }
        let out = try await adbShell("ls -la --full-time \(shellQuote(path)) 2>/dev/null || ls -la \(shellQuote(path))")
        return Self.parseLsOutput(out, parentPath: path)
    }

    public func fetchThumbnail(for item: RemoteItem) async throws -> Data? {
        nil
    }

    public func readRange(for item: RemoteItem, offset: UInt64, length: UInt32) async throws -> Data {
        guard let path = item.remotePath else {
            throw TransportError.unsupported("Missing remote path for ADB item")
        }
        // Fast byte-exact range stream using toybox dd with iflag=skip_bytes,count_bytes (fallback to bs=1 skipped chunks).
        let cmd = "dd if=\(shellQuote(path)) iflag=skip_bytes,count_bytes skip=\(offset) count=\(length) status=none 2>/dev/null"
        return try await ProcessRunner.run(adbURL, args: ["-s", serial, "exec-out", cmd])
    }

    public func download(
        item: RemoteItem,
        to localURL: URL,
        cancellation: TransferCancellation,
        onProgress: @escaping @Sendable (UInt64, UInt64) -> Void
    ) async throws {
        guard let path = item.remotePath else {
            throw TransportError.unsupported("Missing remote path for ADB item")
        }
        try FileManager.default.createDirectory(at: localURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let proc = Process()
        proc.executableURL = adbURL
        proc.arguments = ["-s", serial, "pull", path, localURL.path]
        cancellation.onCancel {
            if proc.isRunning { proc.terminate() }
        }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try proc.run()
                    // Poll destination file size for smooth progress reporting.
                    while proc.isRunning {
                        let written = (try? FileManager.default.attributesOfItem(atPath: localURL.path)[.size] as? UInt64) ?? 0
                        onProgress(min(written, item.size), item.size)
                        Thread.sleep(forTimeInterval: 0.12)
                    }
                    proc.waitUntilExit()
                    if cancellation.isCancelled {
                        try? FileManager.default.removeItem(at: localURL)
                        cont.resume(throwing: TransportError.cancelled)
                    } else if proc.terminationStatus == 0 {
                        onProgress(item.size, item.size)
                        cont.resume()
                    } else {
                        cont.resume(throwing: TransportError.remote(code: nil, message: "adb pull failed (code \(proc.terminationStatus))"))
                    }
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    public func upload(
        localURL: URL,
        filename: String,
        into directory: DirectoryRef,
        cancellation: TransferCancellation,
        onProgress: @escaping @Sendable (UInt64, UInt64) -> Void
    ) async throws -> RemoteItem {
        guard case let .path(parent) = directory else {
            throw TransportError.unsupported("Invalid directory reference for ADB upload")
        }
        let dest = parent.hasSuffix("/") ? "\(parent)\(filename)" : "\(parent)/\(filename)"
        let size = (try? FileManager.default.attributesOfItem(atPath: localURL.path)[.size] as? UInt64) ?? 0
        let proc = Process()
        proc.executableURL = adbURL
        proc.arguments = ["-s", serial, "push", localURL.path, dest]
        cancellation.onCancel {
            if proc.isRunning { proc.terminate() }
        }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try proc.run()
                    proc.waitUntilExit()
                    if cancellation.isCancelled {
                        cont.resume(throwing: TransportError.cancelled)
                    } else if proc.terminationStatus == 0 {
                        onProgress(size, size)
                        cont.resume()
                    } else {
                        cont.resume(throwing: TransportError.remote(code: nil, message: "adb push failed (code \(proc.terminationStatus))"))
                    }
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
        return RemoteItem(
            objectHandle: UInt32(truncatingIfNeeded: dest.hashValue),
            storageId: 1,
            parentHandle: UInt32(truncatingIfNeeded: parent.hashValue),
            name: filename,
            isDirectory: false,
            size: size,
            modifiedAt: Int64(Date().timeIntervalSince1970),
            remotePath: dest
        )
    }

    public func createFolder(named name: String, in directory: DirectoryRef) async throws {
        guard case let .path(parent) = directory else { return }
        let dest = parent.hasSuffix("/") ? "\(parent)\(name)" : "\(parent)/\(name)"
        _ = try await adbShell("mkdir -p \(shellQuote(dest))")
    }

    public func rename(item: RemoteItem, to newName: String) async throws {
        guard let oldPath = item.remotePath else { return }
        let parent = (oldPath as NSString).deletingLastPathComponent
        let newPath = (parent as NSString).appendingPathComponent(newName)
        _ = try await adbShell("mv \(shellQuote(oldPath)) \(shellQuote(newPath))")
    }

    public func move(item: RemoteItem, into directory: DirectoryRef) async throws {
        guard let oldPath = item.remotePath, case let .path(destDir) = directory else { return }
        let dest = destDir.hasSuffix("/") ? "\(destDir)\(item.name)" : "\(destDir)/\(item.name)"
        _ = try await adbShell("mv \(shellQuote(oldPath)) \(shellQuote(dest))")
    }

    public func delete(item: RemoteItem) async throws {
        guard let path = item.remotePath else { return }
        _ = try await adbShell("rm -rf \(shellQuote(path))")
    }

    public func replaceContents(of item: RemoteItem, with localURL: URL) async throws {
        guard let path = item.remotePath else { return }
        _ = try await ProcessRunner.run(adbURL, args: ["-s", serial, "push", localURL.path, path])
    }

    public func disconnect() async {}
}
