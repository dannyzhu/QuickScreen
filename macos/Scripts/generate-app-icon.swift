#!/usr/bin/env swift
import AppKit
import CoreGraphics
import Foundation

guard CommandLine.arguments.count == 2 || CommandLine.arguments.count == 3 else {
    fputs("Usage: generate-app-icon.swift <output-iconset-dir> [artwork-png]\n", stderr)
    exit(1)
}

let outputDir = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)

// Option 1: 晴空流光蓝 · Skyline Azure Glass palette
private let bgTop: (CGFloat, CGFloat, CGFloat) = (0.220, 0.741, 0.973)     // #38BDF8
private let bgMid: (CGFloat, CGFloat, CGFloat) = (0.145, 0.561, 0.965)     // #258FF6
private let bgBottom: (CGFloat, CGFloat, CGFloat) = (0.145, 0.388, 0.922)  // #2563EB
private let glowSky: (CGFloat, CGFloat, CGFloat) = (0.729, 0.902, 0.992)   // #BAE6FD

func rgb(_ c: (CGFloat, CGFloat, CGFloat), alpha: CGFloat = 1.0) -> CGColor {
    CGColor(red: c.0, green: c.1, blue: c.2, alpha: alpha)
}

func makeContext(width: Int, height: Int) -> CGContext {
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
    guard let ctx = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: bitmapInfo
    ) else {
        fatalError("Failed to create CGContext \(width)x\(height)")
    }
    ctx.interpolationQuality = .high
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    return ctx
}

func loadCGImage(at url: URL) -> CGImage? {
    guard FileManager.default.fileExists(atPath: url.path),
          let nsImage = NSImage(contentsOf: url)
    else {
        return nil
    }
    var rect = CGRect(origin: .zero, size: nsImage.size)
    return nsImage.cgImage(forProposedRect: &rect, context: nil, hints: nil)
}

func drawAspectFill(_ image: CGImage, in rect: CGRect, zoom: CGFloat, ctx: CGContext) {
    let iw = CGFloat(image.width)
    let ih = CGFloat(image.height)
    let scale = max(rect.width / iw, rect.height / ih) * zoom
    let drawW = iw * scale
    let drawH = ih * scale
    let drawRect = CGRect(
        x: rect.midX - drawW / 2.0,
        y: rect.midY - drawH / 2.0,
        width: drawW,
        height: drawH
    )
    ctx.draw(image, in: drawRect)
}

func renderSkylineAzureFallback(size: Int = 1024) -> CGImage {
    let ctx = makeContext(width: size, height: size)
    let cs = CGColorSpaceCreateDeviceRGB()
    let s = CGFloat(size)

    // Bright Skyline Azure Glass gradient (#38BDF8 -> #258FF6 -> #2563EB)
    let bgColors = [rgb(bgTop), rgb(bgMid), rgb(bgBottom)] as CFArray
    if let grad = CGGradient(colorsSpace: cs, colors: bgColors, locations: [0.0, 0.5, 1.0]) {
        ctx.drawLinearGradient(
            grad,
            start: CGPoint(x: s * 0.25, y: s),
            end: CGPoint(x: s * 0.75, y: 0),
            options: []
        )
    }

    // Soft sky-blue ambient radiance
    let glowColors = [rgb(glowSky, alpha: 0.42), rgb(glowSky, alpha: 0.0)] as CFArray
    if let glowGrad = CGGradient(colorsSpace: cs, colors: glowColors, locations: [0.0, 1.0]) {
        ctx.drawRadialGradient(
            glowGrad,
            startCenter: CGPoint(x: s * 0.5, y: s * 0.56),
            startRadius: 0,
            endCenter: CGPoint(x: s * 0.5, y: s * 0.56),
            endRadius: s * 0.48,
            options: []
        )
    }

    // Dual floating frosted-glass displays fallback
    let backRect = CGRect(x: s * 0.16, y: s * 0.49, width: s * 0.34, height: s * 0.23)
    let frontRect = CGRect(x: s * 0.31, y: s * 0.27, width: s * 0.54, height: s * 0.37)

    for (rect, corner, fillAlpha) in [
        (backRect, s * 0.032, CGFloat(0.62)),
        (frontRect, s * 0.040, CGFloat(0.82)),
    ] {
        let path = CGPath(roundedRect: rect, cornerWidth: corner, cornerHeight: corner, transform: nil)
        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: -s * 0.02),
            blur: s * 0.04,
            color: CGColor(red: 0.05, green: 0.15, blue: 0.40, alpha: 0.26)
        )
        ctx.addPath(path)
        ctx.setFillColor(CGColor(red: 0.90, green: 0.96, blue: 1.0, alpha: fillAlpha))
        ctx.fillPath()
        ctx.restoreGState()

        ctx.saveGState()
        ctx.addPath(path)
        ctx.setStrokeColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.85))
        ctx.setLineWidth(s * 0.012)
        ctx.strokePath()
        ctx.restoreGState()
    }

    return ctx.makeImage()!
}

func resolveArtworkURL() -> URL {
    if CommandLine.arguments.count == 3 {
        return URL(fileURLWithPath: CommandLine.arguments[2]).standardizedFileURL
    }
    let scriptURL = URL(fileURLWithPath: #filePath).standardizedFileURL
    let candidate = scriptURL
        .deletingLastPathComponent()
        .appendingPathComponent("../Resources/AppIconArtwork.png")
        .standardizedFileURL
    if FileManager.default.fileExists(atPath: candidate.path) {
        return candidate
    }
    let argvURL = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
    return argvURL
        .deletingLastPathComponent()
        .appendingPathComponent("../Resources/AppIconArtwork.png")
        .standardizedFileURL
}

func renderMasterIcon(source: CGImage) -> CGImage {
    let ctx = makeContext(width: 1024, height: 1024)
    let cs = CGColorSpaceCreateDeviceRGB()

    // Apple HIG macOS icon grid: 824x824 squircle centered in transparent 1024x1024 canvas
    let iconRect = CGRect(x: 100, y: 100, width: 824, height: 824)
    let cornerRadius: CGFloat = 186
    let squirclePath = CGPath(roundedRect: iconRect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)

    // 1. Soft outer elevation drop shadow on transparent canvas
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -18),
        blur: 32,
        color: CGColor(red: 0.05, green: 0.10, blue: 0.20, alpha: 0.34)
    )
    ctx.addPath(squirclePath)
    ctx.setFillColor(rgb(bgMid))
    ctx.fillPath()
    ctx.restoreGState()

    // 2. Clipped 1.05x full-bleed aspect-fill Skyline Azure Glass artwork
    ctx.saveGState()
    ctx.addPath(squirclePath)
    ctx.clip()
    drawAspectFill(source, in: iconRect, zoom: 1.05, ctx: ctx)

    // Subtle top specular glass sheen
    let sheenColors = [
        CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.16),
        CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.0),
    ] as CFArray
    if let sheenGrad = CGGradient(colorsSpace: cs, colors: sheenColors, locations: [0.0, 1.0]) {
        ctx.drawLinearGradient(
            sheenGrad,
            start: CGPoint(x: 512, y: 924),
            end: CGPoint(x: 512, y: 740),
            options: []
        )
    }
    ctx.restoreGState()

    // 3. Crisp 3px white inner specular rim
    ctx.saveGState()
    let rimRect = iconRect.insetBy(dx: 2, dy: 2)
    let rimPath = CGPath(roundedRect: rimRect, cornerWidth: cornerRadius - 2, cornerHeight: cornerRadius - 2, transform: nil)
    ctx.addPath(rimPath)
    ctx.setStrokeColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.32))
    ctx.setLineWidth(3.0)
    ctx.strokePath()
    ctx.restoreGState()

    guard let cgImage = ctx.makeImage() else {
        fatalError("Failed to create master CGImage")
    }
    return cgImage
}

func encodeDownsampledPNG(master: CGImage, pixelSize: Int) -> Data {
    let targetImage: CGImage
    if pixelSize == master.width && pixelSize == master.height {
        targetImage = master
    } else {
        let ctx = makeContext(width: pixelSize, height: pixelSize)
        ctx.draw(master, in: CGRect(x: 0, y: 0, width: pixelSize, height: pixelSize))
        guard let scaled = ctx.makeImage() else {
            fatalError("Failed to downsample icon to \(pixelSize)x\(pixelSize)")
        }
        targetImage = scaled
    }

    let rep = NSBitmapImageRep(cgImage: targetImage)
    rep.size = NSSize(width: pixelSize, height: pixelSize)
    guard let pngData = rep.representation(using: .png, properties: [:]) else {
        fatalError("Failed to encode PNG at \(pixelSize)px")
    }
    return pngData
}

let artworkURL = resolveArtworkURL()
let sourceImage: CGImage
if let loaded = loadCGImage(at: artworkURL) {
    print("Loaded Option 1 Skyline Azure artwork from \(artworkURL.path) (\(loaded.width)x\(loaded.height))")
    sourceImage = loaded
} else {
    fputs("Warning: \(artworkURL.path) not found; using Skyline Azure Glass fallback\n", stderr)
    sourceImage = renderSkylineAzureFallback()
}

let masterIcon = renderMasterIcon(source: sourceImage)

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
    let data = encodeDownsampledPNG(master: masterIcon, pixelSize: px)
    let url = outputDir.appendingPathComponent(filename)
    try data.write(to: url)
}
print("Generated \(specs.count) iconset PNGs in \(outputDir.path)")
