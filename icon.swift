// Draws the app icon (a battery held at 80 %) into Charge.icns. Run once: swift icon.swift
// It writes PNGs for every size into build/Charge.iconset (run it from the project folder); turn them into
// the icon with: iconutil -c icns build/Charge.iconset -o Charge.icns
// Not part of build.sh: Charge.icns is committed, and build.sh deletes build/ on every run.
import AppKit

/// Renders the icon as a px x px PNG. Coordinates are in a 1024-unit grid scaled by `s`.
func render(_ px: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = CGFloat(px) / 1024
    // Background: macOS icon grid (824 pt rounded square inside 1024), green gradient.
    let bg = NSBezierPath(roundedRect: NSRect(x: 100 * s, y: 100 * s, width: 824 * s, height: 824 * s), xRadius: 185 * s, yRadius: 185 * s)
    NSGradient(starting: NSColor(srgbRed: 0.27, green: 0.84, blue: 0.45, alpha: 1),
               ending: NSColor(srgbRed: 0.06, green: 0.55, blue: 0.30, alpha: 1))!.draw(in: bg, angle: -90)
    // Battery body + cap.
    let body = NSRect(x: 230 * s, y: 372 * s, width: 500 * s, height: 280 * s)
    NSColor.white.setStroke()
    let outline = NSBezierPath(roundedRect: body, xRadius: 62 * s, yRadius: 62 * s)
    outline.lineWidth = 34 * s
    outline.stroke()
    NSColor.white.setFill()
    NSBezierPath(roundedRect: NSRect(x: 752 * s, y: 455 * s, width: 44 * s, height: 114 * s), xRadius: 22 * s, yRadius: 22 * s).fill()
    // Charge level: filled to 80 %.
    let inner = body.insetBy(dx: 52 * s, dy: 52 * s)
    NSBezierPath(roundedRect: NSRect(x: inner.minX, y: inner.minY, width: inner.width * 0.8, height: inner.height),
                 xRadius: 22 * s, yRadius: 22 * s).fill()
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

// Standard iconset names: icon_NxN.png plus @2x versions at double resolution.
let set = URL(fileURLWithPath: "build/Charge.iconset")
try? FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)
for size in [16, 32, 128, 256, 512] {
    try! render(size).write(to: set.appendingPathComponent("icon_\(size)x\(size).png"))
    try! render(size * 2).write(to: set.appendingPathComponent("icon_\(size)x\(size)@2x.png"))
}
