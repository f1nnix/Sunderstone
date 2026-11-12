import AppKit
import Observation
import CoreServices

// MARK: - File tree

@Observable
final class FileNode: Identifiable, Hashable {
    let url: URL
    var name: String
    let isFolder: Bool
    var children: [FileNode]?
    var modified: Date
    var created: Date

    var id: URL { url }
    var displayName: String { isFolder || url.pathExtension.lowercased() != "md" ? name : (name as NSString).deletingPathExtension }

    init(url: URL, isFolder: Bool, modified: Date, created: Date, children: [FileNode]? = nil) {
        self.url = url
        self.name = url.lastPathComponent
        self.isFolder = isFolder
        self.modified = modified
        self.created = created
        self.children = children
    }

    static func == (a: FileNode, b: FileNode) -> Bool { a.url == b.url }
    func hash(into h: inout Hasher) { h.combine(url) }
}

enum FileSortOrder: String, CaseIterable, Identifiable {
    case nameAsc, nameDesc, modifiedNew, modifiedOld, createdNew, createdOld
    var id: String { rawValue }
    var title: String {
        switch self {
        case .nameAsc: return "File name (A to Z)"
        case .nameDesc: return "File name (Z to A)"
        case .modifiedNew: return "Modified time (new to old)"
        case .modifiedOld: return "Modified time (old to new)"
        case .createdNew: return "Created time (new to old)"
        case .createdOld: return "Created time (old to new)"
        }
    }
}

// MARK: - Index

struct LinkRef {
    var target: String
    var line: Int
    var context: String
    var isEmbed: Bool
}

struct NoteMeta {
    var url: URL
    var title: String
    var text: String
    var modified: Date
    var created: Date
    var links: [LinkRef] = []
    var tags: [String] = []
    var headings: [(Int, String)] = []
    var aliases: [String] = []
    var properties: [(String, String)] = []
    var blockIds: [(String, String)] = []
}

struct NoteNameMatch {
    var title: String
    var subtitle: String?
    var icon: String
    var insertion: String
    var url: URL?
}

struct TagCount: Identifiable, Hashable {
    var name: String
    var count: Int
    var id: String { name.lowercased() }
}

// MARK: - Vault

@Observable
final class Vault {
    let root: URL
    var tree: FileNode
    /// Bumped whenever the metadata index changes.
    var revision = 0
    var sortOrder: FileSortOrder = .nameAsc {
        didSet { UserDefaults.standard.set(sortOrder.rawValue, forKey: "sort:\(root.path)"); rebuildTree() }
    }

    @ObservationIgnored private(set) var notes: [URL: NoteMeta] = [:]
    @ObservationIgnored private(set) var files: [URL] = []
    @ObservationIgnored private var nameIndex: [String: [URL]] = [:]
    @ObservationIgnored private var pathIndex: [String: URL] = [:]
    @ObservationIgnored private var documents: [URL: NoteDocument] = [:]
    @ObservationIgnored private var watcher: FileWatcher?
    @ObservationIgnored private var pendingRescan: DispatchWorkItem?
    @ObservationIgnored private let indexQueue = DispatchQueue(label: "safire.index", qos: .userInitiated)

    static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "bmp", "svg", "webp", "heic", "tiff", "avif"]
    static let audioExtensions: Set<String> = ["mp3", "wav", "m4a", "ogg", "3gp", "flac", "webm"]
    static let videoExtensions: Set<String> = ["mp4", "mov", "ogv", "mkv"]
    static let knownExtensions: Set<String> = imageExtensions.union(audioExtensions).union(videoExtensions).union(["md", "pdf", "canvas", "base"])

    init(root: URL) {
        self.root = root.standardizedFileURL
        self.tree = FileNode(url: root, isFolder: true, modified: Date(), created: Date(), children: [])
        if let raw = UserDefaults.standard.string(forKey: "sort:\(root.path)"), let s = FileSortOrder(rawValue: raw) { sortOrder = s }
        rescan(full: true)
        watcher = FileWatcher(path: self.root.path) { [weak self] _ in self?.scheduleRescan() }
    }

    var name: String { root.lastPathComponent }

    static func isEmbeddable(_ url: URL) -> Bool {
        let e = url.pathExtension.lowercased()
        return imageExtensions.contains(e) || audioExtensions.contains(e) || videoExtensions.contains(e) || e == "pdf"
    }

    static func symbol(for url: URL) -> String {
        let e = url.pathExtension.lowercased()
        if e == "md" { return "doc.text" }
        if imageExtensions.contains(e) { return "photo" }
        if audioExtensions.contains(e) { return "waveform" }
        if videoExtensions.contains(e) { return "film" }
        if e == "pdf" { return "doc.richtext" }
        if e == "canvas" { return "rectangle.3.group" }
        return "doc"
    }

    func relativePath(_ url: URL) -> String {
        let p = url.standardizedFileURL.path
        let r = root.path
        if p == r { return "" }
        if p.hasPrefix(r + "/") { return String(p.dropFirst(r.count + 1)) }
        return p
    }

    func contains(_ url: URL) -> Bool {
        url.standardizedFileURL.path.hasPrefix(root.path + "/")
    }

    // MARK: Scanning

    private func scheduleRescan() {
        pendingRescan?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.rescan(full: false) }
        pendingRescan = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: w)
    }

    private func shouldShow(_ url: URL, isFolder: Bool) -> Bool {
        let name = url.lastPathComponent
        if name.hasPrefix(".") { return false }
        if isFolder { return true }
        let e = url.pathExtension.lowercased()
        return AppSettings.shared.showAllFileTypes || Vault.knownExtensions.contains(e)
    }

    private func scan(_ dir: URL, into files: inout [URL]) -> [FileNode] {
        let keys: [URLResourceKey] = [.isDirectoryKey, .contentModificationDateKey, .creationDateKey]
        guard let items = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) else { return [] }
        var nodes: [FileNode] = []
        for u in items {
            let v = try? u.resourceValues(forKeys: Set(keys))
            let isDir = v?.isDirectory ?? false
            guard shouldShow(u, isFolder: isDir) else { continue }
            let su = u.standardizedFileURL
            let node = FileNode(url: su, isFolder: isDir, modified: v?.contentModificationDate ?? Date(), created: v?.creationDate ?? Date())
            if isDir { node.children = scan(su, into: &files) } else { files.append(su) }
            nodes.append(node)
        }
        return sort(nodes)
    }

    private func sort(_ nodes: [FileNode]) -> [FileNode] {
        nodes.sorted { a, b in
            if a.isFolder != b.isFolder { return a.isFolder }
            switch sortOrder {
            case .nameAsc: return a.name.localizedStandardCompare(b.name) == .orderedAscending
            case .nameDesc: return a.name.localizedStandardCompare(b.name) == .orderedDescending
            case .modifiedNew: return a.modified > b.modified
            case .modifiedOld: return a.modified < b.modified
            case .createdNew: return a.created > b.created
            case .createdOld: return a.created < b.created
            }
        }
    }

    func rebuildTree() {
        var f: [URL] = []
        let children = scan(root, into: &f)
        let t = FileNode(url: root, isFolder: true, modified: Date(), created: Date(), children: children)
        tree = t
    }

    func rescan(full: Bool) {
        var found: [URL] = []
        let children = scan(root, into: &found)
        tree = FileNode(url: root, isFolder: true, modified: Date(), created: Date(), children: children)
        files = found
        rebuildNameIndex()
        // reindex changed notes
        let md = found.filter { $0.pathExtension.lowercased() == "md" }
        var toIndex: [URL] = []
        let mdSet = Set(md)
        for u in md {
            let mod = (try? u.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? Date()
            if full || notes[u] == nil || notes[u]!.modified < mod { toIndex.append(u) }
        }
        for u in notes.keys where !mdSet.contains(u) { notes[u] = nil }
        // reload open documents changed on disk
        for (u, doc) in documents where toIndex.contains(u) { doc.reloadFromDisk() }
        if toIndex.isEmpty { revision += 1; return }
        if full && toIndex.count > 50 {
            indexQueue.async {
                let metas = toIndex.compactMap { Vault.buildMeta(url: $0) }
                DispatchQueue.main.async {
                    for m in metas { self.notes[m.url] = m }
                    self.revision += 1
                    self.restyleOpenDocuments()
                }
            }
        } else {
            for u in toIndex { if let m = Vault.buildMeta(url: u) { notes[u] = m } }
            revision += 1
            if !full { restyleOpenDocuments() }
        }
    }

    private func rebuildNameIndex() {
        var n: [String: [URL]] = [:]
        var p: [String: URL] = [:]
        for u in files {
            let rel = relativePath(u).lowercased()
            p[rel] = u
            let base = u.lastPathComponent.lowercased()
            if u.pathExtension.lowercased() == "md" {
                let noExt = (base as NSString).deletingPathExtension
                n[noExt, default: []].append(u)
                p[(rel as NSString).deletingPathExtension] = u
            }
            n[base, default: []].append(u)
        }
        nameIndex = n
        pathIndex = p
    }

    @ObservationIgnored private var lastRestyleNames: Set<String> = []

    private func restyleOpenDocuments() {
        // link resolution status may have changed
        let names = Set(nameIndex.keys)
        guard names != lastRestyleNames else { return }
        lastRestyleNames = names
        EmbedProvider.shared.invalidateNotes()
        for d in documents.values { d.restyleAll() }
    }

    static func buildMeta(url: URL) -> NoteMeta? {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let v = try? url.resourceValues(forKeys: [.contentModificationDateKey, .creationDateKey])
        return buildMeta(url: url, text: text, modified: v?.contentModificationDate ?? Date(), created: v?.creationDate ?? Date())
    }

    static func buildMeta(url: URL, text: String, modified: Date, created: Date) -> NoteMeta {
        var meta = NoteMeta(url: url, title: url.deletingPathExtension().lastPathComponent, text: text, modified: modified, created: created)
        let ns = text as NSString
        let parser = BlockParser(ns)
        let blocks = parser.parse()
        var lineNo: [Int: Int] = [:]
        for (i, l) in parser.lines.enumerated() { lineNo[l.range.location] = i }
        for b in blocks {
            switch b.kind {
            case .code, .math, .comment:
                continue
            case .frontmatter:
                let fm = Frontmatter.parse(ns.substring(with: b.range))
                meta.properties = fm.pairs
                meta.aliases = fm.list("aliases") + fm.list("alias")
                meta.tags += (fm.list("tags") + fm.list("tag")).map { $0.hasPrefix("#") ? String($0.dropFirst()) : $0 }
                for (_, v) in fm.pairs where v.contains("[[") {
                    for t in InlineParser.parse(v as NSString, range: NSRange(location: 0, length: (v as NSString).length)) {
                        if case .wikilink(let target) = t.kind { meta.links.append(LinkRef(target: target, line: 0, context: v, isEmbed: false)) }
                    }
                }
                continue
            case .heading(let level):
                let l = b.lines[0]
                meta.headings.append((level, ns.substring(with: l.content).trimmingCharacters(in: .whitespaces)))
            case .setextHeading(let level):
                meta.headings.append((level, b.lines.dropLast().map { ns.substring(with: $0.content) }.joined(separator: " ")))
            default:
                break
            }
            for l in b.lines {
                if l.isFence { continue }
                let lineText = ns.substring(with: l.range)
                let n = lineNo[l.range.location] ?? 0
                for t in InlineParser.parse(ns, range: l.content) {
                    switch t.kind {
                    case .wikilink(let target):
                        meta.links.append(LinkRef(target: target, line: n, context: lineText, isEmbed: false))
                    case .embed(let target, _):
                        meta.links.append(LinkRef(target: target, line: n, context: lineText, isEmbed: true))
                    case .link(let u):
                        if URL(string: u)?.scheme == nil {
                            var target = u.removingPercentEncoding ?? u
                            if target.lowercased().hasSuffix(".md") { target = String(target.dropLast(3)) }
                            meta.links.append(LinkRef(target: target, line: n, context: lineText, isEmbed: false))
                        }
                    case .tag(let name):
                        meta.tags.append(name)
                    case .blockId:
                        let id = ns.substring(with: t.range).dropFirst()
                        let body = lineText.replacingOccurrences(of: " ^" + id, with: "")
                        meta.blockIds.append((String(id), body))
                    default: break
                    }
                }
            }
        }
        return meta
    }

    // MARK: Documents

    func document(for url: URL) -> NoteDocument {
        let u = url.standardizedFileURL
        if let d = documents[u] { return d }
        let text = (try? String(contentsOf: u, encoding: .utf8)) ?? ""
        let d = NoteDocument(url: u, text: text, vault: self)
        documents[u] = d
        return d
    }

    func openDocumentIfLoaded(_ url: URL) -> NoteDocument? { documents[url.standardizedFileURL] }

    func closeDocument(_ url: URL) {
        let u = url.standardizedFileURL
        guard let d = documents[u] else { return }
        d.save()
        if d.attachedControllers.isEmpty { documents[u] = nil }
    }

    func saveAll() {
        for d in documents.values { d.save() }
    }

    func noteDidSave(url: URL, text: String) {
        let v = try? url.resourceValues(forKeys: [.contentModificationDateKey, .creationDateKey])
        notes[url] = Vault.buildMeta(url: url, text: text, modified: v?.contentModificationDate ?? Date(), created: v?.creationDate ?? Date())
        EmbedProvider.shared.invalidateNotes()
        revision += 1
    }

    func text(of url: URL) -> String? {
        if let d = documents[url.standardizedFileURL] { return d.text }
        if let m = notes[url.standardizedFileURL] { return m.text }
        return try? String(contentsOf: url, encoding: .utf8)
    }

    func modificationDate(of url: URL) -> Date? { notes[url.standardizedFileURL]?.modified }

    // MARK: Link resolution

    func resolve(link raw: String, from source: URL?) -> URL? {
        var t = raw
        if let bar = t.firstIndex(of: "|") { t = String(t[..<bar]) }
        if let hash = t.firstIndex(of: "#") { t = String(t[..<hash]) }
        t = t.trimmingCharacters(in: .whitespaces)
        if t.isEmpty { return source }
        let lower = t.lowercased()
        if lower.contains("/") {
            var key = lower
            if key.hasPrefix("/") { key.removeFirst() }
            if let u = pathIndex[key] { return u }
            if let source {
                let dir = relativePath(source.deletingLastPathComponent()).lowercased()
                let joined = ((dir.isEmpty ? key : dir + "/" + key) as NSString).standardizingPath
                if let u = pathIndex[joined] { return u }
            }
            if let last = lower.split(separator: "/").last, let cands = nameIndex[String(last)], cands.count == 1 { return cands[0] }
            return nil
        }
        guard let cands = nameIndex[lower], !cands.isEmpty else { return nil }
        if cands.count == 1 { return cands[0] }
        if let source {
            let dir = source.deletingLastPathComponent().standardizedFileURL
            if let same = cands.first(where: { $0.deletingLastPathComponent().standardizedFileURL == dir }) { return same }
        }
        return cands.min { relativePath($0).count < relativePath($1).count }
    }

    func linkText(for target: URL, from source: URL?, embed: Bool) -> String {
        let isMD = target.pathExtension.lowercased() == "md"
        var name = isMD ? target.deletingPathExtension().lastPathComponent : target.lastPathComponent
        let key = name.lowercased()
        if (nameIndex[key]?.count ?? 0) > 1 {
            let rel = relativePath(target)
            name = isMD ? (rel as NSString).deletingPathExtension : rel
        }
        if AppSettings.shared.useWikilinks {
            return (embed ? "!" : "") + "[[\(name)]]"
        }
        let rel = relativePath(target).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? relativePath(target)
        return (embed ? "!" : "") + "[\(target.deletingPathExtension().lastPathComponent)](\(rel))"
    }

    // MARK: Queries

    var noteURLs: [URL] { files.filter { $0.pathExtension.lowercased() == "md" } }

    func headings(of url: URL) -> [(Int, String)] {
        if let d = documents[url.standardizedFileURL] { return d.model.headings.map { ($0.level, $0.text) } }
        return notes[url.standardizedFileURL]?.headings ?? []
    }

    func blocks(of url: URL, currentText: String?) -> [(String, String)] {
        if let currentText {
            return Vault.buildMeta(url: url, text: currentText, modified: Date(), created: Date()).blockIds
        }
        return notes[url.standardizedFileURL]?.blockIds ?? []
    }

    func searchNoteNames(_ query: String, limit: Int) -> [NoteNameMatch] {
        var scored: [(Int, NoteNameMatch)] = []
        let q = query.trimmingCharacters(in: .whitespaces)
        for u in files {
            let isMD = u.pathExtension.lowercased() == "md"
            let title = isMD ? u.deletingPathExtension().lastPathComponent : u.lastPathComponent
            let rel = relativePath(u)
            let folder = (rel as NSString).deletingLastPathComponent
            let insertion = linkText(for: u, from: nil, embed: false).replacingOccurrences(of: "[[", with: "").replacingOccurrences(of: "]]", with: "")
            if let s = Fuzzy.score(q, title) ?? Fuzzy.score(q, rel).map({ $0 - 10 }) {
                scored.append((s + (isMD ? 5 : 0), NoteNameMatch(title: title, subtitle: folder.isEmpty ? nil : folder, icon: Vault.symbol(for: u), insertion: insertion, url: u)))
            }
            if isMD, let aliases = notes[u]?.aliases {
                for a in aliases {
                    if let s = Fuzzy.score(q, a) {
                        scored.append((s, NoteNameMatch(title: a, subtitle: "→ " + title, icon: "arrow.turn.down.right", insertion: insertion + "|" + a, url: u)))
                    }
                }
            }
        }
        if q.isEmpty {
            scored.sort { ($0.1.url.flatMap { notes[$0]?.modified } ?? .distantPast) > ($1.1.url.flatMap { notes[$0]?.modified } ?? .distantPast) }
        } else {
            scored.sort { $0.0 > $1.0 }
        }
        return Array(scored.prefix(limit).map { $0.1 })
    }

    func allTags() -> [TagCount] {
        var counts: [String: (String, Int)] = [:]
        for m in notes.values {
            for t in m.tags {
                let k = t.lowercased()
                if let e = counts[k] { counts[k] = (e.0, e.1 + 1) } else { counts[k] = (t, 1) }
            }
        }
        return counts.values.map { TagCount(name: $0.0, count: $0.1) }.sorted { $0.name.lowercased() < $1.name.lowercased() }
    }

    struct Backlink: Identifiable {
        let id = UUID()
        var source: URL
        var line: Int
        var context: String
    }

    func backlinks(to url: URL) -> [URL: [Backlink]] {
        let target = url.standardizedFileURL
        var result: [URL: [Backlink]] = [:]
        for m in notes.values where m.url != target {
            for l in m.links where resolve(link: l.target, from: m.url) == target {
                result[m.url, default: []].append(Backlink(source: m.url, line: l.line, context: l.context))
            }
        }
        return result
    }

    func unlinkedMentions(of url: URL) -> [URL: [Backlink]] {
        let target = url.standardizedFileURL
        let names = [target.deletingPathExtension().lastPathComponent] + (notes[target]?.aliases ?? [])
        let patterns = names.filter { $0.count >= 3 }.compactMap { try? NSRegularExpression(pattern: "\\b" + NSRegularExpression.escapedPattern(for: $0) + "\\b", options: [.caseInsensitive]) }
        guard !patterns.isEmpty else { return [:] }
        var result: [URL: [Backlink]] = [:]
        let linked = Set(backlinks(to: target).keys)
        for m in notes.values where m.url != target && !linked.contains(m.url) {
            for (i, line) in m.text.components(separatedBy: "\n").enumerated() {
                if line.contains("[[") { continue }
                let ns = line as NSString
                if patterns.contains(where: { $0.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) != nil }) {
                    result[m.url, default: []].append(Backlink(source: m.url, line: i, context: line))
                }
            }
        }
        return result
    }

    // MARK: File operations

    func uniqueURL(in folder: URL, base: String, ext: String) -> URL {
        var candidate = folder.appendingPathComponent(ext.isEmpty ? base : "\(base).\(ext)")
        var n = 1
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = folder.appendingPathComponent(ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)")
            n += 1
        }
        return candidate
    }

    func folderForNewNote(current: URL?) -> URL {
        let s = AppSettings.shared
        switch s.newNoteLocation {
        case .vaultRoot: return root
        case .currentFolder: return current?.deletingLastPathComponent() ?? root
        case .specifiedFolder:
            let f = root.appendingPathComponent(s.newNoteFolder)
            try? FileManager.default.createDirectory(at: f, withIntermediateDirectories: true)
            return f
        }
    }

    @discardableResult
    func createNote(in folder: URL, name: String = "Untitled", content: String = "") -> URL? {
        let url = uniqueURL(in: folder, base: name, ext: "md")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try content.write(to: url, atomically: true, encoding: .utf8)
            rescan(full: false)
            return url.standardizedFileURL
        } catch {
            NSLog("Safire: create note failed: \(error)")
            return nil
        }
    }

    /// Creates the note a link points to (honouring folders in the link path).
    func createNote(forLink link: String, from source: URL?) -> URL? {
        var t = link
        if let bar = t.firstIndex(of: "|") { t = String(t[..<bar]) }
        if let hash = t.firstIndex(of: "#") { t = String(t[..<hash]) }
        t = t.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty else { return nil }
        if t.lowercased().hasSuffix(".md") { t = String(t.dropLast(3)) }
        let parts = t.split(separator: "/").map(String.init)
        var folder = parts.count > 1 ? root : folderForNewNote(current: source)
        for p in parts.dropLast() { folder.appendPathComponent(p) }
        let url = folder.appendingPathComponent(parts.last! + ".md")
        if FileManager.default.fileExists(atPath: url.path) { return url }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? "".write(to: url, atomically: true, encoding: .utf8)
        rescan(full: false)
        return url.standardizedFileURL
    }

    @discardableResult
    func createFolder(in parent: URL, name: String = "Untitled") -> URL? {
        let url = uniqueURL(in: parent, base: name, ext: "")
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            rescan(full: false)
            return url
        } catch { return nil }
    }

    /// Renames/moves a file or folder; updates links across the vault when enabled.
    @discardableResult
    func move(_ url: URL, to newURL: URL) -> URL? {
        let src = url.standardizedFileURL
        let dst = newURL.standardizedFileURL
        guard src != dst, !FileManager.default.fileExists(atPath: dst.path) else { return nil }
        let oldName = src.deletingPathExtension().lastPathComponent
        let wasMD = src.pathExtension.lowercased() == "md"
        let oldRel = (relativePath(src) as NSString).deletingPathExtension
        for d in documents.values { d.save() }
        do {
            try FileManager.default.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: src, to: dst)
        } catch {
            NSLog("Safire: move failed: \(error)")
            return nil
        }
        // re-key open documents
        for (u, d) in documents {
            if u == src {
                documents[u] = nil
                documents[dst] = d
                d.moved(to: dst)
            } else if u.path.hasPrefix(src.path + "/") {
                let rest = String(u.path.dropFirst(src.path.count))
                let nu = URL(fileURLWithPath: dst.path + rest)
                documents[u] = nil
                documents[nu] = d
                d.moved(to: nu)
            }
        }
        if wasMD, AppSettings.shared.autoUpdateLinks {
            let newName = dst.deletingPathExtension().lastPathComponent
            let newRel = (relativePath(dst) as NSString).deletingPathExtension
            if newName != oldName || newRel != oldRel { updateLinks(from: [oldName, oldRel], to: newName, src: src) }
        }
        rescan(full: false)
        return dst
    }

    private func updateLinks(from oldNames: [String], to newName: String, src: URL) {
        let alternatives = oldNames.map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "|")
        guard let re = try? NSRegularExpression(pattern: "(!?\\[\\[)(\(alternatives))((?:#[^\\]|]*)?(?:\\|[^\\]]*)?\\]\\])", options: [.caseInsensitive]) else { return }
        for (u, m) in notes {
            let text = documents[u]?.text ?? m.text
            let ns = text as NSString
            let replaced = re.stringByReplacingMatches(in: text, range: NSRange(location: 0, length: ns.length), withTemplate: "$1\(NSRegularExpression.escapedTemplate(for: newName))$3")
            guard replaced != text else { continue }
            if let d = documents[u] {
                d.setText(replaced, markClean: false)
                d.save()
            } else {
                try? replaced.write(to: u, atomically: true, encoding: .utf8)
            }
        }
        _ = src
    }

    func rename(_ url: URL, to newName: String) -> URL? {
        var name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !name.contains("/") else { return nil }
        let isFolder = (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
        if !isFolder && url.pathExtension.lowercased() == "md" && !name.lowercased().hasSuffix(".md") { name += ".md" }
        else if !isFolder && !url.pathExtension.isEmpty && (name as NSString).pathExtension.isEmpty { name += "." + url.pathExtension }
        return move(url, to: url.deletingLastPathComponent().appendingPathComponent(name))
    }

    func delete(_ url: URL) {
        documents[url.standardizedFileURL]?.save()
        documents[url.standardizedFileURL] = nil
        do {
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        } catch {
            NSLog("Safire: delete failed: \(error)")
        }
        rescan(full: false)
    }

    func duplicate(_ url: URL) -> URL? {
        let ext = url.pathExtension
        let base = url.deletingPathExtension().lastPathComponent
        let dst = uniqueURL(in: url.deletingLastPathComponent(), base: base, ext: ext)
        do {
            try FileManager.default.copyItem(at: url, to: dst)
            rescan(full: false)
            return dst
        } catch { return nil }
    }

    // MARK: Attachments

    func attachmentFolder(near note: URL?) -> URL {
        let setting = AppSettings.shared.attachmentFolder.trimmingCharacters(in: .whitespaces)
        var folder: URL
        if setting.isEmpty || setting == "/" {
            folder = root
        } else if setting == "./" || setting == "." {
            folder = note?.deletingLastPathComponent() ?? root
        } else if setting.hasPrefix("./") {
            folder = (note?.deletingLastPathComponent() ?? root).appendingPathComponent(String(setting.dropFirst(2)))
        } else {
            folder = root.appendingPathComponent(setting)
        }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    func writeAttachment(data: Data, preferredName: String, near note: URL?) -> URL? {
        let folder = attachmentFolder(near: note)
        let ext = (preferredName as NSString).pathExtension
        let base = (preferredName as NSString).deletingPathExtension
        let url = uniqueURL(in: folder, base: base, ext: ext)
        do {
            try data.write(to: url)
            rescan(full: false)
            return url
        } catch { return nil }
    }

    func importAttachment(from src: URL, near note: URL?) -> URL? {
        let folder = attachmentFolder(near: note)
        let url = uniqueURL(in: folder, base: src.deletingPathExtension().lastPathComponent, ext: src.pathExtension)
        do {
            try FileManager.default.copyItem(at: src, to: url)
            rescan(full: false)
            return url
        } catch { return nil }
    }
}

// MARK: - FSEvents watcher

final class FileWatcher {
    private var stream: FSEventStreamRef?
    private let callback: ([String]) -> Void

    init(path: String, callback: @escaping ([String]) -> Void) {
        self.callback = callback
        var ctx = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        let cb: FSEventStreamCallback = { _, info, count, paths, _, _ in
            guard let info else { return }
            let me = Unmanaged<FileWatcher>.fromOpaque(info).takeUnretainedValue()
            let arr = (unsafeBitCast(paths, to: NSArray.self) as? [String]) ?? []
            me.callback(arr)
        }
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer)
        stream = FSEventStreamCreate(nil, cb, &ctx, [path] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.3, flags)
        if let stream {
            FSEventStreamSetDispatchQueue(stream, DispatchQueue.main)
            FSEventStreamStart(stream)
        }
    }

    deinit {
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
    }
}

// MARK: - Frontmatter

struct Frontmatter {
    var pairs: [(String, String)] = []
    var lists: [String: [String]] = [:]

    func list(_ key: String) -> [String] {
        if let l = lists[key.lowercased()] { return l }
        if let v = pairs.first(where: { $0.0.lowercased() == key.lowercased() })?.1, !v.isEmpty {
            var s = v.trimmingCharacters(in: .whitespaces)
            if s.hasPrefix("[") && s.hasSuffix("]") { s = String(s.dropFirst().dropLast()) }
            return s.split(separator: ",").map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " \"'")) }.filter { !$0.isEmpty }
        }
        return []
    }

    /// Minimal YAML reader: `key: value`, inline lists and `- item` lists.
    static func parse(_ block: String) -> Frontmatter {
        var fm = Frontmatter()
        var currentKey: String?
        for raw in block.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
            let t = line.trimmingCharacters(in: .whitespaces)
            if t == "---" || t == "..." || t.isEmpty || t.hasPrefix("#") { continue }
            if t.hasPrefix("- "), let k = currentKey {
                let item = String(t.dropFirst(2)).trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
                fm.lists[k.lowercased(), default: []].append(item)
                continue
            }
            if let colon = line.firstIndex(of: ":"), !line.hasPrefix(" ") {
                let key = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
                let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
                fm.pairs.append((key, value.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))))
                currentKey = key
            }
        }
        // merge list values into pairs for display
        for (i, p) in fm.pairs.enumerated() where p.1.isEmpty {
            if let l = fm.lists[p.0.lowercased()] { fm.pairs[i].1 = l.joined(separator: ", ") }
        }
        return fm
    }
}
