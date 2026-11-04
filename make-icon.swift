// Draws the app icon (a TV with a landscape photo) and writes AppIcon.iconset PNGs.
import AppKit

func render(_ size: CGFloat) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size),
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = size / 1024
    // Rounded background.
    let bg = NSBezierPath(roundedRect: NSRect(x: 100 * s, y: 100 * s, width: 824 * s, height: 824 * s),
                          xRadius: 185 * s, yRadius: 185 * s)
    NSGradient(colors: [NSColor(red: 0.13, green: 0.15, blue: 0.22, alpha: 1),
                        NSColor(red: 0.05, green: 0.06, blue: 0.09, alpha: 1)])!.draw(in: bg, angle: -90)
    // TV body and stand.
    NSColor(white: 0.85, alpha: 1).setFill()
    NSBezierPath(roundedRect: NSRect(x: 190 * s, y: 330 * s, width: 644 * s, height: 420 * s),
                 xRadius: 34 * s, yRadius: 34 * s).fill()
    NSBezierPath(roundedRect: NSRect(x: 412 * s, y: 250 * s, width: 200 * s, height: 30 * s),
                 xRadius: 12 * s, yRadius: 12 * s).fill()
    NSBezierPath(rect: NSRect(x: 497 * s, y: 275 * s, width: 30 * s, height: 60 * s)).fill()
    // Screen: sunset sky, sun and hills.
    let screen = NSRect(x: 214 * s, y: 354 * s, width: 596 * s, height: 372 * s)
    NSGraphicsContext.saveGraphicsState()
    NSBezierPath(roundedRect: screen, xRadius: 16 * s, yRadius: 16 * s).addClip()
    NSGradient(colors: [NSColor(red: 0.98, green: 0.62, blue: 0.30, alpha: 1),
                        NSColor(red: 0.36, green: 0.42, blue: 0.80, alpha: 1)])!.draw(in: screen, angle: 90)
    NSColor(red: 1.0, green: 0.88, blue: 0.55, alpha: 1).setFill()
    NSBezierPath(ovalIn: NSRect(x: 560 * s, y: 520 * s, width: 120 * s, height: 120 * s)).fill()
    let hills = NSBezierPath()
    hills.move(to: NSPoint(x: 214 * s, y: 354 * s))
    hills.line(to: NSPoint(x: 214 * s, y: 470 * s))
    hills.curve(to: NSPoint(x: 520 * s, y: 450 * s), controlPoint1: NSPoint(x: 320 * s, y: 560 * s),
                controlPoint2: NSPoint(x: 420 * s, y: 540 * s))
    hills.curve(to: NSPoint(x: 810 * s, y: 500 * s), controlPoint1: NSPoint(x: 620 * s, y: 380 * s),
                controlPoint2: NSPoint(x: 720 * s, y: 420 * s))
    hills.line(to: NSPoint(x: 810 * s, y: 354 * s))
    hills.close()
    NSColor(red: 0.12, green: 0.30, blue: 0.22, alpha: 1).setFill()
    hills.fill()
    NSGraphicsContext.restoreGraphicsState()
    NSGraphicsContext.restoreGraphicsState()
    return rep
}

let dir = CommandLine.arguments[1]
try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let px = CGFloat(base * scale)
        let name = scale == 1 ? "icon_\(base)x\(base).png" : "icon_\(base)x\(base)@2x.png"
        try! render(px).representation(using: .png, properties: [:])!
            .write(to: URL(fileURLWithPath: "\(dir)/\(name)"))
    }
}
