// Draws AppIcon.icns. Run: swift icon.swift  (needs only the Command Line Tools)
import AppKit

func draw(_ px: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = CGFloat(px) / 1024
    // Apple's macOS grid: 824 pt body centred in 1024, corner radius ~185.
    let body = NSRect(x: 100 * s, y: 100 * s, width: 824 * s, height: 824 * s)
    let shape = NSBezierPath(roundedRect: body, xRadius: 185 * s, yRadius: 185 * s)

    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowColor = .black.withAlphaComponent(0.3); shadow.shadowBlurRadius = 20 * s; shadow.shadowOffset = NSSize(width: 0, height: -10 * s)
    shadow.set()
    NSColor.black.setFill(); shape.fill()
    NSGraphicsContext.restoreGraphicsState()

    NSGradient(colors: [NSColor(red: 0.98, green: 0.42, blue: 0.36, alpha: 1),
                        NSColor(red: 0.62, green: 0.25, blue: 0.86, alpha: 1),
                        NSColor(red: 0.17, green: 0.20, blue: 0.62, alpha: 1)])!.draw(in: shape, angle: -60)

    // Waveform: rounded bars, tallest in the middle, white with a soft glow.
    let heights: [CGFloat] = [0.18, 0.34, 0.56, 0.80, 1.0, 0.80, 0.56, 0.34, 0.18]
    let barW = 46 * s, gap = 30 * s, maxH = 520 * s
    let total = CGFloat(heights.count) * barW + CGFloat(heights.count - 1) * gap
    NSGraphicsContext.saveGraphicsState()
    let glow = NSShadow()
    glow.shadowColor = .white.withAlphaComponent(0.55); glow.shadowBlurRadius = 28 * s; glow.shadowOffset = .zero
    glow.set()
    NSColor.white.setFill()
    for (i, h) in heights.enumerated() {
        let x = body.midX - total / 2 + CGFloat(i) * (barW + gap), hh = max(h * maxH, barW)
        NSBezierPath(roundedRect: NSRect(x: x, y: body.midY - hh / 2, width: barW, height: hh),
                     xRadius: barW / 2, yRadius: barW / 2).fill()
    }
    NSGraphicsContext.restoreGraphicsState()

    // Top sheen.
    shape.addClip()
    NSGradient(colors: [.white.withAlphaComponent(0.18), .clear])!
        .draw(in: NSRect(x: body.minX, y: body.midY, width: body.width, height: body.height / 2), angle: -90)
    NSGraphicsContext.current = nil
    return rep.representation(using: .png, properties: [:])!
}

let set = URL(fileURLWithPath: "AppIcon.iconset")
try? FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)
for pt in [16, 32, 128, 256, 512] {
    try draw(pt).write(to: set.appendingPathComponent("icon_\(pt)x\(pt).png"))
    try draw(pt * 2).write(to: set.appendingPathComponent("icon_\(pt)x\(pt)@2x.png"))
}
let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", set.path, "-o", "AppIcon.icns"]
try p.run(); p.waitUntilExit()
try FileManager.default.removeItem(at: set)
print(p.terminationStatus == 0 ? "Wrote AppIcon.icns" : "iconutil failed")
