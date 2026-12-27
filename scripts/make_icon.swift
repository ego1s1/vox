import AppKit
import Foundation

func renderIcon(size: Int) -> Data {
    let s = CGFloat(size)
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: size,
        pixelsHigh: size,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )!
    rep.size = NSSize(width: s, height: s)

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let ctx = NSGraphicsContext.current!.cgContext

    // macOS standard icon inset + squircle-like rounded rect
    let pad = s * 0.098
    let rect = CGRect(x: pad, y: pad, width: s - 2 * pad, height: s - 2 * pad)
    let radius = rect.width * 0.225
    let path = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)

    // Subtle drop shadow
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -s * 0.018),
        blur: s * 0.035,
        color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.42)
    )
    ctx.addPath(path)
    ctx.setFillColor(CGColor(red: 0.07, green: 0.08, blue: 0.11, alpha: 1.0))
    ctx.fillPath()
    ctx.restoreGState()

    // Deep obsidian-charcoal vertical gradient inside squircle
    ctx.saveGState()
    ctx.addPath(path)
    ctx.clip()

    let cs = CGColorSpaceCreateDeviceRGB()
    let bgGrad = CGGradient(
        colorsSpace: cs,
        colors: [
            CGColor(red: 0.14, green: 0.15, blue: 0.19, alpha: 1.0),
            CGColor(red: 0.06, green: 0.07, blue: 0.09, alpha: 1.0),
        ] as CFArray,
        locations: [0.0, 1.0]
    )!
    ctx.drawLinearGradient(
        bgGrad,
        start: CGPoint(x: s * 0.5, y: rect.maxY),
        end: CGPoint(x: s * 0.5, y: rect.minY),
        options: []
    )

    // Soft radial ambient glow behind waveform
    let glowGrad = CGGradient(
        colorsSpace: cs,
        colors: [
            CGColor(red: 1.0, green: 0.36, blue: 0.24, alpha: 0.28),
            CGColor(red: 1.0, green: 0.36, blue: 0.24, alpha: 0.0),
        ] as CFArray,
        locations: [0.0, 1.0]
    )!
    ctx.drawRadialGradient(
        glowGrad,
        startCenter: CGPoint(x: s * 0.5, y: s * 0.5),
        startRadius: 0,
        endCenter: CGPoint(x: s * 0.5, y: s * 0.5),
        endRadius: rect.width * 0.48,
        options: []
    )

    // Crisp 1px top highlight rim
    ctx.addPath(path)
    ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.14))
    ctx.setLineWidth(max(1.0, s * 0.008))
    ctx.strokePath()

    // 5 symmetrical voice waveform pill bars (center bar accented coral-red)
    let heights: [CGFloat] = [0.22, 0.44, 0.62, 0.44, 0.22]
    let barW = rect.width * 0.088
    let gap = rect.width * 0.062
    let totalW = CGFloat(heights.count) * barW + CGFloat(heights.count - 1) * gap
    let startX = (s - totalW) * 0.5

    for (i, hFrac) in heights.enumerated() {
        let bh = rect.height * hFrac
        let bx = startX + CGFloat(i) * (barW + gap)
        let by = (s - bh) * 0.5
        let bRect = CGRect(x: bx, y: by, width: barW, height: bh)
        let bPath = CGPath(roundedRect: bRect, cornerWidth: barW * 0.5, cornerHeight: barW * 0.5, transform: nil)

        ctx.saveGState()
        ctx.addPath(bPath)
        ctx.clip()

        let barColors: [CGColor] = (i == 2)
            ? [
                CGColor(red: 1.0, green: 0.48, blue: 0.32, alpha: 1.0),
                CGColor(red: 0.96, green: 0.25, blue: 0.22, alpha: 1.0),
            ]
            : [
                CGColor(red: 0.98, green: 0.98, blue: 1.0, alpha: 1.0),
                CGColor(red: 0.80, green: 0.83, blue: 0.89, alpha: 1.0),
            ]
        let barGrad = CGGradient(colorsSpace: cs, colors: barColors as CFArray, locations: [0.0, 1.0])!
        ctx.drawLinearGradient(
            barGrad,
            start: CGPoint(x: bx, y: bRect.maxY),
            end: CGPoint(x: bx, y: bRect.minY),
            options: []
        )
        ctx.restoreGState()
    }

    ctx.restoreGState()
    NSGraphicsContext.restoreGraphicsState()

    return rep.representation(using: .png, properties: [:])!
}

let outPath = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "AppIcon.icns"
let tmpDir = URL(fileURLWithPath: NSTemporaryDirectory())
    .appendingPathComponent("VoxIcon-\(ProcessInfo.processInfo.processIdentifier).iconset")
try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmpDir) }

let specs: [(String, Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024),
]

for (name, px) in specs {
    try renderIcon(size: px).write(to: tmpDir.appendingPathComponent(name))
}

let proc = Process()
proc.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
proc.arguments = ["-c", "icns", tmpDir.path, "-o", outPath]
try proc.run()
proc.waitUntilExit()
if proc.terminationStatus != 0 {
    fputs("iconutil failed with status \(proc.terminationStatus)\n", stderr)
    exit(1)
}
print("generated \(outPath)")
