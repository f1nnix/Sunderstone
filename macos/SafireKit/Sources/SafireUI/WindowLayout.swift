// The main window's layout, as in the Rust app (docs/spec-app.md §1.6, §2.1):
// the sidebar's glass fills the window, the sidebar sits on it, and the note
// (or the planner) is a rounded card inset 6 pt from the window's edges and
// from the sidebar. The parts are the system's: a split view controller
// (resizing, collapsing and its animation), the sidebar's glass, layers.

public import AppKit

/// The window's content: the sidebar's material behind everything, and the
/// split view on it.
@MainActor
final class BackdropViewController: NSViewController {
    let split: NSSplitViewController

    init(_ split: NSSplitViewController) {
        self.split = split
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func loadView() {
        let root = NSView()
        let backdrop = Self.sidebarGlass() ?? Self.sidebarVibrancy()
        backdrop.frame = root.bounds
        backdrop.autoresizingMask = [.width, .height]
        root.addSubview(backdrop)
        addChild(split)
        split.view.frame = root.bounds
        split.view.autoresizingMask = [.width, .height]
        root.addSubview(split.view)
        view = root
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        // The glass lenses the window, not the desktop (as the Rust app did).
        view.window?.isOpaque = true
        view.window?.backgroundColor = .windowBackgroundColor
    }

    /// What `NSSplitViewItem(sidebarWithViewController:)` puts behind a
    /// sidebar on macOS 26+: a glass view in its sidebar variant. The variant
    /// isn't public API, so it is set only where AppKit has it (Rust
    /// system.rs `sidebar_glass`).
    static func sidebarGlass() -> NSView? {
        let glass = NSGlassEffectView()
        let set = NSSelectorFromString("set_variant:")
        guard glass.responds(to: set) else { return nil }
        typealias SetVariant = @convention(c) (AnyObject, Selector, Int) -> Void
        unsafeBitCast(glass.method(for: set), to: SetVariant.self)(glass, set, 17)
        return glass
    }

    /// Before macOS 26's glass: the sidebar material.
    static func sidebarVibrancy() -> NSView {
        let material = NSVisualEffectView()
        material.material = .sidebar
        material.blendingMode = .behindWindow
        material.state = .followsWindowActiveState
        return material
    }
}

/// The sidebar and the card: no visible divider (the card's edge is the
/// boundary), but a 10 pt grip from 2 pt left of it, as in the Rust app.
@MainActor
public final class WorkspaceSplitViewController: NSSplitViewController {
    public override func loadView() {
        let view = WorkspaceSplitView()
        view.isVertical = true
        view.dividerStyle = .thin
        splitView = view
        super.loadView()
    }

    public override func splitView(_ splitView: NSSplitView, additionalEffectiveRectOfDividerAt dividerIndex: Int) -> NSRect {
        let base = super.splitView(splitView, additionalEffectiveRectOfDividerAt: dividerIndex)
        guard dividerIndex == 0, let first = splitView.arrangedSubviews.first, !splitViewItems[0].isCollapsed else { return base }
        let grip = NSRect(x: first.frame.maxX - 2, y: 0, width: 10, height: splitView.bounds.height)
        return base.isEmpty ? grip : base.union(grip)
    }
}

final class WorkspaceSplitView: NSSplitView {
    override var dividerThickness: CGFloat { 0 }
    override func drawDivider(in rect: NSRect) {}
}

/// The content card: text background, radius 10, a hairline border and two
/// soft shadows (×3 in dark mode). `content` holds the note or the planner
/// and clips to the corners.
@MainActor
final class SurfaceView: NSView {
    static let margin: CGFloat = 6
    static let radius: CGFloat = 10

    let content = NSView()
    private let near = CALayer()
    private let far = CALayer()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = false
        for (shadow, offset, radius) in [(far, -1.0, 2.0), (near, -0.5, 0.5)] {
            shadow.shadowColor = NSColor.black.cgColor
            shadow.shadowOffset = CGSize(width: 0, height: offset)
            shadow.shadowRadius = radius
            layer?.addSublayer(shadow)
        }
        content.wantsLayer = true
        content.layer?.cornerRadius = Self.radius
        content.layer?.cornerCurve = .continuous
        content.layer?.masksToBounds = true
        content.layer?.borderWidth = 0.5
        content.frame = bounds
        content.autoresizingMask = [.width, .height]
        addSubview(content)
        applyColors()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func layout() {
        super.layout()
        let path = CGPath(roundedRect: bounds, cornerWidth: Self.radius, cornerHeight: Self.radius, transform: nil)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for shadow in [near, far] {
            shadow.frame = bounds
            shadow.shadowPath = path
        }
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    private func applyColors() {
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        effectiveAppearance.performAsCurrentDrawingAppearance {
            content.layer?.backgroundColor = NSColor.textBackgroundColor.cgColor
            content.layer?.borderColor = NSColor.separatorColor.cgColor
        }
        far.shadowOpacity = dark ? 0.12 : 0.04
        near.shadowOpacity = dark ? 0.15 : 0.05
    }
}
