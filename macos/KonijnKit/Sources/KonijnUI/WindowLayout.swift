#if os(macOS)
// The main window's layout, as in the Rust app (docs/spec-app.md §1.6, §2.1):
// the sidebar's glass fills the window, the sidebar sits on it, and the note
// (or the planner) is a rounded card inset 6 pt from the window's edges and
// from the sidebar. The parts are the system's: a split view controller
// (resizing, collapsing and its animation), the sidebar's glass, layers.

public import AppKit
import KonijnCore
import KonijnDesign
import KonijnEditor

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

    private var backdrop: NSView?
    /// Show / Hide Sidebar, a plain icon right of the traffic lights, on
    /// their middle line. It stays there while the sidebar slides, so a
    /// second click undoes the first.
    let sidebarButton = NSButton()
    /// Under the vibrancy fallback, the tint is a layer over it.
    private let tintLayer = CALayer()

    /// Tint the sidebar's glass with the vault's colour (nil: none). Light,
    /// so the sidebar's text keeps its contrast; none with Reduce
    /// Transparency, where the glass is opaque anyway.
    func setTint(_ color: NSColor?) {
        let tint = Animate.reduceTransparency ? nil : color?.withAlphaComponent(0.16)
        if let glass = backdrop as? NSGlassEffectView {
            glass.tintColor = tint
        } else if let backdrop {
            backdrop.wantsLayer = true
            if tintLayer.superlayer == nil { backdrop.layer?.addSublayer(tintLayer) }
            tintLayer.frame = backdrop.bounds
            tintLayer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
            backdrop.effectiveAppearance.performAsCurrentDrawingAppearance {
                tintLayer.backgroundColor = tint?.cgColor
            }
        }
    }

    override func loadView() {
        let root = NSView()
        let backdrop = Self.sidebarGlass() ?? Self.sidebarVibrancy()
        self.backdrop = backdrop
        backdrop.frame = root.bounds
        backdrop.autoresizingMask = [.width, .height]
        root.addSubview(backdrop)
        addChild(split)
        split.view.frame = root.bounds
        split.view.autoresizingMask = [.width, .height]
        root.addSubview(split.view)
        sidebarButton.image = NSImage(systemSymbolName: "sidebar.left", accessibilityDescription: "Sidebar")?
            .withSymbolConfiguration(.init(pointSize: 15, weight: .regular))
        sidebarButton.isBordered = false
        sidebarButton.imagePosition = .imageOnly
        sidebarButton.contentTintColor = .secondaryLabelColor
        sidebarButton.setAccessibilityLabel("Sidebar")
        root.addSubview(sidebarButton)
        view = root
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        placeSidebarButton()
    }

    /// Right of the zoom button, centred on its middle line (at the window's
    /// edge in full screen, where the traffic lights are elsewhere).
    func placeSidebarButton() {
        let size: CGFloat = 28
        var x: CGFloat = 12
        var midY = view.bounds.height - CardMetrics.titleStrip / 2
        if let zoom = view.window?.standardWindowButton(.zoomButton), zoom.window === view.window, !zoom.isHidden, let sv = zoom.superview {
            let f = view.convert(sv.convert(zoom.frame, to: nil), from: nil)
            x = f.maxX + 6
            midY = f.midY
        }
        let frame = NSRect(x: x.rounded(), y: (midY - size / 2).rounded(), width: size, height: size)
        if sidebarButton.frame != frame { sidebarButton.frame = frame }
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

/// The content card (docs/design-crest.md §3.1): text background, corners
/// concentric with the window's, a hairline border (1 pt with Increase
/// Contrast) and one soft shadow (none with Reduce Transparency).
/// `content` holds the note or the planner and clips to the corners.
@MainActor
final class SurfaceView: NSView {
    static let margin = CardMetrics.margin

    let content = NSView()
    private let lift = CALayer()
    private var radius = RadiusToken.concentric(CardMetrics.fallbackWindowRadius, inset: CardMetrics.margin) {
        didSet { if radius != oldValue { onRadiusChange?(radius) } }
    }
    /// The card's corner radius, as it is now (the tabs over it take it).
    var cornerRadius: CGFloat { radius }
    var onRadiusChange: ((CGFloat) -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = false
        lift.shadowColor = NSColor.black.cgColor
        lift.shadowOffset = CGSize(width: 0, height: -2)
        lift.shadowRadius = 7
        layer?.addSublayer(lift)
        content.wantsLayer = true
        content.layer?.cornerCurve = .continuous
        content.layer?.masksToBounds = true
        content.frame = bounds
        content.autoresizingMask = [.width, .height]
        addSubview(content)
        applyStyle()
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(displayOptionsChanged),
                                                          name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    // macOS 27: AppKit resolves a radius concentric with the window's
    // corners (one radius for all four, the largest).
    @available(macOS 27, *)
    override var cornerConfiguration: NSViewCornerConfiguration? {
        .uniformCorners(radius: .containerConcentric(RadiusToken.compact))
    }

    @available(macOS 27, *)
    override func viewDidChangeEffectiveCornerRadii() {
        super.viewDidChangeEffectiveCornerRadii()
        if let r = effectiveCornerRadii {
            radius = max(r.topLeft, r.topRight, r.bottomLeft, r.bottomRight)
            needsLayout = true
        }
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        content.layer?.cornerRadius = radius
        lift.frame = bounds
        lift.shadowPath = CGPath(roundedRect: bounds, cornerWidth: radius, cornerHeight: radius, transform: nil)
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyStyle()
    }

    @objc private func displayOptionsChanged() {
        applyStyle()
    }

    private func applyStyle() {
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        effectiveAppearance.performAsCurrentDrawingAppearance {
            content.layer?.backgroundColor = NSColor.textBackgroundColor.cgColor
            content.layer?.borderColor = NSColor.separatorColor.cgColor
        }
        content.layer?.borderWidth = Animate.increaseContrast ? 1 : 0.5
        // A dark card on dark glass needs a deeper shadow to lift off it.
        lift.shadowOpacity = Animate.reduceTransparency ? 0 : Float(dark ? 0.28 : OpacityToken.shadow)
    }
}

/// A vault's colour (Settings ▸ Appearance), as Crest's Spaces have: a
/// system colour, so it follows light and dark mode and Increase Contrast.
enum VaultColor: String, CaseIterable, Identifiable {
    case none, blue, purple, pink, red, orange, yellow, green, teal, graphite

    var id: String { rawValue }

    var title: String { rawValue == "none" ? "None" : rawValue.capitalized }

    var color: NSColor? {
        switch self {
        case .none: nil
        case .blue: .systemBlue
        case .purple: .systemPurple
        case .pink: .systemPink
        case .red: .systemRed
        case .orange: .systemOrange
        case .yellow: .systemYellow
        case .green: .systemGreen
        case .teal: .systemTeal
        case .graphite: .systemGray
        }
    }

    /// The colour of the vault at `path` in `settings` (none if unset).
    /// Paths compare with symlinks resolved and without a trailing slash.
    static func of(_ path: String?, in settings: KonijnCore.Settings) -> VaultColor {
        guard let path else { return .none }
        let key = Self.key(path)
        let name = settings.vaultColors[key] ?? settings.vaultColors.first { Self.key($0.key) == key }?.value
        return name.flatMap(VaultColor.init(rawValue:)) ?? .none
    }

    /// How a vault's path is stored in `vault_colors`.
    static func key(_ path: String) -> String {
        var p = URL(filePath: path).resolvingSymlinksInPath().standardizedFileURL.path(percentEncoded: false)
        while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
        return p
    }
}
#endif
