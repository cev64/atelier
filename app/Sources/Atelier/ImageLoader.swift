import AppKit
import ImageIO
import SwiftUI

/// Downsampled, cached image loading off the main thread.
final class ImageCache: @unchecked Sendable {
    static let shared = ImageCache()
    private let cache = NSCache<NSString, NSImage>()

    init() { cache.countLimit = 400 }

    func cached(_ path: String, maxPixel: Int) -> NSImage? {
        cache.object(forKey: "\(maxPixel)|\(path)" as NSString)
    }

    func load(_ path: String, maxPixel: Int) async -> NSImage? {
        let key = "\(maxPixel)|\(path)" as NSString
        if let img = cache.object(forKey: key) { return img }
        let img: NSImage? = await Task.detached(priority: .userInitiated) {
            let url = URL(fileURLWithPath: path) as CFURL
            guard let src = CGImageSourceCreateWithURL(url, nil) else { return nil }
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            ]
            guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
            return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        }.value
        if let img { cache.setObject(img, forKey: key) }
        return img
    }
    /// Pixel dimensions from the file header (orientation applied), without decoding the image.
    static func pixelSize(_ path: String) -> CGSize? {
        guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int,
              let h = props[kCGImagePropertyPixelHeight] as? Int else { return nil }
        let orientation = props[kCGImagePropertyOrientation] as? Int ?? 1
        return orientation >= 5 ? CGSize(width: h, height: w) : CGSize(width: w, height: h)
    }
}

/// Shows an image from disk, downsampled to `maxPixel`, with a soft placeholder while loading.
/// Images with an alpha channel (cutouts) sit on a subtle checkerboard.
struct DiskImage: View {
    let path: String
    var maxPixel: Int = 1024
    var contentMode: ContentMode = .fill
    @State private var image: NSImage?

    init(path: String, maxPixel: Int = 1024, contentMode: ContentMode = .fill) {
        self.path = path
        self.maxPixel = maxPixel
        self.contentMode = contentMode
        _image = State(initialValue: ImageCache.shared.cached(path, maxPixel: maxPixel))
    }

    var body: some View {
        ZStack {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: contentMode)
                    .background {
                        if image.representations.first?.hasAlpha == true { Checkerboard() }
                    }
                    .transition(.opacity)
            } else {
                Theme.placeholder
            }
        }
        .task(id: path) {
            if let c = ImageCache.shared.cached(path, maxPixel: maxPixel) {
                image = c
                return
            }
            let img = await ImageCache.shared.load(path, maxPixel: maxPixel)
            withAnimation(.easeOut(duration: 0.25)) { image = img }
        }
    }
}
