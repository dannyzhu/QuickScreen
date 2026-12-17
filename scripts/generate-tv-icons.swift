#!/usr/bin/env swift
import AppKit
import CoreGraphics
import Foundation

// Option 1: 晴空流光蓝 · Skyline Azure Glass Android TV / Fire TV Icon & Banner Generator
private let bgTop: (CGFloat, CGFloat, CGFloat) = (0.220, 0.741, 0.973)     // #38BDF8
private let bgMid: (CGFloat, CGFloat, CGFloat) = (0.145, 0.561, 0.965)     // #258FF6
private let bgBottom: (CGFloat, CGFloat, CGFloat) = (0.145, 0.388, 0.922)  // #2563EB
private let glowSky: (CGFloat, CGFloat, CGFloat) = (0.729, 0.902, 0.992)   // #BAE6FD

func rgb(_ c: (CGFloat, CGFloat, CGFloat), alpha: CGFloat = 1.0) -> CGColor {
    CGColor(red: c.0, green: c.1, blue: c.2, alpha: alpha)
}

func makeContext(width: Int, height: Int, opaque: Bool = false) -> CGContext {
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let bitmapInfo = (opaque ? CGImageAlphaInfo.noneSkipLast : CGImageAlphaInfo.premultipliedLast).rawValue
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

func savePNG(_ image: CGImage, to url: URL) throws {
    try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(),
        withIntermediateDirectories: true
    )
    let rep = NSBitmapImageRep(cgImage: image)
    rep.size = NSSize(width: image.width, height: image.height)
    guard let data = rep.representation(using: .png, properties: [:]) else {
        fatalError("Failed to encode PNG for \(url.path)")
    }
    try data.write(to: url)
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
    let ctx = makeContext(width: size, height: size, opaque: true)
    let cs = CGColorSpaceCreateDeviceRGB()
    let s = CGFloat(size)

    let bgColors = [rgb(bgTop), rgb(bgMid), rgb(bgBottom)] as CFArray
    if let grad = CGGradient(colorsSpace: cs, colors: bgColors, locations: [0.0, 0.5, 1.0]) {
        ctx.drawLinearGradient(
            grad,
            start: CGPoint(x: s * 0.2, y: s),
            end: CGPoint(x: s * 0.8, y: 0),
            options: []
        )
    }

    let tvRect = CGRect(x: s * 0.16, y: s * 0.28, width: s * 0.68, height: s * 0.44)
    let tvPath = CGPath(roundedRect: tvRect, cornerWidth: s * 0.06, cornerHeight: s * 0.06, transform: nil)
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -s * 0.02),
        blur: s * 0.05,
        color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.22)
    )
    ctx.addPath(tvPath)
    ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.92))
    ctx.fillPath()
    ctx.restoreGState()
    return ctx.makeImage()!
}

func drawText(
    _ text: String,
    font: NSFont,
    color: NSColor,
    in rect: CGRect,
    shadowColor: NSColor? = nil,
    alignment: NSTextAlignment = .left,
    ctx: CGContext
) {
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
    let para = NSMutableParagraphStyle()
    para.alignment = alignment
    var attrs: [NSAttributedString.Key: Any] = [
        .font: font,
        .foregroundColor: color,
        .paragraphStyle: para,
    ]
    if let sc = shadowColor {
        let sh = NSShadow()
        sh.shadowColor = sc
        sh.shadowOffset = NSSize(width: 0, height: -2)
        sh.shadowBlurRadius = 6
        attrs[.shadow] = sh
    }
    NSAttributedString(string: text, attributes: attrs).draw(in: rect)
    NSGraphicsContext.restoreGraphicsState()
}

func renderFullBleedSquare(source: CGImage, pixelSize: Int) -> CGImage {
    let ctx = makeContext(width: pixelSize, height: pixelSize, opaque: true)
    let rect = CGRect(x: 0, y: 0, width: pixelSize, height: pixelSize)
    ctx.setFillColor(rgb(bgMid))
    ctx.fill(rect)
    drawAspectFill(source, in: rect, zoom: 1.05, ctx: ctx)
    return ctx.makeImage()!
}

func renderCircularIcon(source: CGImage, pixelSize: Int) -> CGImage {
    let ctx = makeContext(width: pixelSize, height: pixelSize, opaque: false)
    let rect = CGRect(x: 0, y: 0, width: pixelSize, height: pixelSize)
    let circlePath = CGPath(ellipseIn: rect, transform: nil)
    ctx.addPath(circlePath)
    ctx.clip()
    ctx.setFillColor(rgb(bgMid))
    ctx.fill(rect)
    drawAspectFill(source, in: rect, zoom: 1.05, ctx: ctx)
    return ctx.makeImage()!
}

func renderTVBannerMaster(source: CGImage) -> CGImage {
    let w = 640
    let h = 360
    let ctx = makeContext(width: w, height: h, opaque: true)
    let cs = CGColorSpaceCreateDeviceRGB()

    // 1. Bright full-bleed 16:9 Skyline Azure Glass gradient background
    let bgColors = [rgb(bgTop), rgb(bgMid), rgb(bgBottom)] as CFArray
    if let grad = CGGradient(colorsSpace: cs, colors: bgColors, locations: [0.0, 0.55, 1.0]) {
        ctx.drawLinearGradient(
            grad,
            start: CGPoint(x: 0, y: CGFloat(h)),
            end: CGPoint(x: CGFloat(w), y: 0),
            options: []
        )
    }

    // 2. Smooth ambient glow on left & subtle top-right radiance (startRadius: 0 avoids ring artifacts)
    let glowColors = [rgb(glowSky, alpha: 0.36), rgb(glowSky, alpha: 0.0)] as CFArray
    if let rg = CGGradient(colorsSpace: cs, colors: glowColors, locations: [0.0, 1.0]) {
        ctx.drawRadialGradient(
            rg,
            startCenter: CGPoint(x: 170, y: 185),
            startRadius: 0,
            endCenter: CGPoint(x: 170, y: 185),
            endRadius: 210,
            options: []
        )
        ctx.drawRadialGradient(
            rg,
            startCenter: CGPoint(x: 540, y: 310),
            startRadius: 0,
            endCenter: CGPoint(x: 540, y: 310),
            endRadius: 230,
            options: []
        )
    }

    // 3. Left emblem rounded squircle tile (208x208)
    let tileRect = CGRect(x: 52, y: 76, width: 208, height: 208)
    let tilePath = CGPath(roundedRect: tileRect, cornerWidth: 46, cornerHeight: 46, transform: nil)
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -10),
        blur: 24,
        color: CGColor(red: 0.04, green: 0.08, blue: 0.18, alpha: 0.28)
    )
    ctx.addPath(tilePath)
    ctx.setFillColor(rgb(bgMid))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(tilePath)
    ctx.clip()
    drawAspectFill(source, in: tileRect, zoom: 1.05, ctx: ctx)
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(CGPath(roundedRect: tileRect.insetBy(dx: 1, dy: 1), cornerWidth: 45, cornerHeight: 45, transform: nil))
    ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.45))
    ctx.setLineWidth(2.0)
    ctx.strokePath()
    ctx.restoreGState()

    // 4. Crisp 10-foot TV typography on right side
    let titleColor = NSColor.white
    let subtitleColor = NSColor(white: 1.0, alpha: 0.90)
    let textShadow = NSColor(white: 0.0, alpha: 0.22)

    drawText(
        "QuickScreen",
        font: NSFont.systemFont(ofSize: 48, weight: .bold),
        color: titleColor,
        in: CGRect(x: 292, y: 186, width: 325, height: 64),
        shadowColor: textShadow,
        ctx: ctx
    )

    drawText(
        "4K 无线投屏 · 扩展副屏",
        font: NSFont.systemFont(ofSize: 21, weight: .medium),
        color: subtitleColor,
        in: CGRect(x: 294, y: 146, width: 320, height: 34),
        shadowColor: textShadow,
        ctx: ctx
    )

    // 5. Sleek capability pill
    let pillRect = CGRect(x: 294, y: 94, width: 244, height: 34)
    let pillPath = CGPath(roundedRect: pillRect, cornerWidth: 17, cornerHeight: 17, transform: nil)
    ctx.saveGState()
    ctx.addPath(pillPath)
    ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.20))
    ctx.fillPath()
    ctx.addPath(pillPath)
    ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.35))
    ctx.setLineWidth(1.2)
    ctx.strokePath()
    ctx.restoreGState()

    drawText(
        "AirPlay  ·  Direct  ·  DLNA",
        font: NSFont.systemFont(ofSize: 13.5, weight: .semibold),
        color: NSColor.white,
        in: CGRect(x: 294, y: 97, width: 244, height: 24),
        alignment: .center,
        ctx: ctx
    )

    return ctx.makeImage()!
}

func scaleImage(_ image: CGImage, width: Int, height: Int, opaque: Bool) -> CGImage {
    if image.width == width && image.height == height {
        return image
    }
    let ctx = makeContext(width: width, height: height, opaque: opaque)
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    return ctx.makeImage()!
}

let scriptURL = URL(fileURLWithPath: #filePath).standardizedFileURL
let repoRoot = scriptURL.deletingLastPathComponent().deletingLastPathComponent()

let artworkURL: URL = CommandLine.arguments.count >= 2
    ? URL(fileURLWithPath: CommandLine.arguments[1]).standardizedFileURL
    : repoRoot.appendingPathComponent("macos/Resources/AppIconArtwork.png")

let resDir: URL = CommandLine.arguments.count >= 3
    ? URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true).standardizedFileURL
    : repoRoot.appendingPathComponent("android-tv/app/src/main/res", isDirectory: true)

let sourceImage: CGImage
if let loaded = loadCGImage(at: artworkURL) {
    print("Loaded Skyline Azure artwork from \(artworkURL.path) (\(loaded.width)x\(loaded.height))")
    sourceImage = loaded
} else {
    fputs("Warning: \(artworkURL.path) not found; using Skyline Azure Glass fallback\n", stderr)
    sourceImage = renderSkylineAzureFallback()
}

// 1. Launcher square (full-bleed opaque) and round (circular masked) mipmaps
let mipmapSpecs: [(String, Int)] = [
    ("mipmap-mdpi", 48),
    ("mipmap-hdpi", 72),
    ("mipmap-xhdpi", 96),
    ("mipmap-xxhdpi", 144),
    ("mipmap-xxxhdpi", 192),
]

for (bucket, px) in mipmapSpecs {
    let dir = resDir.appendingPathComponent(bucket, isDirectory: true)
    let square = renderFullBleedSquare(source: sourceImage, pixelSize: px)
    let round = renderCircularIcon(source: sourceImage, pixelSize: px)
    try savePNG(square, to: dir.appendingPathComponent("ic_launcher.png"))
    try savePNG(round, to: dir.appendingPathComponent("ic_launcher_round.png"))
}

// 2. 16:9 Android TV / Fire TV banners
let bannerMaster = renderTVBannerMaster(source: sourceImage)
let bannerSpecs: [(String, Int, Int)] = [
    ("drawable-mdpi", 160, 90),
    ("drawable-hdpi", 240, 135),
    ("drawable-xhdpi", 320, 180),
    ("drawable-xxhdpi", 480, 270),
    ("drawable-xxxhdpi", 640, 360),
]

for (bucket, w, h) in bannerSpecs {
    let dir = resDir.appendingPathComponent(bucket, isDirectory: true)
    let scaled = scaleImage(bannerMaster, width: w, height: h, opaque: true)
    try savePNG(scaled, to: dir.appendingPathComponent("tv_banner.png"))
}

print("Generated \(mipmapSpecs.count * 2) launcher icons and \(bannerSpecs.count) TV banners in \(resDir.path)")
