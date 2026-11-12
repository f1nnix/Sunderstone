import AppKit
import SwiftUI

/// Renders embedded content (`![[...]]`, `![](...)`): images, transcluded notes and file cards.
final class EmbedProvider {
    static let shared = EmbedProvider()

    private var images: [String: NSImage] = [:]
    private var failed: Set<String> = []
    private var loading: Set<String> = []
    private var notes: [String: NoteEmbedRenderer] = [:]
    static var depth = 0

    enum Resource {
        case image(NSImage)
        case note(URL, String?)
        case file(URL)
        case missing(String)
        case pending
    }

    func invalidateNotes() { notes.removeAll() }

    private func parseSize(_ param: String?) -> (CGFloat?, CGFloat?) {
        guard let p = param?.trimmingCharacters(in: .whitespaces), !p.isEmpty else { return (nil, nil) }
        let parts = p.lowercased().split(separator: "x")
        let w = parts.first.flatMap { Double($0) }.map { CGFloat($0) }
        let h = parts.count > 1 ? Double(parts[1]).map { CGFloat($0) } : nil
        return (w, h)
    }

    func resolve(_ e: EmbedInfo, source: URL?, vault: Vault?) -> Resource {
        let target = e.target
        if target.hasPrefix("http://") || target.hasPrefix("https://") {
            if let img = images[target] { return .image(img) }
            if failed.contains(target) { return .missing(target) }
            loadRemote(target)
            return .pending
        }
        guard let vault else { return .missing(target) }
        let parts = target.components(separatedBy: "#")
        let path = parts[0]
        let sub = parts.count > 1 ? parts.dropFirst().joined(separator: "#") : nil
        guard let url = path.isEmpty ? source : vault.resolve(link: path, from: source) else { return .missing(path) }
        let ext = url.pathExtension.lowercased()
        if Vault.imageExtensions.contains(ext) {
            let key = url.path
            if let img = images[key] { return .image(img) }
            if let img = NSImage(contentsOf: url) {
                images[key] = img
                return .image(img)
            }
            return .missing(path)
        }
        if ext == "md" || ext.isEmpty { return .note(url, sub) }
        return .file(url)
    }

    private func loadRemote(_ s: String) {
        guard !loading.contains(s), let url = URL(string: s) else { return }
        loading.insert(s)
        URLSession.shared.dataTask(with: url) { data, _, _ in
            DispatchQueue.main.async {
                self.loading.remove(s)
                if let data, let img = NSImage(data: data) { self.images[s] = img } else { self.failed.insert(s) }
                NotificationCenter.default.post(name: .safireEmbedLoaded, object: nil)
            }
        }.resume()
    }

    func size(for e: EmbedInfo, source: URL?, vault: Vault?, maxWidth: CGFloat) -> CGSize {
        switch resolve(e, source: source, vault: vault) {
        case .image(let img):
            var s = img.size
            guard s.width > 0, s.height > 0 else { return .zero }
            let (pw, ph) = parseSize(e.param)
            if let pw, let ph { s = CGSize(width: pw, height: ph) } else if let pw { s = CGSize(width: pw, height: s.height * pw / s.width) }
            if s.width > maxWidth { s = CGSize(width: maxWidth, height: s.height * maxWidth / s.width) }
            return CGSize(width: s.width.rounded(), height: s.height.rounded())
        case .note(let url, let sub):
            guard EmbedProvider.depth < 2, let r = renderer(url: url, sub: sub, vault: vault, width: maxWidth - 34) else {
                return CGSize(width: maxWidth, height: 40)
            }
            return CGSize(width: maxWidth, height: min(r.height, 520) + 46)
        case .file:
            return CGSize(width: min(maxWidth, 420), height: 52)
        case .missing:
            return CGSize(width: min(maxWidth, 420), height: 40)
        case .pending:
            return CGSize(width: min(maxWidth, 200), height: 40)
        }
    }

    private func renderer(url: URL, sub: String?, vault: Vault?, width: CGFloat) -> NoteEmbedRenderer? {
        guard let vault else { return nil }
        let mod = vault.modificationDate(of: url)?.timeIntervalSince1970 ?? 0
        let key = "\(url.path)#\(sub ?? "")@\(Int(width))@\(mod)@\(ThemeStore.shared.theme.fontSize)"
        if let r = notes[key] { return r }
        guard let full = vault.text(of: url) else { return nil }
        let text = EmbedProvider.section(of: full, subpath: sub)
        EmbedProvider.depth += 1
        defer { EmbedProvider.depth -= 1 }
        let r = NoteEmbedRenderer(text: text, url: url, vault: vault, width: width)
        notes[key] = r
        return r
    }

    static func section(of text: String, subpath: String?) -> String {
        guard var sub = subpath?.trimmingCharacters(in: .whitespaces), !sub.isEmpty else { return stripFrontmatter(text) }
        let lines = text.components(separatedBy: "\n")
        if sub.hasPrefix("^") {
            sub.removeFirst()
            if let i = lines.firstIndex(where: { $0.hasSuffix(" ^" + sub) || $0 == "^" + sub }) {
                var line = lines[i]
                if line == "^" + sub, i > 0 {
                    // block id on its own line refers to the preceding block
                    var j = i - 1
                    while j > 0 && lines[j].isEmpty { j -= 1 }
                    var k = j
                    while k > 0 && !lines[k - 1].isEmpty { k -= 1 }
                    return lines[k...j].joined(separator: "\n")
                }
                line = String(line.dropLast(sub.count + 2))
                return line
            }
            return ""
        }
        let target = sub.split(separator: "#").last.map(String.init)?.lowercased() ?? sub.lowercased()
        var start: Int?
        var level = 0
        for (i, l) in lines.enumerated() {
            let t = l.trimmingCharacters(in: .whitespaces)
            guard t.hasPrefix("#") else { continue }
            let hashes = t.prefix { $0 == "#" }.count
            guard hashes <= 6, t.dropFirst(hashes).first == " " else { continue }
            let title = t.dropFirst(hashes).trimmingCharacters(in: .whitespaces).lowercased()
            if let s = start {
                if hashes <= level { return lines[s..<i].joined(separator: "\n") }
            } else if title == target {
                start = i
                level = hashes
            }
        }
        if let s = start { return lines[s...].joined(separator: "\n") }
        return ""
    }

    static func stripFrontmatter(_ text: String) -> String {
        guard text.hasPrefix("---\n") else { return text }
        let ns = text as NSString
        let r = ns.range(of: "\n---", options: [], range: NSRange(location: 4, length: ns.length - 4))
        guard r.location != NSNotFound else { return text }
        var end = r.max
        if end < ns.length && ns.character(at: end) == 10 { end += 1 }
        return ns.substring(from: end)
    }

    // MARK: Drawing

    func draw(_ e: EmbedInfo, source: URL?, vault: Vault?, in rect: NSRect, maxWidth: CGFloat) {
        switch resolve(e, source: source, vault: vault) {
        case .image(let img):
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(roundedRect: rect, xRadius: 4, yRadius: 4).addClip()
            img.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high.rawValue])
            NSGraphicsContext.restoreGraphicsState()
        case .note(let url, let sub):
            Palette.codeBackground.withAlphaComponent(0.55).setFill()
            NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6).fill()
            Palette.accent.setFill()
            NSRect(x: rect.minX, y: rect.minY + 6, width: 2.5, height: rect.height - 12).fill()
            let titleFont = NSFont.systemFont(ofSize: 12, weight: .semibold)
            var title = url.deletingPathExtension().lastPathComponent
            if let sub, !sub.isEmpty { title += " › " + sub }
            NSAttributedString(string: title, attributes: [.font: titleFont, .foregroundColor: Palette.muted])
                .draw(at: NSPoint(x: rect.minX + 16, y: rect.minY + 10))
            guard EmbedProvider.depth < 2, let r = renderer(url: url, sub: sub, vault: vault, width: maxWidth - 34) else { return }
            NSGraphicsContext.saveGraphicsState()
            let content = NSRect(x: rect.minX + 16, y: rect.minY + 34, width: rect.width - 24, height: rect.height - 42)
            NSBezierPath(rect: content).addClip()
            EmbedProvider.depth += 1
            r.draw(at: NSPoint(x: content.minX, y: content.minY))
            EmbedProvider.depth -= 1
            NSGraphicsContext.restoreGraphicsState()
        case .file(let url):
            drawCard(rect, icon: Vault.symbol(for: url), title: url.lastPathComponent, subtitle: url.pathExtension.uppercased() + " file")
        case .missing(let name):
            drawCard(rect, icon: "questionmark.square.dashed", title: "\"\(name)\" could not be found", subtitle: nil)
        case .pending:
            drawCard(rect, icon: "arrow.down.circle", title: "Loading…", subtitle: nil)
        }
    }

    private func drawCard(_ rect: NSRect, icon: String, title: String, subtitle: String?) {
        Palette.codeBackground.setFill()
        let box = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: 6, yRadius: 6)
        box.fill()
        Palette.border.setStroke()
        box.stroke()
        let cfg = NSImage.SymbolConfiguration(pointSize: 16, weight: .regular).applying(.init(paletteColors: [Palette.muted]))
        if let img = NSImage(systemSymbolName: icon, accessibilityDescription: nil)?.withSymbolConfiguration(cfg) {
            let s = img.size
            img.draw(in: NSRect(x: rect.minX + 12, y: rect.midY - s.height / 2, width: s.width, height: s.height), from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
        let font = NSFont.systemFont(ofSize: 13, weight: .medium)
        if let subtitle {
            NSAttributedString(string: title, attributes: [.font: font, .foregroundColor: Palette.text]).draw(at: NSPoint(x: rect.minX + 40, y: rect.minY + 8))
            NSAttributedString(string: subtitle, attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: Palette.muted]).draw(at: NSPoint(x: rect.minX + 40, y: rect.minY + 27))
        } else {
            NSAttributedString(string: title, attributes: [.font: font, .foregroundColor: Palette.muted]).draw(at: NSPoint(x: rect.minX + 40, y: rect.midY - 9))
        }
    }
}

/// Lays out a note offscreen (reading mode) so it can be drawn inside another editor.
final class NoteEmbedRenderer {
    let document: NoteDocument
    let controller: EditorController
    let height: CGFloat

    init(text: String, url: URL, vault: Vault?, width: CGFloat) {
        document = NoteDocument(url: url, text: text, vault: vault, transient: true)
        controller = EditorController(document: document, mode: .reading, interactive: false, width: max(80, width))
        controller.layoutManager.ensureLayout(for: controller.textContainer)
        height = ceil(controller.layoutManager.usedRect(for: controller.textContainer).height)
    }

    func draw(at origin: NSPoint) {
        let lm = controller.layoutManager
        let gr = lm.glyphRange(for: controller.textContainer)
        lm.drawBackground(forGlyphRange: gr, at: origin)
        lm.drawGlyphs(forGlyphRange: gr, at: origin)
    }
}

/// Popover content for Cmd-hover page previews.
final class PagePreviewController: NSViewController {
    private let doc: NoteDocument
    private let editor: EditorController
    private let subpath: String

    init(url: URL, subpath: String, vault: Vault) {
        let text = vault.text(of: url) ?? ""
        doc = NoteDocument(url: url, text: text, vault: vault, transient: true)
        editor = EditorController(document: doc, mode: .reading)
        self.subpath = subpath
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let v = NSView(frame: NSRect(x: 0, y: 0, width: 480, height: 360))
        if let sv = editor.scrollView {
            sv.frame = v.bounds
            sv.autoresizingMask = [.width, .height]
            v.addSubview(sv)
        }
        view = v
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        if !subpath.isEmpty { editor.scrollTo(subpath: subpath) }
    }
}

/// Converts rich HTML from the pasteboard into Markdown.
enum HTMLConverter {
    static func markdown(fromHTML html: String) -> String? {
        guard let data = html.data(using: .utf8),
              let attr = try? NSAttributedString(data: data, options: [.documentType: NSAttributedString.DocumentType.html,
                                                                        .characterEncoding: String.Encoding.utf8.rawValue], documentAttributes: nil) else { return nil }
        let ns = attr.string as NSString
        guard ns.length > 0 else { return nil }
        // Determine body font size and bail out for code-only content (e.g. copied from an IDE).
        var sizes: [CGFloat: Int] = [:]
        var allMono = true
        attr.enumerateAttribute(.font, in: NSRange(location: 0, length: ns.length)) { v, r, _ in
            guard let f = v as? NSFont else { return }
            sizes[f.pointSize, default: 0] += r.length
            if !f.isFixedPitch && !f.fontName.lowercased().contains("mono") && !f.fontName.lowercased().contains("courier") { allMono = false }
        }
        if allMono { return nil }
        let body = sizes.max { $0.value < $1.value }?.key ?? 12
        var out: [String] = []
        ns.enumerateSubstrings(in: NSRange(location: 0, length: ns.length), options: .byParagraphs) { _, range, _, _ in
            guard range.length > 0 else { out.append(""); return }
            var line = ""
            var headingLevel = 0
            if let f = attr.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont {
                let ratio = f.pointSize / body
                if ratio >= 1.9 { headingLevel = 1 } else if ratio >= 1.5 { headingLevel = 2 } else if ratio >= 1.25 { headingLevel = 3 }
            }
            attr.enumerateAttributes(in: range, options: []) { attrs, r, _ in
                var t = ns.substring(with: r)
                if t.isEmpty { return }
                let font = attrs[.font] as? NSFont
                let traits = font?.fontDescriptor.symbolicTraits ?? []
                let lead = String(t.prefix { $0 == " " })
                let trail = String(t.reversed().prefix { $0 == " " })
                var core = t.trimmingCharacters(in: .whitespaces)
                if !core.isEmpty {
                    if font?.isFixedPitch == true { core = "`\(core)`" }
                    if traits.contains(.italic) { core = "*\(core)*" }
                    if traits.contains(.bold) && headingLevel == 0 { core = "**\(core)**" }
                    if attrs[.strikethroughStyle] != nil { core = "~~\(core)~~" }
                    if let link = attrs[.link] {
                        let u = (link as? URL)?.absoluteString ?? "\(link)"
                        core = "[\(core)](\(u))"
                    }
                }
                t = lead + core + trail
                line += t
            }
            line = line.replacingOccurrences(of: "****", with: "").replacingOccurrences(of: "\u{2028}", with: "  \n")
            if headingLevel > 0 { line = String(repeating: "#", count: headingLevel) + " " + line.trimmingCharacters(in: .whitespaces) }
            if let ps = attr.attribute(.paragraphStyle, at: range.location, effectiveRange: nil) as? NSParagraphStyle, let list = ps.textLists.last {
                let indent = String(repeating: "\t", count: max(0, ps.textLists.count - 1))
                var stripped = line
                // remove the marker NSAttributedString inserts ("\t•\t", "\t1.\t")
                if let r = stripped.range(of: "^\\t?[^\\t]*\\t", options: .regularExpression) { stripped.removeSubrange(r) }
                let ordered = list.markerFormat.rawValue.contains("decimal")
                line = indent + (ordered ? "1. " : "- ") + stripped.trimmingCharacters(in: .whitespaces)
            }
            out.append(line)
        }
        var result = out.joined(separator: "\n")
        while result.contains("\n\n\n") { result = result.replacingOccurrences(of: "\n\n\n", with: "\n\n") }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// SwiftUI host for an editor's scroll view.
struct EditorHost: NSViewRepresentable {
    let controller: EditorController

    func makeNSView(context: Context) -> EditorContainerView {
        let v = EditorContainerView()
        v.show(controller)
        return v
    }

    func updateNSView(_ v: EditorContainerView, context: Context) {
        v.show(controller)
    }
}

final class EditorContainerView: NSView {
    private weak var current: NSScrollView?

    func show(_ c: EditorController) {
        guard let sv = c.scrollView, sv !== current else { return }
        current?.removeFromSuperview()
        sv.frame = bounds
        sv.autoresizingMask = [.width, .height]
        addSubview(sv)
        current = sv
        c.textView?.updateInsets()
    }

    override func layout() {
        super.layout()
        current?.frame = bounds
    }
}
