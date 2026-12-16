#!/usr/bin/env swift
import AppKit
import CoreGraphics
import Foundation

guard CommandLine.arguments.count == 2 else {
    fputs("Usage: generate-app-icon.swift <output-iconset-dir>\n", stderr)
    exit(1)
}

let outputDir = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)

func makeContinuousRoundedRect(rect: CGRect, radius: CGFloat) -> CGPath {
    // Smooth superellipse-inspired rounded rect matching macOS squircle aesthetics
    return CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
}

func renderIcon(pixelSize: Int) -> Data {
    let size = CGFloat(pixelSize)
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue

    guard let ctx = CGContext(
        data: nil,
        width: pixelSize,
        height: pixelSize,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: bitmapInfo
    ) else {
        fatalError("Failed to create CGContext")
    }

    ctx.interpolationQuality = .high
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)

    // Normalize coordinate space to 1024x1024 (origin at bottom-left, CoreGraphics native)
    let scale = size / 1024.0
    ctx.scaleBy(x: scale, y: scale)

    // macOS App Icon HIG grid: 824x824 squircle centered in 1024x1024 canvas
    let iconRect = CGRect(x: 100, y: 100, width: 824, height: 824)
    let cornerRadius: CGFloat = 186
    let squirclePath = makeContinuousRoundedRect(rect: iconRect, radius: cornerRadius)

    // 1. Subtle outer elevation shadow
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -18),
        blur: 32,
        color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.42)
    )
    ctx.addPath(squirclePath)
    ctx.setFillColor(CGColor(red: 0.043, green: 0.055, blue: 0.078, alpha: 1.0))
    ctx.fillPath()
    ctx.restoreGState()

    // 2. Clip to squircle and paint obsidian slate background gradient
    ctx.saveGState()
    ctx.addPath(squirclePath)
    ctx.clip()

    let bgColors = [
        CGColor(red: 0.118, green: 0.161, blue: 0.239, alpha: 1.0), // #1e293d top
        CGColor(red: 0.071, green: 0.094, blue: 0.141, alpha: 1.0), // #121824 mid
        CGColor(red: 0.043, green: 0.055, blue: 0.082, alpha: 1.0), // #0b0e15 bottom
    ] as CFArray
    let bgLocations: [CGFloat] = [0.0, 0.52, 1.0]
    if let bgGradient = CGGradient(colorsSpace: colorSpace, colors: bgColors, locations: bgLocations) {
        ctx.drawLinearGradient(
            bgGradient,
            start: CGPoint(x: 512, y: 924),
            end: CGPoint(x: 512, y: 100),
            options: []
        )
    }

    // 3. Ambient sky-cyan radial glow behind the display
    let glowColors = [
        CGColor(red: 0.220, green: 0.741, blue: 0.973, alpha: 0.30), // #38bdf8
        CGColor(red: 0.008, green: 0.518, blue: 0.780, alpha: 0.12), // #0284c7
        CGColor(red: 0.008, green: 0.518, blue: 0.780, alpha: 0.0),
    ] as CFArray
    let glowLocations: [CGFloat] = [0.0, 0.45, 1.0]
    if let glowGradient = CGGradient(colorsSpace: colorSpace, colors: glowColors, locations: glowLocations) {
        ctx.drawRadialGradient(
            glowGradient,
            startCenter: CGPoint(x: 512, y: 580),
            startRadius: 20,
            endCenter: CGPoint(x: 512, y: 560),
            endRadius: 430,
            options: []
        )
    }

    // Subtle top specular highlight band inside squircle
    let sheenColors = [
        CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.12),
        CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.0),
    ] as CFArray
    if let sheenGradient = CGGradient(colorsSpace: colorSpace, colors: sheenColors, locations: [0.0, 1.0]) {
        ctx.drawLinearGradient(
            sheenGradient,
            start: CGPoint(x: 512, y: 924),
            end: CGPoint(x: 512, y: 740),
            options: []
        )
    }

    // 4. Display bezel (TV / monitor screen)
    let tvRect = CGRect(x: 242, y: 392, width: 540, height: 356)
    let tvCorner: CGFloat = 54
    let tvPath = makeContinuousRoundedRect(rect: tvRect, radius: tvCorner)

    // Display inner screen glass fill
    ctx.saveGState()
    ctx.addPath(tvPath)
    ctx.clip()
    let screenColors = [
        CGColor(red: 0.059, green: 0.161, blue: 0.259, alpha: 0.96), // #0f2942
        CGColor(red: 0.031, green: 0.086, blue: 0.157, alpha: 0.98), // #081628
    ] as CFArray
    if let screenGrad = CGGradient(colorsSpace: colorSpace, colors: screenColors, locations: [0.0, 1.0]) {
        ctx.drawLinearGradient(
            screenGrad,
            start: CGPoint(x: tvRect.minX, y: tvRect.maxY),
            end: CGPoint(x: tvRect.maxX, y: tvRect.minY),
            options: []
        )
    }
    // Subtle inner screen cyan halo behind cast chevron
    let innerGlowColors = [
        CGColor(red: 0.220, green: 0.741, blue: 0.973, alpha: 0.26),
        CGColor(red: 0.220, green: 0.741, blue: 0.973, alpha: 0.0),
    ] as CFArray
    if let innerGlow = CGGradient(colorsSpace: colorSpace, colors: innerGlowColors, locations: [0.0, 1.0]) {
        ctx.drawRadialGradient(
            innerGlow,
            startCenter: CGPoint(x: 512, y: 560),
            startRadius: 8,
            endCenter: CGPoint(x: 512, y: 560),
            endRadius: 210,
            options: []
        )
    }
    ctx.restoreGState()

    // 5. TV Stand (neck + sleek pill base, rendered in a single transparency layer before bezel stroke)
    ctx.saveGState()
    ctx.setAlpha(0.94)
    ctx.beginTransparencyLayer(auxiliaryInfo: nil)
    ctx.setStrokeColor(CGColor(red: 0.820, green: 0.871, blue: 0.929, alpha: 1.0))
    ctx.setLineWidth(30)
    ctx.setLineCap(.round)
    // Neck (stops cleanly at bezel bottom edge and base centerline)
    ctx.move(to: CGPoint(x: 512, y: 392))
    ctx.addLine(to: CGPoint(x: 512, y: 294))
    ctx.strokePath()
    // Base bar
    ctx.move(to: CGPoint(x: 382, y: 294))
    ctx.addLine(to: CGPoint(x: 642, y: 294))
    ctx.strokePath()
    ctx.endTransparencyLayer()
    ctx.restoreGState()

    // Display bezel outer stroke
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -8),
        blur: 18,
        color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.45)
    )
    ctx.addPath(tvPath)
    ctx.setStrokeColor(CGColor(red: 0.925, green: 0.953, blue: 0.984, alpha: 1.0)) // #ecf3fb
    ctx.setLineWidth(30)
    ctx.setLineJoin(.round)
    ctx.strokePath()
    ctx.restoreGState()

    // 6. Sky-Cyan Upward Cast Arrow + Signal Waves inside screen
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: 0),
        blur: 24,
        color: CGColor(red: 0.220, green: 0.741, blue: 0.973, alpha: 0.75)
    )
    ctx.setStrokeColor(CGColor(red: 0.290, green: 0.808, blue: 0.996, alpha: 1.0)) // bright #4acefe
    ctx.setLineWidth(36)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)

    // Bold upward chevron
    ctx.move(to: CGPoint(x: 414, y: 512))
    ctx.addLine(to: CGPoint(x: 512, y: 618))
    ctx.addLine(to: CGPoint(x: 610, y: 512))
    ctx.strokePath()

    // Crisp vertical stem rising into chevron
    ctx.setLineWidth(32)
    ctx.move(to: CGPoint(x: 512, y: 454))
    ctx.addLine(to: CGPoint(x: 512, y: 604))
    ctx.strokePath()

    // Subtle upper broadcast arc above chevron
    ctx.setStrokeColor(CGColor(red: 0.490, green: 0.882, blue: 1.0, alpha: 0.65))
    ctx.setLineWidth(18)
    ctx.addArc(
        center: CGPoint(x: 512, y: 590),
        radius: 92,
        startAngle: CGFloat.pi * 0.26,
        endAngle: CGFloat.pi * 0.74,
        clockwise: false
    )
    ctx.strokePath()
    ctx.restoreGState()

    // 7. Crisp inner squircle rim highlight
    let rimRect = iconRect.insetBy(dx: 2.5, dy: 2.5)
    let rimPath = makeContinuousRoundedRect(rect: rimRect, radius: cornerRadius - 2.5)
    ctx.addPath(rimPath)
    ctx.setStrokeColor(CGColor(red: 0.78, green: 0.87, blue: 0.98, alpha: 0.22))
    ctx.setLineWidth(5)
    ctx.strokePath()

    ctx.restoreGState() // end squircle clip

    guard let cgImage = ctx.makeImage() else {
        fatalError("Failed to create CGImage")
    }
    let rep = NSBitmapImageRep(cgImage: cgImage)
    rep.size = NSSize(width: pixelSize, height: pixelSize)
    guard let pngData = rep.representation(using: .png, properties: [:]) else {
        fatalError("Failed to encode PNG")
    }
    return pngData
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

for (filename, px) in specs {
    let data = renderIcon(pixelSize: px)
    let url = outputDir.appendingPathComponent(filename)
    try data.write(to: url)
}
print("Generated \(specs.count) iconset PNGs in \(outputDir.path)")
