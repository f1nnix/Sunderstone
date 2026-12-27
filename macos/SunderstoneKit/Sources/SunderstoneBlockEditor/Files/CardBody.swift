// A file with nothing to see inside: its name, what it is, and the way to
// it. And a base, whose view is the app's.

#if canImport(UIKit)
import SunderstoneBlocks
import QuickLookThumbnailing
import UIKit

final class CardBody: UIView, FileBody {
    private let facts: FileFacts
    private let picture = UIImageView()
    private let name = UILabel(), about = UILabel()
    private let share = FileButton("square.and.arrow.up", tr("Поделиться…"))
    private let reveal: FileButton
    private var asked = false
    private var style: EditorStyle

    init(_ facts: FileFacts, _ style: EditorStyle) {
        self.facts = facts
        self.style = style
        reveal = FileButton("folder", UIDevice.current.userInterfaceIdiom == .mac ? tr("Показать в Finder") : tr("Показать в «Файлах»"))
        super.init(frame: .zero)
        picture.contentMode = .center
        name.text = facts.url.lastPathComponent
        name.lineBreakMode = .byTruncatingMiddle
        about.text = facts.about
        share.addAction(UIAction { [weak self] _ in if let self { FileHost.share([facts.url], from: share) } }, for: .touchUpInside)
        reveal.addAction(UIAction { _ in FileHost.reveal(facts.url) }, for: .touchUpInside)
        for v in [picture, name, about, share, reveal] as [UIView] { addSubview(v) }
    }

    required init?(coder: NSCoder) { fatalError() }

    func takes(_ p: CGPoint) -> Bool { [share, reveal].contains { $0.frame.insetBy(dx: -2, dy: -6).contains(p) } }

    func colors(_ s: EditorStyle) {
        style = s
        setNeedsLayout()
        backgroundColor = .clear
        name.font = s.font(size: s.bodySize, weight: .medium)
        name.textColor = s.text
        about.font = s.font(size: s.bodySize - 2, weight: .regular)
        about.textColor = s.dim
        for b in [share, reveal] { b.colors(s) }
        guard picture.contentMode == .center else { return }
        picture.tintColor = s.dim
        picture.image = UIImage(systemName: facts.isHere ? Self.icon(facts.url.pathExtension.lowercased()) : "icloud.and.arrow.down", withConfiguration: UIImage.SymbolConfiguration(pointSize: 16 * s.scale))
    }

    private static func icon(_ ext: String) -> String {
        switch ext {
        case "zip", "rar", "7z", "tar", "gz", "tgz", "bz2", "xz", "dmg", "pkg", "iso": "doc.zipper"
        case "mkv", "webm", "ogv", "avi", "wmv", "flv", "mpg", "mpeg": "film"
        case "xls", "xlsx", "numbers", "ods": "tablecells"
        case "ppt", "pptx", "key", "odp": "rectangle.on.rectangle"
        case "doc", "docx", "pages", "odt", "rtf", "epub", "fb2", "djvu": "doc.richtext"
        case "ics": "calendar"
        case "vcf": "person.crop.square"
        case "eml", "msg": "envelope"
        case "ttf", "otf", "woff", "woff2": "textformat"
        case "usdz", "usd", "obj", "stl", "3mf", "step": "cube"
        default: "paperclip"
        }
    }

    override func layoutSubviews() {
        let h = bounds.height, w = bounds.width
        let lead = 8 + style.scaled(38)
        picture.frame = CGRect(x: 8, y: 8, width: lead - 14, height: h - 16)
        var x = w - 8
        for v in [reveal, share] {
            x -= FileButton.step
            v.frame = FileButton.place(x, h)
        }
        let line = name.font.lineHeight.rounded(.up), small = about.font.lineHeight.rounded(.up), top = ((h - line - small - 2) / 2).rounded()
        name.frame = CGRect(x: lead, y: top, width: max(0, x - lead - 8), height: line)
        about.frame = CGRect(x: lead, y: top + line + 2, width: max(0, x - lead - 8), height: small)
    }

    /// A document's first page, small, when the system can draw one.
    func wake() {
        guard !asked else { return }
        asked = true
        guard facts.isHere else {
            try? FileManager.default.startDownloadingUbiquitousItem(at: facts.url)
            return
        }
        let r = QLThumbnailGenerator.Request(fileAt: facts.url, size: CGSize(width: 32, height: 44), scale: max(2, traitCollection.displayScale), representationTypes: .thumbnail)
        Task { [weak self] in
            guard let t = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: r), let self else { return }
            picture.contentMode = .scaleAspectFit
            picture.image = t.uiImage
            picture.alpha = 0
            Motion.fade { self.picture.alpha = 1 }
        }
    }
}

final class BaseBody: UIView, FileBody {
    private let view: UIView

    init(_ ref: FileReference, _ facts: FileFacts, _ style: EditorStyle) {
        view = FileHost.base?(facts.url, ref.view) ?? UIView()
        super.init(frame: .zero)
        addSubview(view)
    }

    required init?(coder: NSCoder) { fatalError() }

    func colors(_ s: EditorStyle) { backgroundColor = .clear }
    override func layoutSubviews() { view.frame = bounds }
}
#endif
