import Foundation
import PreviewEngine
import Testing
import TransportCore

@Test func byteRangeParsingHandlesStandardAndSuffixRanges() {
    let total: UInt64 = 10_000
    let r1 = ByteRange.parse(header: "bytes=0-1023", totalSize: total)
    #expect(r1 == ByteRange(start: 0, end: 1023))
    #expect(r1?.length == 1024)

    let r2 = ByteRange.parse(header: "bytes=5000-", totalSize: total)
    #expect(r2 == ByteRange(start: 5000, end: 9999))

    let r3 = ByteRange.parse(header: "bytes=-512", totalSize: total)
    #expect(r3 == ByteRange(start: 9488, end: 9999))

    #expect(ByteRange.parse(header: "bytes=20000-20010", totalSize: total) == nil)
    #expect(ByteRange.parse(header: "items=0-5", totalSize: total) == nil)
}

@Test func previewCacheSanitizesAndEvictsLRU() async throws {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("gc-cache-test-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: tmp) }

    let cache = PreviewCache(rootDirectory: tmp, maxBytes: 150)
    let a = RemoteItem(objectHandle: 1, storageId: 1, parentHandle: 0, name: "a:b/c.jpg", isDirectory: false, size: 100)
    let b = RemoteItem(objectHandle: 2, storageId: 1, parentHandle: 0, name: "second.jpg", isDirectory: false, size: 100)

    let urlA = await cache.localURL(for: a, deviceSerial: "PIXEL")
    #expect(urlA.lastPathComponent == "a_b_c.jpg")

    try FileManager.default.createDirectory(at: urlA.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(repeating: 1, count: 100).write(to: urlA)
    await cache.registerCachedFile(at: urlA, for: a, deviceSerial: "PIXEL")

    let urlB = await cache.localURL(for: b, deviceSerial: "PIXEL")
    try FileManager.default.createDirectory(at: urlB.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(repeating: 2, count: 100).write(to: urlB)
    await cache.registerCachedFile(at: urlB, for: b, deviceSerial: "PIXEL")

    // Exceeds 150-byte cap, so older item 'a' must have been evicted.
    #expect(await cache.existingCachedFile(for: a, deviceSerial: "PIXEL") == nil)
    #expect(await cache.existingCachedFile(for: b, deviceSerial: "PIXEL") != nil)
    #expect(await cache.totalSizeBytes() == 100)
}

@Test func adbParsersHandleAndroidOutputAndSpaces() {
    let devicesText = """
    List of devices attached
    * daemon started successfully
    2B011FDH3000AB         device usb:1-1 product:cheetah model:Pixel_7_Pro device:cheetah transport_id:1
    99999999               unauthorized usb:1-2
    """
    let devices = ADBLocator.parseDevicesOutput(devicesText)
    #expect(devices.count == 2)
    #expect(devices[0].model == "Pixel 7 Pro")
    #expect(devices[0].isAuthorized == true)
    #expect(devices[1].isAuthorized == false)

    let lsText = """
    total 128
    drwxrwx--- 2 root everybody 4096 2026-12-25 18:30 Camera
    -rw-rw---- 1 root everybody 5128340000 2026-12-24 21:15 Vacation Clip 4K.mp4
    """
    let items = ADBTransport.parseLsOutput(lsText, parentPath: "/sdcard/DCIM")
    #expect(items.count == 2)
    #expect(items[0].isDirectory == true)
    #expect(items[0].name == "Camera")
    #expect(items[1].size == 5_128_340_000)
    #expect(items[1].name == "Vacation Clip 4K.mp4")
}

@Test func mediaFormatSupportSeparatesNativeAndMKVContainers() {
    let mp4 = RemoteItem(objectHandle: 1, storageId: 1, parentHandle: 0, name: "clip.mp4", isDirectory: false, size: 1000, mimeType: "video/mp4")
    let mkv = RemoteItem(objectHandle: 2, storageId: 1, parentHandle: 0, name: "movie.mkv", isDirectory: false, size: 2_000_000_000, mimeType: "video/x-matroska")
    #expect(MediaFormatSupport.isNativelyPlayable(mp4) == true)
    #expect(MediaFormatSupport.requiresExternalPlayer(mp4) == false)
    #expect(MediaFormatSupport.requiresExternalPlayer(mkv) == true)
    #expect(MediaFormatSupport.isNativelyPlayable(mkv) == false)
}
