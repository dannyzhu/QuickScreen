import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import ImageIO
import UniformTypeIdentifiers
import Foundation

enum ReceiverGuide {
    static func qr(_ url: URL) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(url.absoluteString.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let bounds = output.extent.insetBy(dx: -4, dy: -4)
        let image = output.composited(over: CIImage(color: .white).cropped(to: bounds))
            .transformed(by: .init(scaleX: 8, y: 8))
        return CIContext().createCGImage(image, from: image.extent)
    }

    static func page(name: String, code: String, airPlay: Bool) -> Data {
        let title = name.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
        return Data("""
        <!doctype html><html lang="zh"><meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <title>QuickScreen 投屏指引</title>
        <style>body{font:18px/1.7 system-ui;color:#edf5ff;background:#0d1d35;max-width:32em;padding:6vw;margin:auto;overflow-wrap:anywhere}b{color:#72dcff}</style>
        <h1>\(title)</h1><p>请先连接与接收端相同的局域网。</p>
        <p>在 QuickScreen 桌面端选择 <b>\(title)</b>\(code.isEmpty ? "" : "，或输入快连码 <b>\(code)</b>")，选择投屏模式并开始投屏。</p>
        \(airPlay ? "<p>iPhone 或 iPad 可打开控制中心，点按「屏幕镜像」并选择该设备。视频也可通过播放器内的 AirPlay 按钮投送。</p>" : "")
        </html>
        """.utf8)
    }
}

/// Only app-owned UUIDs enter the web library. Bookmarked paths never cross HTTP.
struct ReceiverMedia {
    // The bundled slides are read-only and never become uploaded gallery entries.
    static let landscapePhotos: [URL] = {
        #if SWIFT_PACKAGE
        let bundle = Bundle.module
        #else
        let bundle = Bundle(for: ReceiverWindow.self)
        #endif
        return ["alpine", "coast", "dunes"].compactMap { bundle.url(forResource: $0, withExtension: "jpg") }
    }()

    static func stockPreview(for line: String) -> Data? {
        guard let asset = landscapePhotos.first(where: { line == "GET /api/v1/media/thumbnail/\($0.lastPathComponent) HTTP/1.1" }),
              let bytes = try? Data(contentsOf: asset) else { return nil }
        return preview(bytes)
    }

    static let uploadLimit = 24 * 1024 * 1024
    private struct Index: Codable {
        var logo: UUID?
        var wallpapers = [UUID]()
        var all: Set<UUID> { Set(wallpapers + [logo].compactMap { $0 }) }
    }
    private var index: Index
    private let folder: URL
    init(directory: URL) {
        folder = directory.appendingPathComponent("media", isDirectory: true)
        index = (try? JSONDecoder().decode(Index.self, from: Data(contentsOf: folder.appendingPathComponent("index.json")))) ?? Index()
    }
    var logoID: String? { index.logo?.uuidString }
    var wallpaperIDs: [String] { index.wallpapers.map(\.uuidString) }
    var logoURL: URL? { logoID.map { folder.appendingPathComponent($0) } }
    var wallpapers: [URL] { wallpaperIDs.map { folder.appendingPathComponent($0) } }

    static func png(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, nil)
        return CGImageDestinationFinalize(dest) ? data as Data : nil
    }

    static func preview(_ data: Data) -> Data? {
        guard let image = thumbnail(data, maxPixels: 480) else { return nil }
        return png(image)
    }

    // Read inline artwork from the asset already in playback. Do not follow
    // metadata URLs, open a second player or write the picture to the gallery.
    static func artwork(in asset: AVURLAsset) async -> CGImage? {
        guard let metadata = try? await asset.load(.commonMetadata), !Task.isCancelled else { return nil }
        for item in metadata where item.commonKey == .commonKeyArtwork {
            guard let bytes = try? await item.load(.dataValue), bytes.count <= 2 * 1024 * 1024,
                  !Task.isCancelled else { continue }
            if let image = thumbnail(bytes, maxPixels: 1920) { return image }
        }
        return nil
    }

    private static func thumbnail(_ data: Data, maxPixels: Int) -> CGImage? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard data.count <= uploadLimit, let source = CGImageSourceCreateWithData(data as CFData, options),
              CGImageSourceGetStatus(source) == .statusComplete,
              let type = CGImageSourceGetType(source) as String?,
              [UTType.jpeg, .png, .webP, .heic, .heif].contains(where: { $0.identifier == type }),
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString:Any],
              let w = info[kCGImagePropertyPixelWidth] as? Int, let h = info[kCGImagePropertyPixelHeight] as? Int,
              (1...32768).contains(w), (1...32768).contains(h), w * h <= 52_000_000 else { return nil }
        let settings: [CFString:Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: maxPixels,
            kCGImageSourceShouldCacheImmediately: true]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, settings as CFDictionary)
    }

    func thumbnail(_ id: String) -> Data? {
        guard let uuid = UUID(uuidString: id), index.all.contains(uuid) else { return nil }
        return try? Data(contentsOf: folder.appendingPathComponent(uuid.uuidString + ".png"))
    }

    private mutating func commit(_ next: Index) throws {
        try JSONEncoder().encode(next).write(to: folder.appendingPathComponent("index.json"), options: .atomic)
        for id in index.all.subtracting(next.all) { discard(id) }
        index = next
    }

    private func discard(_ id: UUID) {
        for ext in ["", ".png"] { try? FileManager.default.removeItem(at: folder.appendingPathComponent(id.uuidString + ext)) }
    }

    mutating func change(_ line: String, body: Data, preview: Data?) throws -> Bool {
        var next = index
        switch line {
        case "POST /api/v1/media/logo HTTP/1.1", "POST /api/v1/media/wallpapers HTTP/1.1":
            guard let preview else { throw CocoaError(.fileReadCorruptFile) }
            let id = UUID()
            if line.contains("/logo ") { next.logo = id }
            else {
                guard next.wallpapers.count < 50 else { throw CocoaError(.fileWriteOutOfSpace) }
                next.wallpapers.append(id)
            }
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            do {
                try body.write(to: folder.appendingPathComponent(id.uuidString), options: .atomic)
                try preview.write(to: folder.appendingPathComponent(id.uuidString + ".png"), options: .atomic)
                try commit(next)
                return true
            } catch { discard(id); throw error }
        case "POST /api/v1/media/wallpapers/order HTTP/1.1":
            struct Order: Decodable { let ids: [UUID] }
            let ids = try JSONDecoder().decode(Order.self, from: body).ids
            guard ids.count == next.wallpapers.count, Set(ids) == Set(next.wallpapers) else { throw CocoaError(.fileReadCorruptFile) }
            next.wallpapers = ids
        case "DELETE /api/v1/media/logo HTTP/1.1":
            next.logo = nil
        default:
            let prefix = "DELETE /api/v1/media/wallpapers/"
            guard line.hasPrefix(prefix), line.hasSuffix(" HTTP/1.1"),
                  let id = UUID(uuidString: String(line.dropFirst(prefix.count).dropLast(9))),
                  next.wallpapers.contains(id) else { return false }
            next.wallpapers.removeAll { $0 == id }
        }
        try commit(next)
        return true
    }
}
