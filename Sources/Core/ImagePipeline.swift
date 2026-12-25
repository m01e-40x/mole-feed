import CoreGraphics
import CryptoKit
import Foundation
import ImageIO

/// Download, downsample, and cache thumbnails, site icons, and article images.
actor ImagePipeline {
    enum Kind: Sendable, Hashable {
        case thumbnail(width: Int, height: Int)
        case icon
    }

    private let folder: URL
    private let http = HTTPClient(perHost: 4)
    private var running: [String: Task<CGImage?, Never>] = [:]
    private struct Body { let id = UUID(); let task: Task<(Data, String)?, Never>; var users = 0 }
    private var bodies: [String: Body] = [:]
    private var failed: [String: Date] = [:]
    private var slots = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var closed = false

    static let bodyLimit = 300 << 20, smallLimit = 100 << 20

    init(folder: URL) throws {
        self.folder = folder
        for sub in ["thumbs", "images", "icons"] {
            try FileManager.default.createDirectory(at: folder.appending(path: sub), withIntermediateDirectories: true)
        }
    }

    func close() async {
        closed = true
        http.shutdown()
        waiting.forEach { $0.resume() }
        waiting = []
        for t in running.values { _ = await t.value }
        for b in bodies.values { _ = await b.task.value }
    }

    // MARK: Thumbnails and icons

    /// Try candidate URLs in order and return the first suitable image.
    func image(_ candidates: [String], _ kind: Kind) async -> CGImage? {
        for url in candidates {
            if Task.isCancelled || closed { return nil }
            if let i = await image(url, kind) { return i }
        }
        return nil
    }

    private func image(_ url: String, _ kind: Kind) async -> CGImage? {
        let (sub, pixel, tag): (String, Int, String) = switch kind {
        case .thumbnail(let w, let h): ("thumbs", max(w, h), "\(w)x\(h)")
        case .icon: ("icons", 64, "icon")
        }
        let key = Self.hash(url + "|" + tag)
        if let t = running[key] { return await t.value }
        if let d = failed[key], d.timeIntervalSinceNow > -600 { return nil }
        let file = folder.appending(path: sub).appending(path: key)
        let task = Task<CGImage?, Never> {
            if let data = try? Data(contentsOf: file) {
                Self.touch(file)
                return Self.decode(data, maxPixel: pixel, fill: nil)
            }
            let small = Self.thumbnailURL(url)
            var fetched = await self.download(small)
            if fetched == nil, small != url { fetched = await self.download(url) }
            guard let data = fetched, let size = Self.size(data) else { return nil }
            var fill: (Int, Int)?
            if case .thumbnail(let w, let h) = kind {
                // Tiny images are usually icons or tracking pixels.
                guard size.0 >= 100, size.1 >= 60 else { return nil }
                fill = (w, h)
            }
            guard let image = Self.decode(data, maxPixel: pixel, fill: fill) else { return nil }
            if let encoded = Self.encode(image, png: kind == .icon) { try? encoded.write(to: file, options: .atomic) }
            return image
        }
        running[key] = task
        let result = await task.value
        running[key] = nil
        if result == nil && !closed { failed[key] = Date() }
        return result
    }

    /// WeChat's image host can serve smaller images directly to save bandwidth.
    static func thumbnailURL(_ url: String) -> String {
        guard url.contains("mmbiz.qpic.cn"), let r = url.range(of: "/0", options: .backwards),
              r.upperBound == url.endIndex || url[r.upperBound] == "?" else { return url }
        return url.replacingCharacters(in: r, with: "/300")
    }

    // MARK: Article images

    /// - Parameter referer: The article's site, used only after a request without a referrer is rejected.
    func body(_ url: String, referer: String?) async -> (data: Data, mime: String)? {
        let key = Self.hash(url)
        if bodies[key] != nil { return await join(key) }
        let file = folder.appending(path: "images").appending(path: key)
        let task = Task<(Data, String)?, Never> {
            if let data = try? Data(contentsOf: file), let mime = Self.mime(data) { Self.touch(file); return (data, mime) }
            var data = await self.download(url)
            if data == nil, let referer, !url.contains("qpic.cn") { data = await self.download(url, referer: referer) }
            // Some proxies include the original image URL in a query parameter.
            if data == nil, let inner = Self.embedded(url) { data = await self.download(inner) }
            guard var d = data, var mime = Self.mime(d) else { return nil }
            // Downsample oversized static images before display to reduce the web process's memory footprint.
            if let s = Self.size(d), max(s.0, s.1) > 0, s.0 > 2600, CGImageSourceCreateWithData(d as CFData, nil).map(CGImageSourceGetCount) == 1,
               let scaled = Self.decode(d, maxPixel: Int(Double(max(s.0, s.1)) * 1300 / Double(s.0)), fill: nil),
               let e = Self.encode(scaled, png: mime == "image/png") {
                d = e
                mime = Self.mime(e) ?? mime
            }
            try? d.write(to: file, options: .atomic)
            return (d, mime)
        }
        bodies[key] = Body(task: task)
        return await join(key)
    }

    /// Wait for the download. Cancel it when no callers remain to free up a slot for the next article.
    private func join(_ key: String) async -> (data: Data, mime: String)? {
        guard let b = bodies[key] else { return nil }
        bodies[key]!.users += 1
        let result = await withTaskCancellationHandler { await b.task.value } onCancel: { Task { await self.leave(key, b.id) } }
        if bodies[key]?.id == b.id { bodies[key] = nil }
        return result
    }

    private func leave(_ key: String, _ id: UUID) {
        guard bodies[key]?.id == id else { return }
        bodies[key]!.users -= 1
        if bodies[key]!.users <= 0 { bodies[key]!.task.cancel(); bodies[key] = nil }
    }

    static func embedded(_ url: String) -> String? {
        URLComponents(string: url)?.queryItems?.compactMap(\.value).first { FeedParser.isHTTP($0) }
    }

    // MARK: Downloads

    /// Omit Referer by default. Check image decoding because hotlink protection can also return HTTP 200.
    private func download(_ url: String, referer: String? = nil) async -> Data? {
        await acquire()
        defer { release() }
        guard !closed, !Task.isCancelled else { return nil }
        guard let r = try? await http.get(url, headers: referer.map { ["Referer": $0] } ?? [:], limit: Tuning.imageSizeLimit),
              (200..<300).contains(r.status), Self.size(r.data) != nil else { return nil }
        return r.data
    }

    private func acquire() async {
        if slots < 10 { slots += 1; return }
        await withCheckedContinuation { waiting.append($0) }
    }

    private func release() {
        if waiting.isEmpty { slots -= 1 } else { waiting.removeFirst().resume() }
    }

    // MARK: Site icons

    /// Use only the site itself or images declared by the feed. Avoid third-party icon services.
    /// - Returns: nil if the site has no icon. Temporary connection failures throw so callers can retry later.
    func findIcon(feedURL: String, siteURL: String?, imageURL: String?) async throws -> String? {
        struct Unreachable: Error {}
        var reached = true
        let feedHost = URL(string: feedURL)?.host(), site = siteURL.flatMap { URL(string: $0) }
        var candidates: [String] = []
        // Bridged feeds may link to the bridge itself, making the feed's own avatar more accurate.
        if let imageURL, site == nil || site?.host() == feedHost && Self.isBridge(feedURL) { candidates.append(imageURL) }
        if let page = site ?? URL(string: feedURL).flatMap({ URL(string: "/", relativeTo: $0)?.absoluteURL }) {
            let r = try? await http.get(page.absoluteString, limit: Tuning.pageSizeLimit)
            reached = r.map { $0.status < 500 && $0.status != 429 } ?? false
            if let r, r.status == 200 {
                candidates += FeedDiscovery.icons(TextDecoding.decode(r.data, httpCharset: r.charset), base: r.finalURL)
            }
            if let f = URL(string: "/favicon.ico", relativeTo: page)?.absoluteString { candidates.append(f) }
        }
        if let imageURL { candidates.append(imageURL) }
        for c in candidates where await image(c, .icon) != nil { return c }
        if !reached || closed { throw Unreachable() }
        return nil
    }

    private static func isBridge(_ url: String) -> Bool {
        let l = url.lowercased()
        return ["rsshub", "wechat", "weixin", "werss", "wewe", "/feeds/", "feeddd"].contains { l.contains($0) }
    }

    // MARK: Cache management

    func usage() -> Int64 { Self.files(folder).reduce(0) { $0 + $1.size } }

    func clear() {
        for f in Self.files(folder) { try? FileManager.default.removeItem(at: f.url) }
        failed = [:]
    }

    /// When over the limit, evict least recently used files until usage drops below 80% of the limit.
    func trim() {
        for (sub, limit) in [("images", Self.bodyLimit), ("thumbs", Self.smallLimit)] {
            var files = Self.files(folder.appending(path: sub))
            var total = files.reduce(0) { $0 + $1.size }
            guard total > limit else { continue }
            files.sort { $0.date < $1.date }
            for f in files where total > Int64(limit) * 8 / 10 {
                try? FileManager.default.removeItem(at: f.url)
                total -= f.size
            }
        }
    }

    private static func files(_ folder: URL) -> [(url: URL, size: Int64, date: Date)] {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]
        guard let e = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: Array(keys)) else { return [] }
        return e.compactMap { item in
            guard let u = item as? URL, let v = try? u.resourceValues(forKeys: keys), v.isRegularFile == true else { return nil }
            return (u, Int64(v.fileSize ?? 0), v.contentModificationDate ?? .distantPast)
        }
    }

    private static func touch(_ file: URL) {
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
    }

    // MARK: Image processing

    private static func hash(_ s: String) -> String { SHA256.hash(data: Data(s.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined() }

    private static func size(_ d: Data) -> (Int, Int)? {
        guard let s = CGImageSourceCreateWithData(d as CFData, nil), CGImageSourceGetCount(s) > 0,
              let p = CGImageSourceCopyPropertiesAtIndex(s, 0, nil) as? [CFString: Any],
              let w = p[kCGImagePropertyPixelWidth] as? Int, let h = p[kCGImagePropertyPixelHeight] as? Int,
              w > 0, h > 0, w * h < 200_000_000 else { return nil }
        return (w, h)
    }

    private static func mime(_ d: Data) -> String? {
        guard let s = CGImageSourceCreateWithData(d as CFData, nil), let t = CGImageSourceGetType(s) as String? else { return nil }
        return switch t {
        case "public.jpeg": "image/jpeg"
        case "public.png": "image/png"
        case "com.compuserve.gif": "image/gif"
        case "org.webmproject.webp": "image/webp"
        case "public.heic", "public.heif": "image/heic"
        case "public.avif": "image/avif"
        case "com.microsoft.bmp": "image/bmp"
        case "com.microsoft.ico": "image/x-icon"
        case "public.tiff": "image/tiff"
        default: nil
        }
    }

    /// Decode and downsample. When fill is set, crop to that aspect ratio to avoid keeping the full image in memory.
    private static func decode(_ d: Data, maxPixel: Int, fill: (Int, Int)?) -> CGImage? {
        guard let s = CGImageSourceCreateWithData(d as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        var target = maxPixel, index = 0
        if let (w, h) = fill, let (iw, ih) = size(d) {
            // The shorter side must still cover the target area after downsampling.
            let scale = max(Double(w) / Double(iw), Double(h) / Double(ih))
            target = Int((Double(max(iw, ih)) * min(scale, 1)).rounded(.up))
        }
        // Icon files often contain several sizes. Pick the largest.
        if fill == nil, CGImageSourceGetType(s) as String? == "com.microsoft.ico" {
            index = (0..<CGImageSourceGetCount(s)).max { a, b in
                func width(_ i: Int) -> Int { (CGImageSourceCopyPropertiesAtIndex(s, i, nil) as? [CFString: Any])?[kCGImagePropertyPixelWidth] as? Int ?? 0 }
                return width(a) < width(b)
            } ?? 0
        }
        let o: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                  kCGImageSourceShouldCacheImmediately: true, kCGImageSourceThumbnailMaxPixelSize: target]
        guard let image = CGImageSourceCreateThumbnailAtIndex(s, index, o as CFDictionary) else { return nil }
        guard let (w, h) = fill else { return image }
        let ratio = Double(w) / Double(h), iw = Double(image.width), ih = Double(image.height)
        let cw = min(iw, ih * ratio), ch = min(ih, iw / ratio)
        return image.cropping(to: CGRect(x: ((iw - cw) / 2).rounded(), y: ((ih - ch) / 2).rounded(), width: cw.rounded(), height: ch.rounded()))
    }

    private static func encode(_ i: CGImage, png: Bool) -> Data? {
        let opaque = [.none, .noneSkipFirst, .noneSkipLast].contains(i.alphaInfo)
        let out = NSMutableData()
        guard let d = CGImageDestinationCreateWithData(out, (png || !opaque ? "public.png" : "public.jpeg") as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(d, i, [kCGImageDestinationLossyCompressionQuality: 0.82] as CFDictionary)
        return CGImageDestinationFinalize(d) ? out as Data : nil
    }
}
