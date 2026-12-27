// Draws the app icon and writes Resources/AppIcon.icns.
// Run: swift scripts/make-icon.swift [preview.png]
import AppKit

let space = CGColorSpace(name: CGColorSpace.sRGB)!
func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: space, components: [CGFloat(hex >> 16 & 255) / 255, CGFloat(hex >> 8 & 255) / 255, CGFloat(hex & 255) / 255, alpha])!
}
func gradient(_ stops: [(CGFloat, CGColor)]) -> CGGradient {
    CGGradient(colorsSpace: space, colors: stops.map(\.1) as CFArray, locations: stops.map(\.0))!
}

/// Drawn on Apple's 1024-point grid: an 824-point rounded square with a margin for its shadow.
func draw(_ c: CGContext) {
    let tile = CGRect(x: 100, y: 100, width: 824, height: 824)
    let shape = CGPath(roundedRect: tile, cornerWidth: 185, cornerHeight: 185, transform: nil)
    let center = CGPoint(x: 512, y: 512)
    func circle(_ r: CGFloat) -> CGRect { CGRect(x: center.x - r, y: center.y - r, width: 2 * r, height: 2 * r) }

    c.saveGState()
    c.setShadow(offset: CGSize(width: 0, height: -10), blur: 24, color: color(0x000000, 0.35))
    c.addPath(shape); c.setFillColor(color(0x1B2A4A)); c.fillPath()
    c.restoreGState()

    c.saveGState()
    c.addPath(shape); c.clip()
    c.drawLinearGradient(gradient([(0, color(0x2F4B80)), (1, color(0x101A33))]),
                         start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])
    c.restoreGState()

    // The disc, with the coloured sheen of the data side.
    let outer: CGFloat = 318, hub: CGFloat = 128
    c.saveGState()
    c.setShadow(offset: CGSize(width: 0, height: -14), blur: 34, color: color(0x000000, 0.5))
    c.setFillColor(color(0xD5DCE8)); c.fillEllipse(in: circle(outer))
    c.restoreGState()
    c.saveGState()
    c.addEllipse(in: circle(outer)); c.clip()
    // Core Graphics has no conic gradient in Swift: thin wedges, blended between these stops.
    let stops: [(CGFloat, UInt32)] = [(0, 0xF7F9FC), (0.10, 0xAEB9CC), (0.18, 0x9FD8E8), (0.24, 0xC3B5F0),
                                      (0.30, 0xF3C3D6), (0.37, 0xC2CBDA), (0.5, 0xF7F9FC)]
    func sheen(_ turn: CGFloat) -> CGColor {
        let t = turn.truncatingRemainder(dividingBy: 0.5)
        let k = stops.lastIndex { $0.0 <= t }!
        let (a, b) = (stops[k], stops[min(k + 1, stops.count - 1)])
        let f = b.0 > a.0 ? (t - a.0) / (b.0 - a.0) : 0
        func mix(_ shift: UInt32) -> CGFloat { (CGFloat(a.1 >> shift & 255) * (1 - f) + CGFloat(b.1 >> shift & 255) * f) / 255 }
        return CGColor(colorSpace: space, components: [mix(16), mix(8), mix(0), 1])!
    }
    let wedges = 720
    for w in 0..<wedges {
        let start = CGFloat(w) / CGFloat(wedges) * 2 * .pi + .pi / 5
        c.move(to: center)
        // Overlap the next wedge a little, so no seams show.
        c.addArc(center: center, radius: outer + 4, startAngle: start, endAngle: start + 2.6 * 2 * .pi / CGFloat(wedges), clockwise: false)
        c.closePath()
        c.setFillColor(sheen(CGFloat(w) / CGFloat(wedges)))
        c.fillPath()
    }
    c.restoreGState()
    c.setStrokeColor(color(0xFFFFFF, 0.55)); c.setLineWidth(5); c.strokeEllipse(in: circle(outer - 3))
    c.setStrokeColor(color(0x5B6B87, 0.45)); c.setLineWidth(5); c.strokeEllipse(in: circle(hub + 22))

    // The hub is a play button.
    c.setFillColor(color(0x15213F)); c.fillEllipse(in: circle(hub))
    let r: CGFloat = 76
    let play = CGMutablePath()
    play.addLines(between: (0..<3).map { i in
        let a = CGFloat(i) * 2 * .pi / 3
        return CGPoint(x: center.x + 6 + r * cos(a), y: center.y + r * sin(a))
    })
    play.closeSubpath()
    c.setLineJoin(.round); c.setLineWidth(20)
    c.setFillColor(color(0xFFB547)); c.setStrokeColor(color(0xFFB547))
    c.addPath(play); c.drawPath(using: .fillStroke)
}

func png(_ size: Int) -> Data {
    let c = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    c.interpolationQuality = .high
    c.scaleBy(x: CGFloat(size) / 1024, y: CGFloat(size) / 1024)
    draw(c)
    return NSBitmapImageRep(cgImage: c.makeImage()!).representation(using: .png, properties: [:])!
}

let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
let fm = FileManager.default
if CommandLine.arguments.count > 1 { try png(1024).write(to: URL(filePath: CommandLine.arguments[1])) }

let iconset = fm.temporaryDirectory.appending(path: "DiscToPlex-\(UUID().uuidString).iconset")
try fm.createDirectory(at: iconset, withIntermediateDirectories: true)
defer { try? fm.removeItem(at: iconset) }
// No 16 and 32: macOS 26 and later puts a grey frame around those, but scales the others down cleanly.
for points in [128, 256, 512] {
    try png(points).write(to: iconset.appending(path: "icon_\(points)x\(points).png"))
    try png(points * 2).write(to: iconset.appending(path: "icon_\(points)x\(points)@2x.png"))
}
let output = root.appending(path: "Resources/AppIcon.icns")
try fm.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
let tool = Process()
tool.executableURL = URL(filePath: "/usr/bin/iconutil")
tool.arguments = ["-c", "icns", iconset.path, "-o", output.path]
try tool.run(); tool.waitUntilExit()
guard tool.terminationStatus == 0 else { fatalError("iconutil failed") }
print("Wrote \(output.path)")
