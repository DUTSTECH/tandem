// Draws the app icon: two overlapping device shapes. Usage: swift icon.swift <output.iconset>
import AppKit
let out = CommandLine.arguments[1]
try! FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
for (pt, scale) in [(16,1),(16,2),(32,1),(32,2),(128,1),(128,2),(256,1),(256,2),(512,1),(512,2)] {
    let px = pt * scale, k = CGFloat(px) / 1024
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    func r(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ c: CGFloat) -> NSBezierPath { NSBezierPath(roundedRect: NSRect(x: x*k, y: y*k, width: w*k, height: h*k), xRadius: c*k, yRadius: c*k) }
    NSColor(srgbRed: 0.05, green: 0.30, blue: 0.29, alpha: 1).setFill(); r(100, 100, 824, 824, 185).fill()
    NSColor(srgbRed: 0.93, green: 0.96, blue: 0.93, alpha: 1).setFill(); r(220, 390, 470, 310, 44).fill(); r(180, 330, 550, 44, 22).fill()
    NSColor(srgbRed: 0.05, green: 0.30, blue: 0.29, alpha: 1).setFill(); r(572, 262, 256, 440, 66).fill()
    NSColor(srgbRed: 0.98, green: 0.70, blue: 0.29, alpha: 1).setFill(); r(600, 290, 200, 384, 42).fill()
    NSGraphicsContext.restoreGraphicsState()
    try! rep.representation(using: .png, properties: [:])!.write(to: URL(filePath: "\(out)/icon_\(pt)x\(pt)\(scale == 2 ? "@2x" : "").png"))
}
