// A picture by itself, to look at closely.

#if canImport(UIKit)
import SunderstoneBlocks
import ImageIO
import UIKit

final class PictureBody: UIView, FileBody, UIScrollViewDelegate {
    private let facts: FileFacts
    private let scroll = UIScrollView()
    private let picture = UIImageView()
    private var asked = false
    private var fitted = CGSize.zero

    init(_ facts: FileFacts) {
        self.facts = facts
        super.init(frame: .zero)
        scroll.delegate = self
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.showsVerticalScrollIndicator = false
        scroll.showsHorizontalScrollIndicator = false
        scroll.addSubview(picture)
        addSubview(scroll)
        let twice = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        twice.numberOfTapsRequired = 2
        scroll.addGestureRecognizer(twice)
    }

    required init?(coder: NSCoder) { fatalError() }

    func colors(_ s: EditorStyle) { backgroundColor = .clear }

    func wake() {
        guard !asked else { return }
        asked = true
        let url = facts.url
        struct Box: @unchecked Sendable { let image: UIImage? }
        Task { [weak self] in
            let box = await Task.detached(priority: .userInitiated) {
                if url.pathExtension.lowercased() == "svg" {
                    return Box(image: SvgPicture(url).map { s in s.image(CGSize(width: 1600, height: 1600 * s.size.height / s.size.width), scale: 2) })
                }
                guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                    let i = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceShouldCacheImmediately: true, kCGImageSourceThumbnailMaxPixelSize: 6000] as CFDictionary)
                else { return Box(image: nil) }
                return Box(image: UIImage(cgImage: i))
            }.value
            guard let self, let image = box.image else { return }
            picture.image = image
            picture.frame = CGRect(origin: .zero, size: image.size)
            scroll.contentSize = image.size
            fitted = .zero
            layoutSubviews()
            picture.alpha = 0
            Motion.fade { self.picture.alpha = 1 }
        }
    }

    override func layoutSubviews() {
        scroll.frame = bounds
        guard let image = picture.image, bounds.size != fitted, bounds.width > 0, bounds.height > 0 else { return }
        fitted = bounds.size
        // Whole, and never larger than it is.
        let all = min(bounds.width / image.size.width, bounds.height / image.size.height, 1 / traitCollection.displayScale)
        scroll.minimumZoomScale = all
        scroll.maximumZoomScale = max(all * 8, 2)
        scroll.zoomScale = all
        center()
    }

    private func center() {
        let x = max(0, (scroll.bounds.width - scroll.contentSize.width) / 2), y = max(0, (scroll.bounds.height - scroll.contentSize.height) / 2)
        scroll.contentInset = UIEdgeInsets(top: y, left: x, bottom: y, right: x)
    }

    @objc private func tapped(_ g: UITapGestureRecognizer) {
        if scroll.zoomScale > scroll.minimumZoomScale * 1.01 { return scroll.setZoomScale(scroll.minimumZoomScale, animated: !Motion.still) }
        let p = g.location(in: picture), to = scroll.minimumZoomScale * 3
        let size = CGSize(width: bounds.width / to, height: bounds.height / to)
        scroll.zoom(to: CGRect(x: p.x - size.width / 2, y: p.y - size.height / 2, width: size.width, height: size.height), animated: !Motion.still)
    }

    func viewForZooming(in s: UIScrollView) -> UIView? { picture }
    func scrollViewDidZoom(_ s: UIScrollView) { center() }
}
#endif
