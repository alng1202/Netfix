// Draws the Netfix app icon and thumbnail, then builds the .icns file.
//   swift macOS/scripts/icon/make-icon.swift      (run from the project root)
// Writes macOS/assets/AppIcon.icns, macOS/assets/AppIcon-1024.png and macOS/assets/netfix-thumbnail.png.
// The artwork is drawn here from plain shapes (no SF Symbols, which may not be used in app icons).
import AppKit

let assets = URL(fileURLWithPath: "macOS/assets", isDirectory: true)
try? FileManager.default.createDirectory(at: assets, withIntermediateDirectories: true)

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
}

/// Renders `draw` into a square or rectangular bitmap of exactly `width` × `height` pixels.
func render(width: Int, height: Int, _ draw: (CGFloat) -> Void) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSGraphicsContext.current?.imageInterpolation = .high
    draw(CGFloat(width))
    NSGraphicsContext.restoreGraphicsState()
    return rep
}

/// The icon artwork on a 1024-point grid, scaled to `size`: a rounded square with a blue-to-purple
/// gradient, Wi‑Fi waves, and a heartbeat line through them ("check the network's pulse").
func drawIcon(in rect: NSRect) {
    let s = rect.width / 1024
    func p(_ x: CGFloat, _ y: CGFloat) -> NSPoint { NSPoint(x: rect.minX + x * s, y: rect.minY + y * s) }

    // macOS icon grid: 824-point rounded square centered in 1024, with a soft drop shadow.
    let tile = NSRect(x: rect.minX + 100 * s, y: rect.minY + 100 * s, width: 824 * s, height: 824 * s)
    let shape = NSBezierPath(roundedRect: tile, xRadius: 185 * s, yRadius: 185 * s)

    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowColor = .black.withAlphaComponent(0.3)
    shadow.shadowBlurRadius = 24 * s
    shadow.shadowOffset = NSSize(width: 0, height: -10 * s)
    shadow.set()
    color(0x3B6FF6).setFill()
    shape.fill()
    NSGraphicsContext.restoreGraphicsState()

    NSGraphicsContext.saveGraphicsState()
    shape.addClip()
    NSGradient(colors: [color(0x2F80FF), color(0x5B5BF0), color(0x8E4BEA)])!.draw(in: tile, angle: -55)
    // Soft teal glow at the bottom and a light sheen at the top, like the app's background glow.
    glow(color(0x2DD4BF, 0.55), center: NSPoint(x: tile.minX + 180 * s, y: tile.minY + 20 * s), radius: 420 * s)
    NSGradient(colors: [color(0xFFFFFF, 0.22), color(0xFFFFFF, 0)])!
        .draw(in: NSRect(x: tile.minX, y: tile.midY, width: tile.width, height: tile.height / 2), angle: -90)
    NSGraphicsContext.restoreGraphicsState()

    // Wi‑Fi waves above the line.
    let center = p(512, 400)
    for (radius, alpha) in [(150.0, 1.0), (250.0, 0.92), (350.0, 0.8)] as [(CGFloat, CGFloat)] {
        let arc = NSBezierPath()
        arc.appendArc(withCenter: center, radius: radius * s, startAngle: 48, endAngle: 132)
        arc.lineWidth = 58 * s
        arc.lineCapStyle = .round
        NSColor.white.withAlphaComponent(alpha).setStroke()
        arc.stroke()
    }

    // Heartbeat line: flat, a sharp spike up through the waves, a dip, then flat again.
    let beat = NSBezierPath()
    beat.move(to: p(222, 400))
    beat.line(to: p(400, 400))
    beat.line(to: p(452, 300))
    beat.line(to: p(530, 560))
    beat.line(to: p(588, 340))
    beat.line(to: p(626, 400))
    beat.line(to: p(802, 400))
    beat.lineWidth = 46 * s
    beat.lineCapStyle = .round
    beat.lineJoinStyle = .round
    NSGraphicsContext.saveGraphicsState()
    let glow = NSShadow()
    glow.shadowColor = color(0x0B1E5B, 0.45)
    glow.shadowBlurRadius = 18 * s
    glow.shadowOffset = NSSize(width: 0, height: -6 * s)
    glow.set()
    color(0xB8FFE4).setStroke()
    beat.stroke()
    NSGraphicsContext.restoreGraphicsState()
}

/// A soft round glow that fades to nothing at `radius` (no hard edge).
func glow(_ c: NSColor, center: NSPoint, radius: CGFloat) {
    NSGradient(colors: [c, c.withAlphaComponent(0)])!
        .draw(fromCenter: center, radius: 0, toCenter: center, radius: radius, options: [])
}

func write(_ rep: NSBitmapImageRep, to url: URL) throws {
    try rep.representation(using: .png, properties: [:])!.write(to: url)
}

// App icon: every size macOS asks for, then iconutil makes the .icns.
let iconset = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("Netfix.iconset", isDirectory: true)
try? FileManager.default.removeItem(at: iconset)
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let px = base * scale
        let rep = render(width: px, height: px) { w in drawIcon(in: NSRect(x: 0, y: 0, width: w, height: w)) }
        try write(rep, to: iconset.appendingPathComponent("icon_\(base)x\(base)\(scale == 2 ? "@2x" : "").png"))
    }
}
try write(render(width: 1024, height: 1024) { w in drawIcon(in: NSRect(x: 0, y: 0, width: w, height: w)) },
          to: assets.appendingPathComponent("AppIcon-1024.png"))

let iconutil = Process()
iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
iconutil.arguments = ["-c", "icns", iconset.path, "-o", assets.appendingPathComponent("AppIcon.icns").path]
try iconutil.run()
iconutil.waitUntilExit()

// Thumbnail (1280 × 640): for the README, the playbook covers, and sharing links.
let thumbnail = render(width: 1280, height: 640) { _ in
    let bounds = NSRect(x: 0, y: 0, width: 1280, height: 640)
    NSGradient(colors: [color(0x0F172A), color(0x1E1B4B), color(0x312E81)])!.draw(in: bounds, angle: -20)
    glow(color(0x2F80FF, 0.38), center: NSPoint(x: 220, y: 540), radius: 420)
    glow(color(0x8E4BEA, 0.38), center: NSPoint(x: 1140, y: 580), radius: 380)
    glow(color(0x2DD4BF, 0.30), center: NSPoint(x: 800, y: -60), radius: 420)
    drawIcon(in: NSRect(x: 70, y: 110, width: 420, height: 420))

    let title = NSAttributedString(string: "Netfix", attributes: [
        .font: NSFont.systemFont(ofSize: 112, weight: .heavy), .foregroundColor: NSColor.white, .kern: -2])
    title.draw(at: NSPoint(x: 520, y: 330))
    let tagline = NSMutableParagraphStyle()
    tagline.lineSpacing = 6
    NSAttributedString(string: "Finds out why your internet or your device\nisn't working properly, and fixes it.", attributes: [
        .font: NSFont.systemFont(ofSize: 34, weight: .medium), .foregroundColor: NSColor.white.withAlphaComponent(0.82),
        .paragraphStyle: tagline]).draw(in: NSRect(x: 524, y: 196, width: 720, height: 110))
    NSAttributedString(string: "Finds the cause  ·  Fixes it  ·  Works offline", attributes: [
        .font: NSFont.systemFont(ofSize: 24, weight: .semibold), .foregroundColor: color(0xB8FFE4)])
        .draw(at: NSPoint(x: 526, y: 150))
}
try write(thumbnail, to: assets.appendingPathComponent("netfix-thumbnail.png"))
print("wrote macOS/assets/AppIcon.icns, macOS/assets/AppIcon-1024.png, macOS/assets/netfix-thumbnail.png")
