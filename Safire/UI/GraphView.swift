import SwiftUI
import Combine

@Observable
final class GraphSimulation {
    struct Node {
        var id: String
        var title: String
        var url: URL?
        var kind: Kind
        var pos: CGPoint
        var vel: CGVector = .zero
        var degree = 0
        var pinned = false
    }
    enum Kind { case note, tag, unresolved, attachment }

    var nodes: [Node] = []
    var edges: [(Int, Int)] = []
    var neighbors: [Set<Int>] = []
    var settled = false
    var steps = 0
    var signature = ""

    func build(vault: Vault, center: URL?, depth: Int, showTags: Bool, showAttachments: Bool, showOrphans: Bool, showUnresolved: Bool, filter: String) {
        var index: [String: Int] = [:]
        var newNodes: [Node] = []
        var newEdges = Set<[Int]>()
        let old = Dictionary(uniqueKeysWithValues: nodes.map { ($0.id, $0.pos) })

        func add(_ id: String, _ title: String, _ url: URL?, _ kind: Kind) -> Int {
            if let i = index[id] { return i }
            let angle = Double(newNodes.count) * 2.399963
            let r = 20 * sqrt(Double(newNodes.count + 1))
            let p = old[id] ?? CGPoint(x: cos(angle) * r, y: sin(angle) * r)
            newNodes.append(Node(id: id, title: title, url: url, kind: kind, pos: p))
            index[id] = newNodes.count - 1
            return newNodes.count - 1
        }

        let metas = Array(vault.notes.values)
        let f = filter.lowercased()
        for m in metas where f.isEmpty || m.title.lowercased().contains(f) || vault.relativePath(m.url).lowercased().contains(f) {
            _ = add(m.url.path, m.title, m.url, .note)
        }
        for m in metas {
            guard let a = index[m.url.path] else { continue }
            for l in m.links {
                if let target = vault.resolve(link: l.target, from: m.url) {
                    let isNote = target.pathExtension.lowercased() == "md"
                    if !isNote && !showAttachments { continue }
                    guard let b = isNote ? index[target.path] : add(target.path, target.lastPathComponent, target, .attachment) else { continue }
                    if a != b { newEdges.insert([min(a, b), max(a, b)]) }
                } else if showUnresolved {
                    let name = l.target.components(separatedBy: "#")[0].components(separatedBy: "|")[0]
                    guard !name.isEmpty else { continue }
                    let b = add("?" + name.lowercased(), name, nil, .unresolved)
                    newEdges.insert([min(a, b), max(a, b)])
                }
            }
            if showTags {
                for t in Set(m.tags.map { $0.lowercased() }) {
                    let b = add("#" + t, "#" + t, nil, .tag)
                    newEdges.insert([min(a, b), max(a, b)])
                }
            }
        }
        var edgesArr = newEdges.map { ($0[0], $0[1]) }
        var nb = [Set<Int>](repeating: [], count: newNodes.count)
        for (a, b) in edgesArr { nb[a].insert(b); nb[b].insert(a) }

        // local graph: keep nodes within `depth` hops of center
        var keep: Set<Int>?
        if let center, let c = index[center.path] {
            var frontier: Set<Int> = [c]
            var seen: Set<Int> = [c]
            for _ in 0..<max(1, depth) {
                var next = Set<Int>()
                for n in frontier { for x in nb[n] where !seen.contains(x) { next.insert(x) } }
                seen.formUnion(next)
                frontier = next
            }
            keep = seen
        } else if !showOrphans {
            keep = Set(newNodes.indices.filter { !nb[$0].isEmpty })
        }
        if let keep {
            var remap: [Int: Int] = [:]
            var filtered: [Node] = []
            for (i, n) in newNodes.enumerated() where keep.contains(i) {
                remap[i] = filtered.count
                filtered.append(n)
            }
            edgesArr = edgesArr.compactMap { e in
                guard let a = remap[e.0], let b = remap[e.1] else { return nil }
                return (a, b)
            }
            newNodes = filtered
            nb = [Set<Int>](repeating: [], count: newNodes.count)
            for (a, b) in edgesArr { nb[a].insert(b); nb[b].insert(a) }
        }
        for i in newNodes.indices { newNodes[i].degree = nb[i].count }
        nodes = newNodes
        edges = edgesArr
        neighbors = nb
        settled = false
        steps = 0
    }

    func step() {
        guard !settled, !nodes.isEmpty else { return }
        let n = nodes.count
        let repulse: CGFloat = 1600
        let spring: CGFloat = 0.03
        let length: CGFloat = 90
        var force = [CGVector](repeating: .zero, count: n)
        let stride = n > 600 ? 2 : 1
        for i in 0..<n {
            var j = i + 1
            while j < n {
                let dx = nodes[i].pos.x - nodes[j].pos.x
                let dy = nodes[i].pos.y - nodes[j].pos.y
                let d2 = max(dx * dx + dy * dy, 25)
                if d2 < 250_000 {
                    let f = repulse / d2
                    let d = sqrt(d2)
                    force[i].dx += dx / d * f; force[i].dy += dy / d * f
                    force[j].dx -= dx / d * f; force[j].dy -= dy / d * f
                }
                j += stride
            }
        }
        for (a, b) in edges {
            let dx = nodes[b].pos.x - nodes[a].pos.x
            let dy = nodes[b].pos.y - nodes[a].pos.y
            let d = max(sqrt(dx * dx + dy * dy), 1)
            let f = (d - length) * spring
            force[a].dx += dx / d * f; force[a].dy += dy / d * f
            force[b].dx -= dx / d * f; force[b].dy -= dy / d * f
        }
        var energy: CGFloat = 0
        for i in 0..<n {
            force[i].dx -= nodes[i].pos.x * 0.004
            force[i].dy -= nodes[i].pos.y * 0.004
            if nodes[i].pinned { continue }
            var v = nodes[i].vel
            v.dx = (v.dx + force[i].dx) * 0.82
            v.dy = (v.dy + force[i].dy) * 0.82
            let speed = sqrt(v.dx * v.dx + v.dy * v.dy)
            if speed > 30 { v.dx *= 30 / speed; v.dy *= 30 / speed }
            nodes[i].vel = v
            nodes[i].pos.x += v.dx
            nodes[i].pos.y += v.dy
            energy += speed
        }
        steps += 1
        if steps > 600 || (steps > 60 && energy / CGFloat(n) < 0.05) { settled = true }
    }

    func node(at p: CGPoint, scale: CGFloat) -> Int? {
        var best: Int?
        var bestD = CGFloat.infinity
        for (i, n) in nodes.enumerated() {
            let r = (radius(n) + 4) / max(scale, 0.3)
            let d = hypot(n.pos.x - p.x, n.pos.y - p.y)
            if d < r && d < bestD { best = i; bestD = d }
        }
        return best
    }

    func radius(_ n: Node) -> CGFloat { 3.5 + sqrt(CGFloat(n.degree)) * 1.6 }

    var bounds: CGRect {
        guard let f = nodes.first else { return .zero }
        var r = CGRect(origin: f.pos, size: .zero)
        for n in nodes { r = r.union(CGRect(origin: n.pos, size: .zero)) }
        return r
    }
}

struct GraphView: View {
    let workspace: Workspace
    let vault: Vault
    let local: Bool
    @State private var sim = GraphSimulation()
    @State private var scale: CGFloat = 1
    @State private var baseScale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var dragStart: CGSize?
    @State private var draggingNode: Int?
    @State private var hover: Int?
    @State private var showTags = false
    @State private var showAttachments = false
    @State private var showOrphans = true
    @State private var showUnresolved = false
    @State private var depth = 1
    @State private var filter = ""
    @State private var showSettings = false
    @State private var autoFit = true
    @State private var viewSize: CGSize = .zero
    private let timer = Timer.publish(every: 1.0 / 60.0, on: .main, in: .common).autoconnect()

    private var buildKey: String {
        "\(vault.revision)|\(local ? localCenter?.path ?? "-" : "global")|\(showTags)|\(showAttachments)|\(showOrphans)|\(showUnresolved)|\(depth)|\(filter)"
    }

    var body: some View {
        GeometryReader { geo in
            let center = CGPoint(x: geo.size.width / 2 + offset.width, y: geo.size.height / 2 + offset.height)
            let _ = updateSize(geo.size)
            ZStack(alignment: .topTrailing) {
                Canvas { ctx, size in
                    draw(ctx, center: center)
                }
                .contentShape(Rectangle())
                .gesture(dragGesture(center: center))
                .simultaneousGesture(MagnifyGesture().onChanged { v in autoFit = false; scale = max(0.15, min(5, baseScale * v.magnification)) }.onEnded { _ in baseScale = scale })
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let p): hover = sim.node(at: toGraph(p, center: center), scale: scale)
                    case .ended: hover = nil
                    }
                }
                .onTapGesture(count: 1, coordinateSpace: .local) { p in
                    if let i = sim.node(at: toGraph(p, center: center), scale: scale), let u = sim.nodes[i].url {
                        workspace.open(u, newTab: NSEvent.modifierFlags.contains(.command) || !local)
                    }
                }
                .background(ScrollZoomCatcher { delta in
                    autoFit = false
                    scale = max(0.15, min(5, scale * (1 + delta * 0.01)))
                    baseScale = scale
                })

                VStack(alignment: .trailing, spacing: 6) {
                    Button { showSettings.toggle() } label: { Image(systemName: "slider.horizontal.3") }
                        .buttonStyle(.bordered).controlSize(.small)
                    if showSettings {
                        VStack(alignment: .leading, spacing: 6) {
                            TextField("Search files…", text: $filter).textFieldStyle(.roundedBorder).frame(width: 180)
                            Toggle("Tags", isOn: $showTags)
                            Toggle("Attachments", isOn: $showAttachments)
                            Toggle("Unresolved links", isOn: $showUnresolved)
                            if local {
                                Stepper("Depth: \(depth)", value: $depth, in: 1...4)
                            } else {
                                Toggle("Orphans", isOn: $showOrphans)
                            }
                            Button("Reset view") { autoFit = true; sim.settled = false; sim.steps = 0; fit() }
                        }
                        .font(.system(size: 12))
                        .padding(10)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                    }
                }
                .padding(8)
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
        .onAppear { rebuild() }
        .onChange(of: buildKey) { _, _ in rebuild() }
        .onReceive(timer) { _ in
            if !sim.settled {
                sim.step()
                if sim.steps % 2 == 0 { sim.signature = "\(sim.steps)" }
                if sim.steps % 10 == 0 || sim.settled { fit() }
            }
        }
    }

    private var localCenter: URL? { workspace.activeNoteURL ?? workspace.lastNoteURL }

    private func fit() {
        guard autoFit, viewSize.width > 0, !sim.nodes.isEmpty else { return }
        let b = sim.bounds
        let s = min((viewSize.width - 90) / max(b.width, 1), (viewSize.height - 90) / max(b.height, 1))
        scale = max(0.25, min(local ? 1.6 : 2.2, s))
        baseScale = scale
        offset = CGSize(width: -b.midX * scale, height: -b.midY * scale)
    }

    private func rebuild() {
        autoFit = true
        sim.build(vault: vault, center: local ? localCenter : nil, depth: depth, showTags: showTags,
                  showAttachments: showAttachments, showOrphans: showOrphans, showUnresolved: showUnresolved, filter: filter)
    }

    private func updateSize(_ size: CGSize) {
        if size != viewSize { DispatchQueue.main.async { viewSize = size } }
    }

    private func toGraph(_ p: CGPoint, center: CGPoint) -> CGPoint {
        CGPoint(x: (p.x - center.x) / scale, y: (p.y - center.y) / scale)
    }

    private func dragGesture(center: CGPoint) -> some Gesture {
        DragGesture(minimumDistance: 3)
            .onChanged { v in
                if dragStart == nil && draggingNode == nil {
                    if let i = sim.node(at: toGraph(v.startLocation, center: center), scale: scale) {
                        draggingNode = i
                        sim.nodes[i].pinned = true
                    } else {
                        dragStart = offset
                        autoFit = false
                    }
                }
                if let i = draggingNode {
                    sim.nodes[i].pos = toGraph(v.location, center: center)
                    sim.settled = false
                    sim.steps = min(sim.steps, 400)
                } else if let s = dragStart {
                    offset = CGSize(width: s.width + v.translation.width, height: s.height + v.translation.height)
                }
            }
            .onEnded { _ in
                if let i = draggingNode, i < sim.nodes.count { sim.nodes[i].pinned = false }
                draggingNode = nil
                dragStart = nil
            }
    }

    private func draw(_ ctx: GraphicsContext, center: CGPoint) {
        _ = sim.signature
        let nodes = sim.nodes
        guard !nodes.isEmpty else {
            ctx.draw(Text("No notes to show").foregroundColor(.secondary), at: center)
            return
        }
        func screen(_ p: CGPoint) -> CGPoint { CGPoint(x: center.x + p.x * scale, y: center.y + p.y * scale) }
        let current = workspace.activeNoteURL
        let highlight: Set<Int> = hover.map { sim.neighbors[$0].union([$0]) } ?? []
        let accent = Color(nsColor: Palette.accent)
        for (a, b) in sim.edges {
            var path = Path()
            path.move(to: screen(nodes[a].pos))
            path.addLine(to: screen(nodes[b].pos))
            let hl = hover != nil && (a == hover || b == hover)
            ctx.stroke(path, with: .color(hl ? accent.opacity(0.8) : Color.secondary.opacity(hover == nil ? 0.28 : 0.1)), lineWidth: hl ? 1.4 : 0.8)
        }
        for (i, n) in nodes.enumerated() {
            let r = sim.radius(n) * max(0.6, min(scale, 1.6))
            let p = screen(n.pos)
            let rect = CGRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r)
            var color: Color
            switch n.kind {
            case .note: color = Color.secondary
            case .tag: color = Color(nsColor: NSColor(rgb: 8, 185, 78))
            case .unresolved: color = Color.secondary.opacity(0.4)
            case .attachment: color = Color(nsColor: NSColor(rgb: 236, 117, 0))
            }
            if n.url == current { color = accent }
            if hover != nil && !highlight.contains(i) { color = color.opacity(0.25) }
            if hover == i { color = accent }
            ctx.fill(Path(ellipseIn: rect), with: .color(color))
            let showLabel = scale > 0.7 || hover == i || highlight.contains(i) || n.url == current
            if showLabel {
                let fade = hover != nil && !highlight.contains(i) ? 0.3 : 1.0
                ctx.draw(Text(n.title).font(.system(size: 11)).foregroundColor(.primary.opacity(fade)), at: CGPoint(x: p.x, y: p.y + r + 9))
            }
        }
    }
}

/// Converts scroll-wheel events into zoom deltas for the graph canvas.
struct ScrollZoomCatcher: NSViewRepresentable {
    var onScroll: (CGFloat) -> Void

    func makeNSView(context: Context) -> NSView {
        let v = ScrollView()
        v.onScroll = onScroll
        return v
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        (nsView as? ScrollView)?.onScroll = onScroll
    }

    final class ScrollView: NSView {
        var onScroll: ((CGFloat) -> Void)?
        var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let m = monitor { NSEvent.removeMonitor(m); monitor = nil }
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] e in
                guard let self, let w = self.window, e.window === w else { return e }
                let p = self.convert(e.locationInWindow, from: nil)
                guard self.bounds.contains(p) else { return e }
                self.onScroll?(e.scrollingDeltaY)
                return nil
            }
        }

        deinit { if let m = monitor { NSEvent.removeMonitor(m) } }
    }
}
