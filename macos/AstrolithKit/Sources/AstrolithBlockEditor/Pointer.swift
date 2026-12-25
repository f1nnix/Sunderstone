// The pointer's shape over the note, on the Mac.

#if canImport(UIKit)
import UIKit

/// UIKit has no way to ask for a hand over a link; AppKit is there in a
/// Catalyst app.
@MainActor enum Pointer: String {
    case arrow = "arrowCursor", hand = "pointingHandCursor", text = "IBeamCursor"

    func set() {
        #if targetEnvironment(macCatalyst)
            guard let kind = NSClassFromString("NSCursor") as? NSObject.Type, let cursor = kind.perform(NSSelectorFromString(rawValue))?.takeUnretainedValue() as? NSObject else { return }
            cursor.perform(NSSelectorFromString("set"))
        #endif
    }
}
#endif
