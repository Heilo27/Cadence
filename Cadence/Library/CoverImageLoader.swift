import UIKit
import ImageIO

/// Decodes cover thumbnails off the main thread and keeps them in memory.
///
/// Covers used to be read and fully decoded inside `body`, per cell, on every redraw. Now a cell
/// asks the loader: a cache hit is instant, a miss decodes once on a background task at thumbnail
/// size (library cells are small; a 600 px edge is sharp on a 3x screen).
final class CoverImageLoader: @unchecked Sendable {   // NSCache is thread-safe; no other mutable state
    typealias Decoder = @Sendable (_ url: URL, _ maxPixel: Int) -> UIImage?

    static let shared = CoverImageLoader()

    private let cache = NSCache<NSString, UIImage>()
    private let maxPixel: Int
    private let decode: Decoder

    init(maxPixel: Int = 600, decode: @escaping Decoder = CoverImageLoader.downsample) {
        self.maxPixel = maxPixel
        self.decode = decode
        cache.countLimit = 200
    }

    /// Instant lookup for views that want to render without waiting.
    func cached(for url: URL) -> UIImage? {
        cache.object(forKey: url.path as NSString)
    }

    /// The cover at `url`, decoded off the main thread at most once while it stays cached.
    /// Nil if the file is missing or is not an image.
    func load(url: URL) async -> UIImage? {
        if let hit = cached(for: url) { return hit }
        let size = maxPixel
        let decode = decode
        let image = await Task.detached(priority: .userInitiated) { decode(url, size) }.value
        if let image { cache.setObject(image, forKey: url.path as NSString) }
        return image
    }

    /// Forget a cover (the book was removed).
    func evict(_ url: URL) {
        cache.removeObject(forKey: url.path as NSString)
    }

    /// ImageIO thumbnail: decodes straight to the target size instead of inflating the full bitmap.
    static func downsample(_ url: URL, maxPixel: Int) -> UIImage? {
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions) else { return nil }
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ] as CFDictionary
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else { return nil }
        return UIImage(cgImage: cg)
    }
}
