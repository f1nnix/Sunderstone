// The checks of docs/tz-v1.md, section 10, run inside the real app: time to
// open, time of a key, scrolling, and that nothing moves by itself.

#if canImport(UIKit)
public import Foundation
import SunderstoneBlocks
import UIKit

@MainActor public final class EditorScenario {
    private let editor: BlockEditorView
    private var report: [String: Any] = [:]

    public init(_ editor: BlockEditorView) { self.editor = editor }

    /// Runs everything on `notes` (copies: they are only read). The result
    /// is JSON.
    public func run(_ notes: [URL], images: @escaping (URL) -> ImageStore) async -> Data {
        report["frame_ms"] = 1000.0 / Double(editor.window?.screen.maximumFramesPerSecond ?? 60)
        report["size"] = "\(Int(editor.bounds.width))x\(Int(editor.bounds.height))"
        for url in notes {
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            var r: [String: Any] = ["bytes": text.utf8.count]
            let only = ProcessInfo.processInfo.environment["SUNDERSTONE_ONLY"]?.split(separator: ",").map(String.init)
            func wanted(_ part: String) -> Bool { only?.contains(part) ?? true }
            await open(text, url, images, &r)
            r["blocks"] = editor.document.blocks.count
            if wanted("scroll") { await scroll(&r) }
            if wanted("typing") { await typing(&r) }
            r["typing_undone"] = editor.document.text == text
            if editor.document.text != text { r["typing_left"] = Self.difference(text, editor.document.text) }
            if wanted("modes") { await modes(&r) }
            if wanted("calm") { await calm(text, &r) }
            if wanted("folding") { await folding(text, &r) }
            if only?.contains("toggling") == true { await toggling(&r) }
            report[url.lastPathComponent] = r
            editor.open(BlockDocument(text: text), images: images(url))
        }
        return (try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])) ?? Data()
    }

    private func ms(_ body: () -> Void) -> Double {
        let t = CACurrentMediaTime()
        body()
        return (CACurrentMediaTime() - t) * 1000
    }

    /// Work until the frame is handed to the system.
    private func frame(_ body: () -> Void) -> Double {
        let a = ms(body), b = ms { editor.layoutIfNeeded() }, c = ms { CATransaction.flush() }
        if a + b + c > 8 { slow.append("\((a * 10).rounded() / 10)+\((b * 10).rounded() / 10)+\((c * 10).rounded() / 10)") }
        return a + b + c
    }
    /// Frames over 8 ms: the change, layout, handing over.
    private var slow: [String] = []

    private func summary(_ x: [Double]) -> [String: Double] {
        guard !x.isEmpty else { return [:] }
        let s = x.sorted()
        func round(_ v: Double) -> Double { (v * 100).rounded() / 100 }
        return ["median": round(s[s.count / 2]), "p95": round(s[min(s.count - 1, s.count * 95 / 100)]), "max": round(s[s.count - 1]), "n": Double(s.count)]
    }

    private func pause(_ ms: Int) async { try? await Task.sleep(for: .milliseconds(ms)) }

    // MARK: Opening

    private func open(_ text: String, _ url: URL, _ images: (URL) -> ImageStore, _ r: inout [String: Any]) async {
        var all: [Double] = [], parts: [Double] = [], rest: [Double] = []
        for _ in 0..<5 {
            let store = images(url)
            await pause(60)
            let start = CACurrentMediaTime()
            all.append(frame {
                // From the file, as when a note is picked.
                let text = (try? String(contentsOf: url, encoding: .utf8)) ?? text
                var d: BlockDocument!
                parts.append(ms { d = BlockDocument(text: text) })
                editor.open(d, images: store)
            })
            await pause(250)
            if editor.allMeasured > start { rest.append((editor.allMeasured - start) * 1000) }
        }
        r["open_ms"] = summary(all)
        r["parse_ms"] = summary(parts)
        r["all_heights_ms"] = summary(rest)
        r["inexact_after"] = editor.rows.filter { !$0.exact }.count

        // Left somewhere, opened again: the same place.
        editor.scroll(to: editor.contentSize.height * 0.6, .user)
        editor.layoutIfNeeded()
        if let i = (editor.topBlock..<editor.rows.count).first(where: { editor.document.blocks[$0].type.isEditable }) { editor.go(to: .text(editor.document.blocks[i].id, 0..<0)) }
        let place = editor.position, y = editor.contentOffset.y
        editor.open(BlockDocument(text: text), images: images(url), at: place)
        editor.layoutIfNeeded()
        let top = editor.position
        await pause(300)
        r["reopened_same_place"] = top == place && editor.position == place && abs(editor.contentOffset.y - y) < 1
    }

    // MARK: Scrolling

    private func scroll(_ r: inout [String: Any]) async {
        for (name, step) in [("scroll", 40.0), ("scroll_fast", 240.0)] {
            editor.scroll(to: 0, .user)
            await pause(50)
            let m = await Roller(editor, step: step).run(seconds: 1.5)
            var s: [String: Any] = summary(m.work)
            s["dropped"] = m.dropped
            s["frames"] = m.work.count
            s["intervals"] = summary(m.intervals)
            r[name] = s
        }
    }

    @MainActor private final class Roller: NSObject {
        let editor: BlockEditorView
        let step: CGFloat
        var work: [Double] = [], intervals: [Double] = [], dropped = 0
        private var last: CFTimeInterval = 0, end: CFTimeInterval = 0, down = true
        private var done: CheckedContinuation<Void, Never>?

        init(_ e: BlockEditorView, step: CGFloat) {
            editor = e
            self.step = step
        }

        func run(seconds: Double) async -> (work: [Double], intervals: [Double], dropped: Int) {
            end = CACurrentMediaTime() + seconds
            await withCheckedContinuation { c in
                done = c
                let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
                link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
                link.add(to: .main, forMode: .common)
            }
            return (work, intervals, dropped)
        }

        @objc private func tick(_ link: CADisplayLink) {
            let t = CACurrentMediaTime()
            if last > 0 {
                let gap = link.timestamp - last
                intervals.append(gap * 1000)
                if gap > link.duration * 1.6 { dropped += Int((gap / link.duration).rounded()) - 1 }
            }
            last = link.timestamp
            let most = editor.scrollRange.upperBound, least = editor.scrollRange.lowerBound
            var y = editor.contentOffset.y + (down ? step : -step)
            if y > most { down = false; y = most }
            if y < least { down = true; y = least }
            editor.scroll(to: y, .user)
            editor.layoutIfNeeded()
            CATransaction.flush()
            work.append((CACurrentMediaTime() - t) * 1000)
            if t > end {
                link.invalidate()
                done?.resume()
            }
        }
    }

    // MARK: Keys

    private func typing(_ r: inout [String: Any]) async {
        let e = editor
        // The middle of the note, in a long paragraph.
        let blocks = e.document.blocks
        let half = blocks.count / 2
        guard let i = blocks.indices.filter({ blocks[$0].type.isRich }).max(by: { a, b in score(blocks[a], a - half) < score(blocks[b], b - half) }) else { return }
        let id = blocks[i].id, length = blocks[i].parsed.text.length
        e.go(to: .text(id, (length / 2)..<(length / 2)))
        r["typed_into_chars"] = length
        await pause(100)
        slow = []
        var letters: [Double] = [], returns: [Double] = [], undo: [Double] = []
        for n in 0..<120 {
            let count = slow.count
            letters.append(frame { e.textView.insertText(["a", "б", "e", " ", "s"][n % 5]) })
            if slow.count > count { slow[count] = "#\(n) " + slow[count] }
            // One key to a frame: more would only wait for the screen.
            await pause(20)
        }
        for _ in 0..<12 {
            returns.append(frame { e.perform(.enter) })
            await pause(30)
        }
        for _ in 0..<12 {
            undo.append(frame { e.perform(.undo) })
            await pause(30)
        }
        r["key_ms"] = summary(letters)
        r["key_slow"] = Array(slow.prefix(12))
        r["return_ms"] = summary(returns)
        r["undo_ms"] = summary(undo)
        while e.document.canUndo { e.perform(.undo) }

        var arrows: [Double] = [], toggles: [Double] = []
        e.perform(.escape)
        for n in 0..<60 {
            arrows.append(frame { e.perform(n < 40 ? .down : .up) })
            await pause(20)
        }
        for _ in 0..<20 {
            toggles.append(frame { e.perform(e.editedID == nil ? .enter : .escape) })
            await pause(20)
        }
        r["arrow_ms"] = summary(arrows)
        r["mode_ms"] = summary(toggles)
        // Return on a picture adds a paragraph.
        while e.document.canUndo { e.perform(.undo) }
    }

    /// Into a block and out of it for five seconds, for a profiler.
    private func toggling(_ r: inout [String: Any]) async {
        let e = editor
        guard let i = e.document.blocks.indices.filter({ e.document.blocks[$0].type.isRich }).max(by: { e.document.blocks[$0].text.count < e.document.blocks[$1].text.count }) else { return }
        e.go(to: .text(e.document.blocks[i].id, 0..<0))
        let end = CACurrentMediaTime() + 5
        var into: [Double] = [], out: [Double] = []
        while CACurrentMediaTime() < end {
            out.append(frame { e.perform(.escape) })
            await pause(2)
            into.append(frame { e.perform(.enter) })
            await pause(2)
        }
        r["into_ms"] = summary(into)
        r["out_ms"] = summary(out)
    }

    private func score(_ b: NoteBlock, _ away: Int) -> Int { min(b.text.utf16.count, 1500) - abs(away) }

    // MARK: Changing modes moves nothing

    private func modes(_ r: inout [String: Any]) async {
        let e = editor
        // Writing in a folded callout opens it.
        e.fold(.none)
        var checked = 0, moved: [String] = [], worst = 0.0
        let tint = e.textView.tintColor
        e.textView.tintColor = .clear
        e.textView.spellCheckingType = .no
        let step = max(1, e.document.blocks.count / 60)
        for i in stride(from: 0, to: e.document.blocks.count, by: step) where e.document.blocks[i].type.isEditable || e.document.blocks[i].type == .table {
            let b = e.document.blocks[i]
            let other = e.document.blocks[i == 0 ? e.document.blocks.count - 1 : 0].id
            e.reveal(e.frame(i))
            e.go(to: .blocks(anchor: other, head: other), reveal: false)
            await pause(Int(Motion.fade * 1000) + 20)
            guard e.frame(i).height < e.bounds.height, let a = picture(i) else { continue }
            e.go(to: b.type == .table ? .cell(b.id, CellIndex(1, checked % max(1, b.table?.columns ?? 1)), 0..<0) : .text(b.id, 0..<0), reveal: false)
            e.textView.spellCheckingType = .no
            await pause(12)
            guard let c = picture(i) else { continue }
            checked += 1
            let w = Int(e.frame(i).width), d = difference(a, c)
            worst = max(worst, d)
            // Moved, if it fits better a pixel away.
            let away = [(0, 1), (0, -1), (1, 0), (-1, 0)].map { difference(a, c, width: w, dx: $0.0, dy: $0.1) }.min() ?? 1
            if d > 0.02 || (d > 0 && away < d) {
                moved.append("\(i) \(b.type) \((d * 10000).rounded() / 100)%")
                save(a, c, i)
            }
        }
        e.textView.tintColor = tint
        r["mode_checked"] = checked
        r["mode_worst_percent"] = (worst * 10000).rounded() / 100
        r["mode_moved"] = moved
    }

    private func picture(_ i: Int) -> [UInt8]? {
        editor.layoutIfNeeded()
        CATransaction.flush()
        let f = editor.frame(i)
        let w = Int(f.width), h = Int(f.height)
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        let ok = bytes.withUnsafeMutableBytes { p -> Bool in
            guard let c = CGContext(data: p.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            c.translateBy(x: 0, y: CGFloat(h))
            c.scaleBy(x: 1, y: -1)
            c.translateBy(x: -f.minX, y: -f.minY)
            UIGraphicsPushContext(c)
            // The two views that can show the block's text.
            if let v = editor.views[editor.document.blocks[i].id] {
                c.saveGState()
                c.translateBy(x: v.frame.minX, y: v.frame.minY)
                v.layer.render(in: c)
                c.restoreGState()
            }
            if !editor.textView.isHidden, editor.editedID == editor.document.blocks[i].id {
                c.translateBy(x: editor.textView.frame.minX, y: editor.textView.frame.minY)
                editor.textView.layer.render(in: c)
            }
            UIGraphicsPopContext()
            return true
        }
        return ok ? bytes : nil
    }

    /// Both looks of a block, one over the other, for the eye.
    private func save(_ a: [UInt8], _ b: [UInt8], _ i: Int) {
        guard let folder = ProcessInfo.processInfo.environment["SUNDERSTONE_PICTURES"] else { return }
        let w = Int(editor.frame(i).width), h = Int(editor.frame(i).height) * 2
        var both = a + b
        let image = both.withUnsafeMutableBytes { p in
            CGContext(data: p.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage()
        }
        if let image { try? UIImage(cgImage: image).pngData()?.write(to: URL(filePath: "\(folder)/\(i).png")) }
    }

    private func difference(_ a: [UInt8], _ b: [UInt8], width: Int = 0, dx: Int = 0, dy: Int = 0) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 1 }
        var n = 0, all = 0
        let by = (dy * width + dx) * 4
        for i in stride(from: max(0, -by), to: min(a.count, a.count - by), by: 4) {
            all += 1
            if abs(Int(a[i]) - Int(b[i + by])) > 60 { n += 1 }
        }
        return Double(n) / Double(max(1, all))
    }

    // MARK: Nothing scrolls by itself

    private func calm(_ start: String, _ r: inout [String: Any]) async {
        let e = editor
        var random = Seeded(state: 11)
        var steps = 0, jumps: [String] = [], reveals = 0, wrong: [String] = []
        let checker = Measurer(style: e.style, images: e.images)
        let commands: [Command] = [.up, .down, .down, .down, .extendDown, .extendUp, .enter, .escape, .enter, .tab, .backtab, .moveUp, .moveDown, .undo, .redo, .delete, .duplicate, .selectAll, .bold]
        if let b = e.document.blocks.first { e.go(to: .blocks(anchor: b.id, head: b.id)) }
        while steps < 400 {
            steps += 1
            let seen = e.scrollLog.count, y = e.contentOffset.y
            var name = ""
            // Where the reader looks: a block that the step doesn't touch.
            switch Int.random(in: 0..<10, using: &random) {
            case 0...5:
                let c = commands.randomElement(using: &random)!
                name = c.rawValue
                if e.editedID != nil, [.delete, .extendDown, .extendUp, .duplicate].contains(c) { continue }
                e.perform(c)
            case 6, 7:
                name = "type"
                let text = ["слово ", "a", "\n", " и ещё несколько слов, чтобы строка перенеслась", "**ж**"].randomElement(using: &random)!
                if e.editedID == nil { e.insertText("x") } else if text == "\n" { e.perform(.enter) } else { for c in text { e.textView.insertText(String(c)) } }
            case 8:
                name = "click"
                e.click(CGPoint(x: e.bounds.midX + CGFloat.random(in: -200...200, using: &random), y: e.bounds.minY + CGFloat.random(in: 60..<(e.bounds.height - 60), using: &random)))
            default:
                name = "wheel"
                e.scroll(to: min(max(y + CGFloat.random(in: -900...900, using: &random), e.scrollRange.lowerBound), e.scrollRange.upperBound), .user)
            }
            e.layoutIfNeeded()
            await pause(steps % 5 == 0 ? 25 : 3)
            for s in e.scrollLog.dropFirst(min(seen, e.scrollLog.count)) {
                switch s.reason {
                case .unknown: jumps.append("\(steps) \(name): \(Int(s.from))→\(Int(s.to))")
                case .reveal:
                    reveals += 1
                    if name == "click" { jumps.append("\(steps) reveal after a click: \(Int(s.from))→\(Int(s.to))") }
                default: break
                }
            }
            // Every key has a receiver that can take it.
            let first: UIResponder = e.editedID == nil ? e : e.textView
            for k in first.keyCommands ?? [] {
                guard let action = k.action else { continue }
                let taker = sequence(first: first, next: \.next).first { $0.canPerformAction(action, withSender: k) }
                if taker?.responds(to: action) != true, wrong.count < 12 { wrong.append("\(steps) \(name): nobody takes the key \(k.propertyList ?? "")") }
            }
            // Every block is exactly as high as its text.
            for (id, v) in e.views {
                guard let i = e.document.index(of: id) else { wrong.append("\(steps) \(name): a view without a block"); continue }
                let b = e.document.blocks[i], want = height(i, checker)
                if e.rows[i].height != want, wrong.count < 12 { wrong.append("\(steps) \(name): \(b.type) \(b.text.utf16.count) chars, \(e.rows[i].height) not \(want)\(id == e.editedID ? ", edited" : "")") }
                if id != e.editedID, v.block != b || v.isEdited, wrong.count < 12 { wrong.append("\(steps) \(name): an old look of \(b.type)") }
                if v.frame.height != e.rows[i].height, v.layer.animationKeys() == nil, wrong.count < 12 { wrong.append("\(steps) \(name): view \(v.frame.height), row \(e.rows[i].height)") }
            }
            if e.contentOffset.y != y, name != "wheel", e.scrollLog.count == seen { jumps.append("\(steps) \(name): not in the log \(y)→\(e.contentOffset.y)") }
        }
        r["calm_wrong_heights"] = wrong
        r["calm_steps"] = steps
        r["calm_reveals"] = reveals
        r["calm_jumps"] = Array(jumps.prefix(20))
        r["calm_jump_count"] = jumps.count
        while e.document.canUndo { e.perform(.undo) }
        let end = e.document.text
        r["undo_restores_file"] = end == start
        if end != start {
            r["undo_differs"] = Self.difference(start, end)
        }
    }

    private func height(_ i: Int, _ checker: Measurer) -> CGFloat {
        let e = editor
        if case .callout = e.document.blocks[i].type, e.document.isFolded(i) { return e.style.calloutHead + 2 * e.style.padY }
        return checker.height(e.document.blocks[i], column: e.column)
    }

    // MARK: Folding

    /// Folds and unfolds everything there is in turn with other work: what
    /// is folded isn't seen, what is seen is in its place, the caret is
    /// never lost, and what was clicked doesn't move.
    private func folding(_ start: String, _ r: inout [String: Any]) async {
        let e = editor
        var random = Seeded(state: 23)
        var wrong: [String] = [], one: [Double] = [], all: [Double] = [], done = 0
        let checker = Measurer(style: e.style, images: e.images)
        e.fold(.none)
        guard e.document.blocks.indices.contains(where: e.document.canFold) else { return }
        let commands: [Command] = [.up, .down, .down, .left, .right, .extendDown, .extendUp, .enter, .escape, .tab, .backtab, .moveUp, .moveDown, .undo, .redo, .delete, .duplicate]
        let folds: [FoldCommand] = [.fold, .fold, .unfold, .all, .none, .more, .less, .less, .level(1), .level(2), .level(3)]
        if let b = e.document.blocks.first { e.go(to: .blocks(anchor: b.id, head: b.id)) }
        for step in 1...500 {
            let seen = e.scrollLog.count, y = e.contentOffset.y
            var name = ""
            func bad(_ s: String) { if wrong.count < 16 { wrong.append("\(step) \(name): \(s)") } }
            switch Int.random(in: 0..<12, using: &random) {
            case 0...3:
                // An arrow on the screen.
                let shown = e.visible.filter { !e.rows[$0].hidden && e.document.canFold($0) && e.frame($0).minY >= e.bounds.minY && e.frame($0).minY < e.bounds.maxY - 40 }
                guard let i = shown.randomElement(using: &random) else { continue }
                let callout = if case .callout = e.document.blocks[i].type { true } else { false }
                name = e.document.isFolded(i) ? "unfold" : "fold"
                let id = e.document.blocks[i].id, f = e.frame(i), at = f.minY - y, was = e.document.isFolded(i), text = e.document.text
                let line = e.style.text(e.document.blocks[i].type).lineHeight
                let p = callout ? CGPoint(x: f.midX, y: f.minY + e.style.padY + 10 + line / 2) : CGPoint(x: f.minX - 4, y: f.minY + e.style.padY + line / 2)
                if e.foldMark(at: p) != i { bad("no arrow at \(e.document.blocks[i].type)") }
                one.append(frame { e.turnFold(i) })
                done += 1
                guard let j = e.document.index(of: id) else { bad("the block is gone"); continue }
                if e.document.isFolded(j) == was { bad("nothing happened") }
                if e.document.text != text { bad("the text changed") }
                // It can move only when the note got shorter than the screen
                // needs, or longer again.
                let moved = e.frame(j).minY - e.contentOffset.y - at
                if abs(moved) > 0.5, e.contentOffset.y < e.scrollRange.upperBound - 0.5, e.contentOffset.y > e.scrollRange.lowerBound + 0.5 { bad("the block moved by \(moved)") }
            case 4, 5:
                let c = folds.randomElement(using: &random)!
                name = "\(c)"
                let text = e.document.text
                all.append(frame { e.fold(c) })
                if e.document.text != text { bad("the text changed") }
            case 6, 7, 8:
                let c = commands.randomElement(using: &random)!
                name = c.rawValue
                if e.editedID != nil, [.delete, .extendDown, .extendUp, .duplicate].contains(c) { continue }
                e.perform(c)
            case 9:
                name = "type"
                let text = ["слово ", "\n", "\n", "# ", "- "].randomElement(using: &random)!
                if e.editedID == nil { e.insertText("x") } else if text == "\n" { e.perform(.enter) } else { for c in text { e.textView.insertText(String(c)) } }
            case 10:
                name = "click"
                e.click(CGPoint(x: e.bounds.midX + CGFloat.random(in: -200...200, using: &random), y: e.bounds.minY + CGFloat.random(in: 60..<(e.bounds.height - 60), using: &random)))
            default:
                name = "wheel"
                e.scroll(to: min(max(y + CGFloat.random(in: -900...900, using: &random), e.scrollRange.lowerBound), e.scrollRange.upperBound), .user)
            }
            e.layoutIfNeeded()
            await pause(step % 5 == 0 ? 25 : 2)
            let d = e.document
            for s in e.scrollLog.dropFirst(min(seen, e.scrollLog.count)) where s.reason == .unknown || s.reason == .reveal && name == "click" { bad("scrolled \(Int(s.from))→\(Int(s.to))") }
            if let p = e.place, let i = d.index(of: p.id), d.isHidden(i) { bad("the caret is in a hidden block") }
            var bottom = CGFloat(0)
            for i in d.blocks.indices {
                if e.rows[i].hidden != d.isHidden(i) { bad("block \(i) is hidden: \(d.isHidden(i))") }
                if e.rows[i].hidden { if e.rows[i].height != 0 { bad("hidden block \(i) has a height") } } else {
                    if e.tops[i] < bottom { bad("block \(i) is over the one before") }
                    bottom = e.tops[i] + e.rows[i].height
                }
            }
            for (id, v) in e.views {
                guard let i = d.index(of: id) else { bad("a view without a block"); continue }
                if e.rows[i].hidden { bad("a view of a hidden block"); continue }
                let want = height(i, checker)
                if e.rows[i].height != want { bad("\(d.blocks[i].type): \(e.rows[i].height) not \(want)") }
                if v.frame != e.frame(i) { bad("\(d.blocks[i].type) is at \(v.frame), not \(e.frame(i))") }
            }
            for i in e.visible where !e.rows[i].hidden && e.frame(i).intersects(e.bounds) && e.views[d.blocks[i].id] == nil { bad("block \(i) isn't drawn") }
        }
        await pause(400)
        // Nothing is left of what went away.
        let blocks = e.subviews.compactMap { $0 as? BlockView }.filter { !$0.isHidden && $0.alpha > 0 }
        if blocks.count != e.views.count { wrong.append("\(blocks.count) blocks on the screen, \(e.views.count) known") }
        r["fold_steps"] = done
        r["fold_wrong"] = wrong
        r["fold_ms"] = summary(one)
        r["fold_all_ms"] = summary(all)
        while e.document.canUndo { e.perform(.undo) }
        let end = e.document.text
        r["fold_undo_restores_file"] = end == start
        if end != start { r["fold_undo_differs"] = Self.difference(start, end) }
        e.fold(.none)
    }

    private static func difference(_ start: String, _ end: String) -> String {
        let a = Array(start.utf16), b = Array(end.utf16), n = zip(a, b).prefix { $0 == $1 }.count
        func piece(_ x: [UInt16]) -> String { String(decoding: x[max(0, n - 12)..<min(x.count, n + 24)], as: UTF16.self).debugDescription }
        return "at \(n) of \(a.count) / \(b.count): \(piece(a)) → \(piece(b))"
    }

    private struct Seeded: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }
}
#endif
