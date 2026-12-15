// Draws the app icon and writes it as an asset catalog icon set.
// Usage: swift scripts/make-icon.swift App/Assets.xcassets/AppIcon.appiconset
import AppKit

let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "AppIcon.appiconset"
try FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)

func draw(_ pixels: Int) -> Data {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4,
        hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
    )!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let ctx = NSGraphicsContext.current!.cgContext
    let s = CGFloat(pixels)
    ctx.scaleBy(x: s / 1024, y: s / 1024)

    // Rounded tile with the margin macOS icons leave around themselves.
    let tile = CGRect(x: 100, y: 100, width: 824, height: 824)
    let shape = CGPath(roundedRect: tile, cornerWidth: 185, cornerHeight: 185, transform: nil)
    ctx.addPath(shape)
    ctx.clip()
    let colors = [NSColor(red: 0.17, green: 0.18, blue: 0.20, alpha: 1).cgColor, NSColor(red: 0.09, green: 0.09, blue: 0.10, alpha: 1).cgColor]
    let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(gradient, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])

    let center = CGPoint(x: 512, y: 512)
    // Each ring: (inner radius, outer radius, slices as (start, end) fractions of the circle).
    let rings: [(CGFloat, CGFloat, [(Double, Double)])] = [
        (112, 196, [(0.00, 0.42), (0.42, 0.66), (0.66, 0.82), (0.82, 0.93), (0.93, 1.00)]),
        (204, 276, [(0.00, 0.20), (0.20, 0.34), (0.42, 0.55), (0.55, 0.62), (0.66, 0.76), (0.82, 0.89)]),
        (284, 346, [(0.00, 0.11), (0.11, 0.17), (0.20, 0.29), (0.42, 0.50), (0.66, 0.72)]),
        (354, 396, [(0.00, 0.06), (0.20, 0.25), (0.42, 0.46)]),
    ]
    for (depth, ring) in rings.enumerated() {
        for (a, b) in ring.2 {
            let mid = (a + b) / 2
            let hue = (0.57 + 0.86 * mid).truncatingRemainder(dividingBy: 1)
            let color = NSColor(hue: hue, saturation: 0.62 - Double(depth) * 0.07, brightness: 0.96, alpha: 1)
            // Clockwise from twelve o'clock, with a small gap between slices.
            let gap = 0.0035
            let start = CGFloat.pi / 2 - CGFloat(a + gap) * 2 * .pi
            let end = CGFloat.pi / 2 - CGFloat(b - gap) * 2 * .pi
            let path = CGMutablePath()
            path.addArc(center: center, radius: ring.1, startAngle: start, endAngle: end, clockwise: true)
            path.addArc(center: center, radius: ring.0, startAngle: end, endAngle: start, clockwise: false)
            path.closeSubpath()
            ctx.addPath(path)
            ctx.setFillColor(color.cgColor)
            ctx.fillPath()
        }
    }
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

var images: [[String: String]] = []
for (points, scale) in [(16, 1), (16, 2), (32, 1), (32, 2), (128, 1), (128, 2), (256, 1), (256, 2), (512, 1), (512, 2)] {
    let name = "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"
    try draw(points * scale).write(to: URL(fileURLWithPath: out + "/" + name))
    images.append(["idiom": "mac", "size": "\(points)x\(points)", "scale": "\(scale)x", "filename": name])
}
let contents: [String: Any] = ["images": images, "info": ["version": 1, "author": "xcode"]]
try JSONSerialization.data(withJSONObject: contents, options: [.prettyPrinted, .sortedKeys])
    .write(to: URL(fileURLWithPath: out + "/Contents.json"))
print("wrote \(images.count) icons to \(out)")
