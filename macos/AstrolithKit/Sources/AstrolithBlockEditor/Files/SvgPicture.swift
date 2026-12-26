// SVG without a web view. The system draws them itself (its own symbols
// are SVG), but has no public name for it on the iPhone, so the functions
// are looked up as the app runs. Were they gone one day, the note would
// show the file's name, as for any picture that can't be read.

#if canImport(UIKit)
import CoreGraphics
import Foundation
import UIKit

struct SvgPicture: @unchecked Sendable {
    private typealias Make = @convention(c) (CFData, CFDictionary?) -> Unmanaged<AnyObject>?
    private typealias Size = @convention(c) (AnyObject) -> CGSize
    private typealias Draw = @convention(c) (CGContext, AnyObject) -> Void
    private static let calls: (make: Make, size: Size, draw: Draw)? = {
        guard let h = dlopen("/System/Library/PrivateFrameworks/CoreSVG.framework/CoreSVG", RTLD_NOW),
            let make = dlsym(h, "CGSVGDocumentCreateFromData"), let size = dlsym(h, "CGSVGDocumentGetCanvasSize"), let draw = dlsym(h, "CGContextDrawSVGDocument")
        else { return nil }
        return (unsafeBitCast(make, to: Make.self), unsafeBitCast(size, to: Size.self), unsafeBitCast(draw, to: Draw.self))
    }()

    private let document: AnyObject
    let size: CGSize

    init?(_ url: URL) {
        guard let calls = Self.calls, let data = try? Data(contentsOf: url), data.count < 20 << 20, let d = calls.make(data as CFData, nil)?.takeRetainedValue() else { return nil }
        document = d
        size = calls.size(d)
        guard size.width > 0, size.height > 0, size.width.isFinite, size.height.isFinite else { return nil }
    }

    func image(_ size: CGSize, scale: CGFloat) -> UIImage {
        let f = UIGraphicsImageRendererFormat()
        f.scale = scale
        return UIGraphicsImageRenderer(size: size, format: f).image { r in
            r.cgContext.translateBy(x: 0, y: size.height)
            r.cgContext.scaleBy(x: size.width / self.size.width, y: -size.height / self.size.height)
            Self.calls?.draw(r.cgContext, document)
        }
    }
}
#endif
