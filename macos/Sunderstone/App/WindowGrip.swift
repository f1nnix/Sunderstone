// The window is dragged by any free place of the bars. The system does this
// itself for the height of its own title bar, which is less than ours, so the
// rest of the height is given to it here. Catalyst has no call for this:
// AppKit is asked by name, and without it only the upper part drags.

#if targetEnvironment(macCatalyst)
import UIKit

@MainActor final class WindowGrip: UIGestureRecognizer {
    /// Whether the window may be taken here: a point of the view.
    var isFree: (CGPoint) -> Bool = { _ in false }

    init() {
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesEnded = false
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        defer { state = .failed }
        guard touches.count == 1, let t = touches.first, t.type == .indirectPointer || t.type == .direct, event.buttonMask != .secondary, isFree(t.location(in: view)),
              let app = (NSClassFromString("NSApplication") as? NSObject.Type)?.value(forKey: "sharedApplication") as? NSObject,
              let now = app.value(forKey: "currentEvent") as? NSObject, let window = now.value(forKey: "window") as? NSObject else { return }
        if t.tapCount == 2 {
            // What a double click on a title bar does is a setting of the Mac.
            let action = switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
            case "None": ""
            case "Minimize": "performMiniaturize:"
            default: "performZoom:"
            }
            if !action.isEmpty, window.responds(to: NSSelectorFromString(action)) { window.perform(NSSelectorFromString(action), with: nil) }
            return
        }
        let drag = NSSelectorFromString("performWindowDragWithEvent:")
        if window.responds(to: drag) { window.perform(drag, with: now) }
    }
}
#endif
