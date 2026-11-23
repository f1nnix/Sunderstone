// The note being edited, apart from the view that shows it: the text
// storage with its layout manager and container, the note's parse, and the
// styling kept in step with edits and with the selection (Live Preview
// reveals the markup around the caret). The AppKit editor (macOS) and the
// UIKit one (iOS) each host one.

public import KonijnPlatform
public import KonijnMarkdown
public import KonijnCore
#if os(iOS)
import KonijnDataview
#endif

/// What the session needs from the view that shows it.
@MainActor
public protocol EditorSessionHost: AnyObject {
    /// The selection now (UTF-16 offsets).
    var stylingSelection: Range<Int> { get }
    /// While an edit is applied, the selection it will leave (nil: none
    /// known, the caret goes after the edit).
    var stylingPendingSelection: Range<Int>? { get }
    var stylingStyle: EditorStyle { get }
    var stylingDark: Bool { get }
    /// The text column's width.
    var stylingWidth: CGFloat { get }
    /// Reading view: everything rendered, nothing revealed.
    var stylingReading: Bool { get }
    /// The note (for its Dataview blocks).
    var stylingNote: URL? { get }
    /// The styling changed outside an edit: redraw.
    func stylingDidChange()
}

@MainActor
public final class EditorSession: NSObject, @preconcurrency NSTextStorageDelegate {
    public let storage = NSTextStorage()
    public let layout = EditorLayoutManager()
    public let container = EditorTextContainer(size: CGSize(width: 600, height: CGFloat.greatestFiniteMagnitude))
    /// The note's parse, kept in step with the text.
    public internal(set) var doc = Markdown.parse("")
    /// Each line's styling key, to restyle only what changed.
    var keys: [Int] = []
    /// Header offsets of callouts whose fold was flipped.
    public var folded = Set<Int>()
    public var resolver: (any LinkResolver)?
    /// `![[…]]` lines the host knows point nowhere (an inspector pane's
    /// missing embeds), by the text between the brackets.
    public var missingEmbeds: Set<String> = []
    /// Set while the session itself changes the storage's attributes.
    public internal(set) var restyling = false
    var lastSelection: Range<Int> = 0..<0
    /// The column width the text was last styled for (tables, images).
    public internal(set) var lastStyledWidth: CGFloat = 0
    let images = ImageCache()
    public weak var host: (any EditorSessionHost)?
    static let timing = ProcessInfo.processInfo.environment["KONIJN_TIMING"] != nil

    public override init() {
        super.init()
        storage.addLayoutManager(layout)
        container.widthTracksTextView = false
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        storage.delegate = self
        layout.image = { [weak self] url in MainActor.assumeIsolated { self?.images.image(url) } }
        images.onLoad = { [weak self] _ in self?.restyleAll() }
    }

    /// The attributes of plain body text in `style`.
    public static func baseAttributes(_ style: EditorStyle) -> [NSAttributedString.Key: Any] {
        let ps = NSMutableParagraphStyle()
        ps.minimumLineHeight = style.lineHeight
        ps.maximumLineHeight = style.lineHeight
        return [.font: style.bodyFont, .foregroundColor: NSColor.textColor, .paragraphStyle: ps]
    }

    public var hasImages: Bool { doc.lines.contains { if case .embed = $0.kind { true } else { false } } }

    /// The first offset after the frontmatter, so properties open rendered.
    public var firstBodyOffset: Int { firstBodyOffset(storage.length) }

    func firstBodyOffset(_ length: Int) -> Int {
        guard let b = doc.blocks.first, case .frontmatter = b.kind, b.range.lowerBound == 0 else { return 0 }
        let next = b.lines.upperBound
        return next < doc.lines.count ? doc.lines[next].range.lowerBound : length
    }

    // MARK: - Styling

    public func styleInput(selection: Range<Int>?) -> StyleInput {
        styleInput(text: storage.string as NSString, selection: selection)
    }

    func styleInput(text: NSString, selection: Range<Int>?) -> StyleInput {
        let style = host?.stylingStyle ?? EditorStyle()
        var input = StyleInput(text: text, doc: doc, selection: host?.stylingReading == true ? nil : selection,
                          style: style, dark: host?.stylingDark ?? false, resolver: resolver, folded: folded,
                          today: LocalDate(Date()), width: host?.stylingWidth ?? 600,
                          imageSize: { [weak self] url in MainActor.assumeIsolated { self?.images.size(url) } })
        input.missingEmbeds = missingEmbeds
        #if os(iOS)
        return input.withDataview(note: host?.stylingNote, version: DataviewService.shared.version)
        #else
        return input
        #endif
    }

    /// Replace everything without undo (opening a note), with the caret
    /// meant to be at `caret` (nil: after the frontmatter, so properties
    /// open rendered); returns where it is. The new text is styled before it goes in,
    /// and goes in while the layout manager is detached: TextKit then lays
    /// out once, from scratch, with the right attributes (a full replacement
    /// of styled text can make it lay out within its own layout pass and
    /// throw).
    @discardableResult
    public func replaceAll(_ text: String, caret: Int? = 0) -> Int {
        let ns = text as NSString
        doc = Markdown.parse(ns)
        let at = min(max(caret ?? firstBodyOffset(ns.length), 0), ns.length)
        lastSelection = at..<at
        let style = host?.stylingStyle ?? EditorStyle()
        let styled = NSMutableAttributedString(string: text, attributes: Self.baseAttributes(style))
        let styler = Styler(styleInput(text: ns, selection: lastSelection))
        styler.applyAll(to: styled)
        keys = (0..<doc.lines.count).map(styler.key)
        lastStyledWidth = host?.stylingWidth ?? 0
        layout.dark = host?.stylingDark ?? false
        restyling = true
        storage.removeLayoutManager(layout)
        storage.setAttributedString(styled)
        storage.addLayoutManager(layout)
        restyling = false
        return at
    }

    /// Restyle every line (a setting, the width or the appearance changed).
    public func restyleAll() {
        lastSelection = host?.stylingSelection ?? lastSelection
        let styler = Styler(styleInput(selection: lastSelection))
        let t0 = CFAbsoluteTimeGetCurrent()
        restyling = true
        storage.beginEditing()
        styler.applyAll(to: storage)
        storage.endEditing()
        restyling = false
        keys = (0..<doc.lines.count).map(styler.key)
        if Self.timing { print(String(format: "TIMING restyleAll %d lines %.1f ms", doc.lines.count, (CFAbsoluteTimeGetCurrent() - t0) * 1000)) }
        lastStyledWidth = host?.stylingWidth ?? lastStyledWidth
        layout.dark = host?.stylingDark ?? false
        host?.stylingDidChange()
    }

    /// During a text edit: reparse and restyle the lines whose keys changed.
    public func textStorage(_ ts: NSTextStorage, willProcessEditing mask: TextStorageEditActions, range: NSRange, changeInLength delta: Int) {
        guard mask.contains(.editedCharacters), !restyling else { return }
        let t0 = CFAbsoluteTimeGetCurrent()
        defer {
            if Self.timing { print(String(format: "TIMING edit %.1f ms (%d lines)", (CFAbsoluteTimeGetCurrent() - t0) * 1000, doc.lines.count)) }
        }
        shiftFolds(range, delta)
        doc = Markdown.parse(ts.string as NSString)
        let t1 = CFAbsoluteTimeGetCurrent()
        let sel = host?.stylingPendingSelection ?? (NSMaxRange(range)..<NSMaxRange(range))
        let styler = Styler(styleInput(selection: sel))
        let newKeys = (0..<doc.lines.count).map(styler.key)
        if Self.timing { print(String(format: "TIMING parse %.1f ms keys %.1f ms", (t1 - t0) * 1000, (CFAbsoluteTimeGetCurrent() - t1) * 1000)) }
        var p = 0
        while p < min(keys.count, newKeys.count), keys[p] == newKeys[p] { p += 1 }
        var s = 0
        while s < min(keys.count, newKeys.count) - p, keys[keys.count - 1 - s] == newKeys[newKeys.count - 1 - s] { s += 1 }
        let lines = p..<max(p, newKeys.count - s)
        keys = newKeys
        guard !lines.isEmpty else { return }
        let t2 = CFAbsoluteTimeGetCurrent()
        restyling = true
        styler.apply(lines: expandToBlocks(lines), to: ts)
        restyling = false
        if Self.timing { print(String(format: "TIMING restyle %d lines (%d…) %.1f ms", lines.count, p, (CFAbsoluteTimeGetCurrent() - t2) * 1000)) }
    }

    /// Lines plus the whole blocks they touch (tables lay out as one).
    func expandToBlocks(_ lines: Range<Int>) -> Range<Int> {
        var lo = lines.lowerBound, hi = lines.upperBound
        for li in [lo, max(hi - 1, lo)] where li < doc.lines.count {
            if let b = doc.lines[li].block {
                lo = min(lo, doc.blocks[b].lines.lowerBound)
                hi = max(hi, doc.blocks[b].lines.upperBound)
            }
        }
        return lo..<min(hi, doc.lines.count)
    }

    /// After a selection change: restyle the lines whose reveal changed.
    public func restyleForSelection(force: Bool = false) {
        // Mid-replacement the parse may not match the text yet.
        guard !restyling, (doc.lines.last?.range.upperBound ?? 0) <= storage.length, let sel = host?.stylingSelection else { return }
        defer { lastSelection = sel }
        guard force || sel != lastSelection, !doc.lines.isEmpty else { return }
        let styler = Styler(styleInput(selection: sel))
        let m = TextModel(text: storage.string as NSString, doc: doc, selection: .caret(0))
        var candidates = Set<Int>()
        for r in [lastSelection, sel] {
            let a = m.lineOf(min(r.lowerBound, storage.length)), b = m.lineOf(min(r.upperBound, storage.length))
            for li in max(a - 1, 0)...min(b + 1, doc.lines.count - 1) {
                candidates.insert(li)
                if let bi = doc.lines[li].block {
                    for x in doc.blocks[bi].lines { candidates.insert(x) }
                }
            }
        }
        if keys.count != doc.lines.count { keys = (0..<doc.lines.count).map(styler.key) }
        var changed: [Int] = []
        for li in candidates.sorted() {
            let k = styler.key(li)
            if keys[li] != k {
                keys[li] = k
                changed.append(li)
            }
        }
        guard !changed.isEmpty else { return }
        restyleLines(changed, with: styler)
    }

    #if os(iOS)
    /// Restyle the Dataview blocks (their output changed).
    public func restyleDataview() {
        guard doc.blocks.contains(where: { if case let .code(lang, _) = $0.kind { Dataview.Language(fence: lang) != nil } else { false } }),
              let sel = host?.stylingSelection else { return }
        let styler = Styler(styleInput(selection: sel))
        var lines: [Int] = []
        for b in doc.blocks {
            guard case let .code(lang, _) = b.kind, Dataview.Language(fence: lang) != nil else { continue }
            lines += Array(b.lines)
        }
        guard keys.count == doc.lines.count else { return restyleAll() }
        let changed = lines.filter { styler.key($0) != keys[$0] }
        guard !changed.isEmpty else { return }
        for li in changed { keys[li] = styler.key(li) }
        restyleLines(changed, with: styler)
    }
    #endif

    /// Restyle `lines` (sorted), each run with the blocks it touches.
    func restyleLines(_ lines: [Int], with styler: Styler) {
        restyling = true
        storage.beginEditing()
        var i = 0
        while i < lines.count {
            var j = i
            while j + 1 < lines.count, lines[j + 1] == lines[j] + 1 { j += 1 }
            styler.apply(lines: expandToBlocks(lines[i]..<(lines[j] + 1)), to: storage)
            i = j + 1
        }
        storage.endEditing()
        restyling = false
    }

    func shiftFolds(_ range: NSRange, _ delta: Int) {
        guard !folded.isEmpty else { return }
        let oldEnd = NSMaxRange(range) - delta
        folded = Set(folded.compactMap { at in
            if at < range.location { return at }
            if at >= oldEnd { return at + delta }
            // An anchor strictly inside the edited range is dropped.
            return at == range.location ? at : nil
        })
    }

    public func toggleFold(header: Int) {
        if folded.contains(header) { folded.remove(header) } else { folded.insert(header) }
        restyleAll()
    }
}

/// Images embedded in notes, loaded off the main thread, by URL.
@MainActor
final class ImageCache {
    private var images: [URL: NSImage] = [:]
    private var loading: Set<URL> = []
    private var failed: Set<URL> = []
    var onLoad: ((URL) -> Void)?

    func image(_ url: URL) -> NSImage? { images[url] }

    /// The natural size in points (pixels ÷ the screen scale), or nil while
    /// loading / when it failed.
    func size(_ url: URL) -> CGSize? {
        if let img = images[url] { return img.size }
        if failed.contains(url) { return nil }
        load(url)
        return nil
    }

    private func load(_ url: URL) {
        guard !loading.contains(url) else { return }
        loading.insert(url)
        Task.detached(priority: .userInitiated) {
            let data: Data? = url.isFileURL ? try? Data(contentsOf: url) : try? await URLSession.shared.data(from: url).0
            await MainActor.run {
                self.loading.remove(url)
                if let data, let img = Self.decode(data) {
                    self.images[url] = img
                    self.onLoad?(url)
                } else {
                    self.failed.insert(url)
                }
            }
        }
    }

    /// The image, sized in points for the screen.
    static func decode(_ data: Data) -> NSImage? {
        #if os(macOS)
        guard let img = NSImage(data: data) else { return nil }
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        if let rep = img.representations.first, rep.pixelsWide > 0 {
            img.size = NSSize(width: CGFloat(rep.pixelsWide) / scale, height: CGFloat(rep.pixelsHigh) / scale)
        }
        return img
        #else
        return UIImage(data: data, scale: UITraitCollection.current.displayScale)
        #endif
    }
}

#if os(iOS)
extension StyleInput {
    /// With the Dataview outputs of the note at `note`.
    func withDataview(note: URL?, version: UInt64) -> StyleInput {
        var s = self
        s.dataviewVersion = version
        if let note {
            s.dataview = { lang, source in MainActor.assumeIsolated { DataviewService.shared.output(note: note, language: lang, source: source) } }
        }
        return s
    }
}
#endif
