// What is known of a file before it is shown: enough to give it its place,
// so that nothing moves when it loads.

#if canImport(UIKit)
public import SunderstoneBlocks
import CoreGraphics
public import Foundation
import UIKit

public struct FileFacts: Equatable, Sendable {
    public var url: URL
    public var bytes: Int64 = 0
    /// What can be made of it: a broken PDF is only a file.
    public var kind: FileKind
    /// On this device, and not only in iCloud.
    public var isHere = true
    var changed: Date?
    /// Height to width: of a page, of the picture of a film.
    var ratio: CGFloat?
    /// Of a PDF.
    public var pages = 0
    /// Of a recording.
    public var seconds: Double?
    /// How a text starts: for its height.
    var start = ""
    var rows = 0

    public init?(_ url: URL, _ kind: FileKind) {
        self.url = url
        self.kind = kind
        var s = stat()
        guard stat(url.path(percentEncoded: false), &s) == 0, s.st_mode & S_IFMT == S_IFREG else { return nil }
        bytes = s.st_size
        changed = Date(timeIntervalSince1970: Double(s.st_mtimespec.tv_sec) + Double(s.st_mtimespec.tv_nsec) / 1e9)
        // Reading a file that is only in iCloud would wait for all of it.
        isHere = s.st_flags & UInt32(SF_DATALESS) == 0
        guard isHere else {
            self.kind = .other
            return
        }
        switch kind {
        case .pdf:
            guard let d = CGPDFDocument(url as CFURL) else {
                self.kind = .other
                return
            }
            pages = d.numberOfPages
            // One with a password says so in its place.
            guard let p = d.page(at: 1) else {
                if d.isEncrypted { ratio = 1.414 } else { self.kind = .other }
                return
            }
            let box = p.getBoxRect(.cropBox), turned = p.rotationAngle % 180 != 0
            ratio = box.width > 0 && box.height > 0 ? (turned ? box.width / box.height : box.height / box.width) : 1.414
        case .video:
            let h = MovieHeader.read(url)
            seconds = h?.seconds
            // Only sound, in a file for films.
            if let h, h.width == nil {
                self.kind = .audio
                return
            }
            ratio = h.flatMap { h in h.width.flatMap { w in h.height.map { $0 / w } } } ?? 9 / 16
        case .audio: seconds = MovieHeader.read(url)?.seconds
        case .text, .table:
            guard let text = Self.text(url, most: 12000) else {
                self.kind = .other
                return
            }
            if kind == .table { rows = DelimitedText(text, limit: 40).rows.count } else { start = String(text.prefix(6000)) }
        case .canvas:
            guard let c = (try? Data(contentsOf: url)).flatMap(CanvasFile.init) else {
                self.kind = .other
                return
            }
            let b = c.bounds
            ratio = b.width > 0 ? b.height / b.width : 0.5
        case .image, .base, .note, .web, .other: break
        }
    }

    private static let known = Locked<[String: FileFacts]>([:])

    /// Read once: a file is in many notes, and a note is opened many times.
    static func of(_ url: URL, _ kind: FileKind) -> FileFacts? {
        let path = url.path(percentEncoded: false)
        if let k = known.with({ $0[path] }), k.isFresh { return k }
        let new = FileFacts(url, kind)
        known.with { all in
            if all.count > 5000 { all.removeAll() }
            all[path] = new
        }
        return new
    }

    /// The same file, as it was.
    public var isFresh: Bool {
        guard let now = FileFacts(url, .other) else { return false }
        return now.bytes == bytes && now.changed == changed && now.isHere == isHere
    }

    /// `PDF · 1,2 МБ`.
    public var about: String {
        let ext = url.pathExtension.uppercased(), size = bytes.formatted(.byteCount(style: .file).locale(Language.locale))
        return [ext, isHere ? size : tr("\(size), в iCloud")].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// The text of a file, whatever it was written in; nil: it isn't text.
    static func text(_ url: URL, most: Int) -> String? {
        guard let f = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? f.close() }
        guard var d = try? f.read(upToCount: most) else { return "" }
        if d.starts(with: [0xFF, 0xFE]) || d.starts(with: [0xFE, 0xFF]) { return String(data: d.count % 2 == 0 ? d : d.dropLast(), encoding: .utf16) }
        if d.contains(0) { return nil }
        if d.count == most {
            // Not in the middle of a letter.
            for _ in 0..<4 {
                if let s = String(data: d, encoding: .utf8) { return s }
                d.removeLast()
            }
        }
        return String(data: d, encoding: .utf8) ?? String(data: d, encoding: .windowsCP1251) ?? String(decoding: d, as: UTF8.self)
    }
}

/// The parts of a file's block.
enum FileLook {
    /// Over the edge that changes the height.
    static let least: CGFloat = 120, most: CGFloat = 3000

    static func width(_ ref: FileReference, in width: CGFloat) -> CGFloat { ref.width.map { min(max(CGFloat($0), min(220, width)), width) } ?? width }

    /// The tallest a block gets by itself: on a phone the note must still
    /// be seen around it, or there's nothing to scroll it by.
    static func tallest(_ width: CGFloat) -> CGFloat { min(620, (width * 1.2).rounded()) }
}

extension EditorStyle {
    /// The strip with a file's name and buttons; a recording under it.
    var strip: CGFloat { max(36, scaled(36)) }
    var sound: CGFloat { max(46, scaled(46)) }
}

extension ImageStore {
    /// nil: there's no such file.
    func facts(_ ref: FileReference) -> FileFacts? {
        let path = ref.path
        if let k = files.with({ $0[path] }) { return k }
        let f = locate(path).flatMap { FileFacts.of($0, ref.kind) }
        files.with { $0[path] = .some(f) }
        return f
    }

    /// The kind of block it is; nil: the drawn card of a note or a link.
    func shownKind(_ ref: FileReference) -> FileKind? {
        switch ref.kind {
        case .note, .web: return nil
        case let kind:
            guard let f = facts(ref) else { return nil }
            return kind == .base && !FileHost.hasBases ? .other : f.kind
        }
    }

    /// Whether the file came, went or changed since it was looked at.
    func isStale(_ ref: FileReference) -> Bool {
        guard ref.kind != .web, ref.kind != .note, let known = files.with({ $0[ref.path] }) else { return false }
        let stale = known.map { !$0.isFresh || locate(ref.path) != $0.url } ?? (locate(ref.path) != nil)
        if stale { files.with { $0[ref.path] = nil } }
        return stale
    }
}

extension Measurer {
    /// Its height by what is known without the disk: a note may have a
    /// hundred files, and opens before they are all read.
    func guess(_ ref: FileReference, width: CGFloat) -> CGFloat {
        if images.files.with({ $0[ref.path] }) != nil { return height(ref, width: width) }
        let width = FileLook.width(ref, in: width)
        guard ref.kind.isShown else { return style.cardHeight }
        if ref.kind == .audio { return style.strip + style.sound }
        if let asked = ref.shownHeight { return min(max(CGFloat(asked), FileLook.least), FileLook.most) }
        return style.strip + (ref.kind == .pdf ? FileLook.tallest(width) : ref.kind == .video ? (width * 9 / 16).rounded() : 360)
    }

    /// The block of a file: its strip and what is in it.
    func height(_ ref: FileReference, width: CGFloat) -> CGFloat {
        guard let kind = images.shownKind(ref), kind.isShown, let facts = images.facts(ref) else { return style.cardHeight }
        let width = FileLook.width(ref, in: width)
        if kind != .audio, let asked = ref.shownHeight { return min(max(CGFloat(asked), FileLook.least), FileLook.most) }
        let tallest = FileLook.tallest(width)
        let inside: CGFloat = switch kind {
        case .pdf, .video: min(((facts.ratio ?? 1) * width).rounded(), tallest)
        case .canvas: min(max(((facts.ratio ?? 0.5) * width).rounded() + 24, 180), tallest)
        case .audio: style.sound
        case .table: min(CGFloat(max(1, facts.rows)) * SheetView.rowHeight(style) + 1, 360)
        case .text: min(lines(facts.start, width) + 2 * TextBody.pad, 360)
        default: min(380, tallest)
        }
        return style.strip + inside
    }

    /// The height of a program's text, as `TextBody` shows it.
    private func lines(_ text: String, _ width: CGFloat) -> CGFloat {
        let font = TextBody.font(style), room = width - 2 * TextBody.pad
        let r = (text as NSString).boundingRect(with: CGSize(width: room, height: 4000), options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: TextBody.attributes(font, style), context: nil)
        return max(r.height.rounded(.up), font.lineHeight)
    }
}
#endif
