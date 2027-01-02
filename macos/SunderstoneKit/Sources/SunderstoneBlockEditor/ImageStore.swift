// Pictures of a note. Their sizes are read from the files' headers before
// anything is laid out, so a picture that loads later moves nothing.

#if canImport(UIKit)
public import Foundation
import ImageIO
import SunderstoneBlocks
import UIKit

public final class ImageStore: @unchecked Sendable {
    /// Where the file of a link is. Called from any thread.
    let locate: @Sendable (String) -> URL?
    /// What is known of the other files, by their links.
    let files = Locked<[String: FileFacts?]>([:])
    private let sizes = Locked<[String: CGSize?]>([:])
    private let cache = NSCache<NSString, UIImage>()
    private let queue = DispatchQueue(label: "sunderstone.images", qos: .userInitiated, attributes: .concurrent)

    /// The start of an embedded note's text; nil when there's no such note.
    let note: @Sendable (String) -> String?

    public init(note: @escaping @Sendable (String) -> String? = { _ in nil }, locate: @escaping @Sendable (String) -> URL?) {
        self.locate = locate
        self.note = note
        cache.totalCostLimit = 200 << 20
    }

    /// The picture's own size; nil when there's no such file.
    func size(_ target: String) -> CGSize? {
        if let known = sizes.with({ $0[target] }) { return known }
        var size: CGSize?
        if Self.isSvg(target) {
            size = locate(target).flatMap(SvgPicture.init)?.size
        } else if let url = locate(target), let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
            let p = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any], let w = p[kCGImagePropertyPixelWidth] as? CGFloat, let h = p[kCGImagePropertyPixelHeight] as? CGFloat, w > 0, h > 0
        {
            let turned = (p[kCGImagePropertyOrientation] as? Int ?? 1) >= 5
            size = turned ? CGSize(width: h, height: w) : CGSize(width: w, height: h)
        }
        sizes.with { $0[target] = .some(size) }
        return size
    }

    /// Looks once more for the pictures that weren't there; whether any was
    /// asked for.
    func forgetMissing() -> Bool {
        sizes.with { all in
            let before = all.count
            all = all.filter { $0.value != nil }
            return all.count != before
        }
    }

    /// Whether the folder has the file of an embed.
    func has(_ target: String) -> Bool { locate(target) != nil }

    func shownSize(_ ref: ImageReference, width: CGFloat) -> CGSize {
        guard let own = size(ref.target) else { return CGSize(width: width, height: 44) }
        var w = min(own.width, width)
        if let asked = ref.width { w = min(CGFloat(asked), width) }
        return CGSize(width: w.rounded(), height: (w * own.height / own.width).rounded(.up))
    }

    /// The pictures of a block and where they are in it, those that aren't
    /// there too.
    func places(_ type: BlockType, width: CGFloat) -> [(target: String, frame: CGRect)] {
        switch type {
        case .image(let ref): [(ref.target, CGRect(origin: .zero, size: shownSize(ref, width: width)))]
        case .gallery(let targets): Array(zip(targets, Mosaic.frames(targets.map { size($0).map { $0.width / $0.height } ?? 4 / 3 }, width: width))).map { ($0, $1) }
        default: []
        }
    }

    @MainActor func cached(_ target: String, width: CGFloat, scale: CGFloat) -> UIImage? {
        cache.object(forKey: Self.key(target, width * scale))
    }

    @MainActor func load(_ target: String, size: CGSize, scale: CGFloat, done: @escaping @MainActor (UIImage) -> Void) {
        let key = Self.key(target, size.width * scale) as String, pixels = max(size.width, size.height) * scale
        let locate = locate, cache = Locked(cache)
        queue.async {
            if Self.isSvg(target) {
                guard let ready = locate(target).flatMap(SvgPicture.init)?.image(size, scale: scale) else { return }
                cache.with { $0.setObject(ready, forKey: key as NSString, cost: Int(size.width * size.height * scale * scale) * 4) }
                Task { @MainActor in done(ready) }
                return
            }
            guard let url = locate(target), let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceShouldCacheImmediately: true, kCGImageSourceThumbnailMaxPixelSize: pixels] as CFDictionary)
            else { return }
            let ready = UIImage(cgImage: image, scale: scale, orientation: .up)
            cache.with { $0.setObject(ready, forKey: key as NSString, cost: image.bytesPerRow * image.height) }
            Task { @MainActor in done(ready) }
        }
    }

    private static func isSvg(_ target: String) -> Bool { target.lowercased().hasSuffix(".svg") }

    private static func key(_ target: String, _ pixels: CGFloat) -> NSString { "\(Int(pixels)) \(target)" as NSString }
}
#endif
