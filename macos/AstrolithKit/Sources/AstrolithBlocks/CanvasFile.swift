// Obsidian's canvas (jsoncanvas.org): cards on a plane and lines between
// them. Only read.

public import CoreGraphics
public import Foundation

public struct CanvasFile: Equatable, Sendable {
    public enum Content: Equatable, Sendable {
        case text(String)
        case file(String)
        case link(String)
        case group(String)
    }
    public enum Side: String, Sendable { case top, right, bottom, left }
    /// One of the six the reader's program has, or its own.
    public enum Color: Equatable, Sendable { case preset(Int), rgb(UInt32) }

    public struct Node: Equatable, Sendable {
        public var id: String
        public var frame: CGRect
        public var content: Content
        public var color: Color?
    }

    public struct Edge: Equatable, Sendable {
        public var from: Int, to: Int
        public var fromSide: Side?, toSide: Side?
        public var startsWithArrow: Bool, endsWithArrow: Bool
        public var label: String
        public var color: Color?
    }

    /// Groups first: the cards are over them.
    public private(set) var nodes: [Node] = []
    public private(set) var edges: [Edge] = []

    public init?(_ data: Data) {
        // An empty canvas is an empty file.
        if data.allSatisfy({ $0 <= 0x20 }) { return }
        guard let all = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        func number(_ v: Any?) -> CGFloat? { (v as? NSNumber).map { CGFloat($0.doubleValue) } }
        for n in all["nodes"] as? [[String: Any]] ?? [] {
            guard let id = n["id"] as? String, let x = number(n["x"]), let y = number(n["y"]), let w = number(n["width"]), let h = number(n["height"]), w > 0, h > 0, [x, y, w, h].allSatisfy({ abs($0) < 1e7 }) else { continue }
            let content: Content
            switch n["type"] as? String {
            case "text": content = .text(n["text"] as? String ?? "")
            case "file": content = .file((n["file"] as? String ?? "") + (n["subpath"] as? String ?? ""))
            case "link": content = .link(n["url"] as? String ?? "")
            case "group": content = .group(n["label"] as? String ?? "")
            default: continue
            }
            nodes.append(Node(id: id, frame: CGRect(x: x, y: y, width: w, height: h), content: content, color: Self.color(n["color"])))
        }
        func isGroup(_ n: Node) -> Bool { if case .group = n.content { true } else { false } }
        nodes = nodes.filter(isGroup) + nodes.filter { !isGroup($0) }
        let places = Dictionary(nodes.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { a, _ in a })
        for e in all["edges"] as? [[String: Any]] ?? [] {
            guard let a = (e["fromNode"] as? String).flatMap({ places[$0] }), let b = (e["toNode"] as? String).flatMap({ places[$0] }) else { continue }
            func side(_ k: String) -> Side? { (e[k] as? String).flatMap(Side.init) }
            edges.append(Edge(from: a, to: b, fromSide: side("fromSide"), toSide: side("toSide"), startsWithArrow: e["fromEnd"] as? String == "arrow", endsWithArrow: e["toEnd"] as? String != "none", label: e["label"] as? String ?? "", color: Self.color(e["color"])))
        }
    }

    /// Everything that is on it.
    public var bounds: CGRect { nodes.isEmpty ? .zero : nodes.dropFirst().reduce(nodes[0].frame) { $0.union($1.frame) } }

    private static func color(_ v: Any?) -> Color? {
        guard let s = v as? String else { return nil }
        if let n = Int(s), (1...6).contains(n) { return .preset(n) }
        guard s.hasPrefix("#"), s.utf8.count == 7, let rgb = UInt32(s.dropFirst(), radix: 16) else { return nil }
        return .rgb(rgb)
    }
}
