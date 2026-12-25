// The window's own buttons (close, minimise, zoom), put in line with the
// buttons of our bars. Catalyst has no call for this, so AppKit is asked by
// name; if something is missing, the buttons stay where the system puts them.
//
// A toolbar would move them too, but it takes every click in its height.

#if targetEnvironment(macCatalyst)
import UIKit

@MainActor final class WindowButtons: NSObject {
    /// The middle of the first button from the window's corner. The one of
    /// ours is 8 (the card) + Kit.barTop + 13 down.
    private static let middle = CGPoint(x: 26, y: 21 + Kit.barTop)

    private weak var scene: UIWindowScene?
    private weak var host: NSObject?
    private var isPlacing = false

    init(_ scene: UIWindowScene) {
        self.scene = scene
        super.init()
    }

    /// The window comes some time after the scene, so this is asked for with
    /// every layout until it's there; then the system's own moves are watched.
    func place() {
        if host == nil { find() }
        guard let host, !isPlacing, scene?.isFullScreen == false else { return }
        let all = (0...2).compactMap { button(host, $0) }
        guard all.count == 3, let bar = all[0].value(forKey: "superview") as? NSObject, let box = bar.value(forKey: "superview") as? NSObject,
              let whole = box.value(forKey: "superview") as? NSObject, let size = frame(whole)?.size, var b = frame(box) else { return }
        isPlacing = true
        defer { isPlacing = false }
        // The bar grows down around the buttons, or they couldn't be clicked.
        let height = 2 * Self.middle.y
        if b.height != height || b.maxY != size.height {
            b = CGRect(x: b.minX, y: size.height - height, width: b.width, height: height)
            box.setValue(NSValue(cgRect: b), forKey: "frame")
        }
        guard let first = frame(all[0]), let second = frame(all[1]) else { return }
        let step = second.midX - first.midX
        for (i, v) in all.enumerated() {
            guard var f = frame(v) else { continue }
            let to = CGPoint(x: Self.middle.x + CGFloat(i) * step - f.width / 2, y: (height - f.height) / 2)
            guard f.origin != to else { continue }
            f.origin = to
            v.setValue(NSValue(cgRect: f), forKey: "frame")
        }
    }

    @objc private func moved() { place() }

    private func find() {
        guard let app = (NSClassFromString("NSApplication") as? NSObject.Type)?.value(forKey: "sharedApplication") as? NSObject,
              let windows = app.value(forKey: "windows") as? [NSObject] else { return }
        // The first with all three buttons; sheets and panels have none or fewer.
        guard let w = windows.first(where: { w in NSStringFromClass(type(of: w)).contains("UINSWindow") && (0...2).allSatisfy { button(w, $0) != nil } }) else { return }
        host = w
        let center = NotificationCenter.default
        for n in ["NSWindowDidResizeNotification", "NSWindowDidBecomeKeyNotification", "NSWindowDidResignKeyNotification", "NSWindowDidExitFullScreenNotification"] {
            center.addObserver(self, selector: #selector(moved), name: Notification.Name(n), object: w)
        }
        guard let v = button(w, 0) else { return }
        v.setValue(true, forKey: "postsFrameChangedNotifications")
        center.addObserver(self, selector: #selector(moved), name: Notification.Name("NSViewFrameDidChangeNotification"), object: v)
    }

    private func button(_ window: NSObject, _ i: Int) -> NSObject? {
        let s = NSSelectorFromString("standardWindowButton:")
        guard window.responds(to: s), let m = window.method(for: s) else { return nil }
        typealias Call = @convention(c) (NSObject, Selector, Int) -> NSObject?
        return unsafeBitCast(m, to: Call.self)(window, s, i)
    }

    private func frame(_ view: NSObject) -> CGRect? { (view.value(forKey: "frame") as? NSValue)?.cgRectValue }
}
#endif
