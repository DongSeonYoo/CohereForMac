import AppKit
import Foundation

guard CommandLine.arguments.count >= 2 else {
    fputs("Usage: generate_icon.swift <output_iconset_dir>\n", stderr)
    exit(1)
}

let outDir = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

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

    // macOS icon padding (~10%) and continuous squircle-like rounded rect
    let inset = s * 0.085
    let rect = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let radius = rect.width * 0.225
    let bgPath = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)

    // Deep forest-emerald to obsidian gradient (Cohere brand vibe)
    let colors = [
        NSColor(calibratedRed: 0.16, green: 0.44, blue: 0.36, alpha: 1.0).cgColor,
        NSColor(calibratedRed: 0.08, green: 0.18, blue: 0.17, alpha: 1.0).cgColor,
        NSColor(calibratedRed: 0.06, green: 0.09, blue: 0.12, alpha: 1.0).cgColor,
    ] as CFArray
    let grad = CGGradient(
        colorsSpace: CGColorSpaceCreateDeviceRGB(),
        colors: colors,
        locations: [0.0, 0.55, 1.0]
    )!

    ctx.saveGState()
    bgPath.addClip()
    ctx.drawLinearGradient(
        grad,
        start: CGPoint(x: rect.minX, y: rect.maxY),
        end: CGPoint(x: rect.maxX, y: rect.minY),
        options: []
    )
    ctx.restoreGState()

    // Subtle glossy inner rim
    NSColor.white.withAlphaComponent(0.18).setStroke()
    bgPath.lineWidth = max(1.0, s * 0.012)
    bgPath.stroke()

    // Draw sleek rounded caption card in center
    let cardW = rect.width * 0.66
    let cardH = rect.height * 0.44
    let cardRect = CGRect(
        x: rect.midX - cardW / 2,
        y: rect.midY - cardH / 2 + rect.height * 0.02,
        width: cardW,
        height: cardH
    )
    let cardPath = NSBezierPath(roundedRect: cardRect, xRadius: cardH * 0.24, yRadius: cardH * 0.24)
    NSColor.white.withAlphaComponent(0.13).setFill()
    cardPath.fill()
    NSColor.white.withAlphaComponent(0.28).setStroke()
    cardPath.lineWidth = max(1.0, s * 0.01)
    cardPath.stroke()

    // Draw crisp subtitle lines inside the card (two lines + warm coral/mint accent dot)
    let barH = cardH * 0.145
    let padX = cardW * 0.13
    let line1Rect = CGRect(
        x: cardRect.minX + padX,
        y: cardRect.midY + barH * 0.35,
        width: cardW - padX * 2,
        height: barH
    )
    let line2Rect = CGRect(
        x: cardRect.minX + padX,
        y: cardRect.midY - barH * 1.45,
        width: (cardW - padX * 2) * 0.68,
        height: barH
    )

    NSColor.white.withAlphaComponent(0.95).setFill()
    NSBezierPath(roundedRect: line1Rect, xRadius: barH / 2, yRadius: barH / 2).fill()

    NSColor(calibratedRed: 0.48, green: 0.94, blue: 0.78, alpha: 0.95).setFill()
    NSBezierPath(roundedRect: line2Rect, xRadius: barH / 2, yRadius: barH / 2).fill()

    // Subtle live pulse dot to the right of line 2
    let dotD = barH * 1.05
    let dotRect = CGRect(
        x: line2Rect.maxX + barH * 0.65,
        y: line2Rect.midY - dotD / 2,
        width: dotD,
        height: dotD
    )
    NSColor(calibratedRed: 0.99, green: 0.62, blue: 0.42, alpha: 0.98).setFill()
    NSBezierPath(ovalIn: dotRect).fill()

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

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
    let data = renderIcon(size: px)
    try data.write(to: outDir.appendingPathComponent(name))
}
