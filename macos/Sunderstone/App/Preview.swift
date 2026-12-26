// A file that isn't a note, on a phone: Quick Look over the note.

import QuickLook
import UIKit

final class Preview: NSObject, QLPreviewControllerDataSource {
    private static var now: Preview?
    private let url: URL
    private init(_ u: URL) { url = u }

    static func show(_ url: URL) {
        let p = Preview(url)
        now = p
        let q = QLPreviewController()
        q.dataSource = p
        Commands.main?.present(q, animated: true)
    }

    func numberOfPreviewItems(in c: QLPreviewController) -> Int { 1 }
    func previewController(_ c: QLPreviewController, previewItemAt i: Int) -> any QLPreviewItem { url as NSURL }
}
