import AppKit

// Run from the repository root with: swift scripts/icon.swift
let folder = URL(fileURLWithPath: "out/Relay.iconset")
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
for points in [16, 32, 128, 256, 512] {
    for scale in 1...2 {
        let size = points * scale
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0)!
        let context = NSGraphicsContext(bitmapImageRep: bitmap)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.cgContext.scaleBy(x: CGFloat(size)/1024, y: CGFloat(size)/1024)
        let shape = NSBezierPath(roundedRect: NSRect(x: 90, y: 90, width: 844, height: 844), xRadius: 195, yRadius: 195)
        NSGradient(starting: NSColor(srgbRed: 0.14, green: 0.24, blue: 0.3, alpha: 1),
                   ending: NSColor(srgbRed: 0.035, green: 0.06, blue: 0.10, alpha: 1))!.draw(in: shape, angle: -90)
        NSColor.white.withAlphaComponent(0.16).setStroke()
        shape.lineWidth = 5
        shape.stroke()
        let heights: [CGFloat] = [136, 330, 536, 284, 456, 226, 108]
        for (i, h) in heights.enumerated() {
            let x = CGFloat(i - 3) * 91 + 512
            let bar = NSBezierPath(roundedRect: NSRect(x: x - 29, y: 512 - h/2, width: 58, height: h),
                                   xRadius: 29, yRadius: 29)
            let hue = 0.43 + CGFloat(i) * 0.019
            NSColor(calibratedHue: hue, saturation: 0.53, brightness: 0.98, alpha: 1).setFill()
            bar.fill()
        }
        NSGraphicsContext.restoreGraphicsState()
        let suffix = scale == 2 ? "@2x" : ""
        let name = "icon_\(points)x\(points)\(suffix).png"
        try bitmap.representation(using: .png, properties: [:])!.write(to: folder.appendingPathComponent(name))
    }
}
let proc = Process()
proc.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
proc.arguments = ["-c", "icns", folder.path, "-o", "Resources/Relay.icns"]
try proc.run()
proc.waitUntilExit()
exit(proc.terminationStatus)
