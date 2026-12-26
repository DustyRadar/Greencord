import AppKit
import Foundation

// Generates a crisp modern macOS emerald-green rounded-square AppIcon.icns directly
// (no external iconutil quirk across macOS SDK versions).
let outPath = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "build/AppIcon.icns"
let outURL = URL(fileURLWithPath: outPath)
try? FileManager.default.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)

func renderPNG(pixels: Int) -> Data? {
    let s = CGFloat(pixels)
    guard let space = CGColorSpace(name: CGColorSpace.sRGB),
          let ctx = CGContext(
              data: nil,
              width: pixels,
              height: pixels,
              bitsPerComponent: 8,
              bytesPerRow: pixels * 4,
              space: space,
              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
          ) else {
        return nil
    }

    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)

    let pad = s * 0.09
    let rect = CGRect(x: pad, y: pad, width: s - pad * 2, height: s - pad * 2)
    let radius = s * 0.21
    let rounded = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)

    ctx.saveGState()
    ctx.addPath(rounded)
    ctx.clip()
    let colors = [
        CGColor(srgbRed: 0.16, green: 0.80, blue: 0.49, alpha: 1),
        CGColor(srgbRed: 0.05, green: 0.44, blue: 0.34, alpha: 1),
    ] as CFArray
    if let grad = CGGradient(colorsSpace: space, colors: colors, locations: [0, 1]) {
        ctx.drawLinearGradient(
            grad,
            start: CGPoint(x: rect.minX, y: rect.maxY),
            end: CGPoint(x: rect.maxX, y: rect.minY),
            options: []
        )
    }
    ctx.restoreGState()

    // Subtle glass rim
    ctx.addPath(rounded)
    ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.26))
    ctx.setLineWidth(max(1, s * 0.014))
    ctx.strokePath()

    // Stylized USB-C cord glyph
    ctx.move(to: CGPoint(x: s * 0.30, y: s * 0.34))
    ctx.addCurve(
        to: CGPoint(x: s * 0.70, y: s * 0.66),
        control1: CGPoint(x: s * 0.44, y: s * 0.16),
        control2: CGPoint(x: s * 0.56, y: s * 0.84)
    )
    ctx.setLineCap(.round)
    ctx.setLineWidth(max(2, s * 0.075))
    ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.95))
    ctx.strokePath()

    // Two rounded plug caps
    let r = s * 0.078
    ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
    ctx.fillEllipse(in: CGRect(x: s * 0.30 - r, y: s * 0.34 - r, width: r * 2, height: r * 2))
    ctx.fillEllipse(in: CGRect(x: s * 0.70 - r, y: s * 0.66 - r, width: r * 2, height: r * 2))

    guard let cgImage = ctx.makeImage() else { return nil }
    let rep = NSBitmapImageRep(cgImage: cgImage)
    return rep.representation(using: .png, properties: [:])
}

// Standard PNG-backed Apple ICNS chunk types
let chunksSpec: [(String, Int)] = [
    ("icp4", 16),   // 16x16
    ("icp5", 32),   // 32x32
    ("icp6", 64),   // 64x64
    ("ic07", 128),  // 128x128
    ("ic08", 256),  // 256x256
    ("ic09", 512),  // 512x512
    ("ic10", 1024), // 512x512@2x
    ("ic11", 32),   // 16x16@2x
    ("ic12", 64),   // 32x32@2x
    ("ic13", 256),  // 128x128@2x
    ("ic14", 512),  // 256x256@2x
]

func appendBE32(_ data: inout Data, _ val: UInt32) {
    var be = val.bigEndian
    data.append(Data(bytes: &be, count: 4))
}

var body = Data()
for (typeCode, px) in chunksSpec {
    guard let png = renderPNG(pixels: px) else { continue }
    body.append(Data(typeCode.utf8))
    appendBE32(&body, UInt32(png.count + 8))
    body.append(png)
}

var icns = Data("icns".utf8)
appendBE32(&icns, UInt32(body.count + 8))
icns.append(body)

try icns.write(to: outURL, options: .atomic)
print("Generated \(outURL.path) (\(icns.count) bytes)")
