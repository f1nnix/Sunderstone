// Notes that iCloud Drive (or a File Provider) keeps only in the cloud. On
// iOS a folder there holds them as placeholders (".Name.md.icloud") or as
// files with no data yet, until something asks for them; a vault opened on a
// new device can be nearly all placeholders. The app asks for every note,
// and for everything in its own folder (.konijn: the agents' panes, the old
// Daily Notes plugin's settings), when the vault opens and while they
// arrive, so the list, the links and the panes have them all. Other files
// (pictures, PDFs) come when opened.

public import Foundation

public enum CloudFiles {
    /// The file a placeholder stands for (".Name.md.icloud" → "Name.md"),
    /// nil if `name` isn't one.
    public static func placeholderTarget(_ name: String) -> String? {
        let suffix = ".icloud"
        guard name.hasPrefix("."), name.hasSuffix(suffix), name.count > suffix.count + 1 else { return nil }
        return String(name.dropFirst().dropLast(suffix.count))
    }

    /// Ask for every note in the vault at `root` that is only in the cloud:
    /// how many are still on their way (0 when the folder isn't in iCloud
    /// Drive or a provider). Blocks: call it off the main thread.
    public static func downloadMissing(in root: URL) -> Int {
        guard (try? root.resourceValues(forKeys: [.isUbiquitousItemKey]))?.isUbiquitousItem == true else { return 0 }
        var count = 0
        walk(root, own: false, count: &count)
        return count
    }

    /// The app's own folders in a vault (under its current and older names).
    static let ownFolders: Set<String> = [".konijn", ".larch", ".safire"]

    static func wanted(_ name: String, own: Bool) -> Bool {
        own || (!isHidden(name) && (name as NSString).pathExtension.lowercased() == noteExtension)
    }

    private static func walk(_ dir: URL, own: Bool, count: inout Int) {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: dir.path(percentEncoded: false)) else { return }
        for name in names {
            if let target = placeholderTarget(name) {
                if wanted(target, own: own) {
                    try? fm.startDownloadingUbiquitousItem(at: dir.appending(path: target))
                    count += 1
                }
                continue
            }
            let url = dir.appending(path: name)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path(percentEncoded: false), isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                let inOwn = own || ownFolders.contains(name)
                if inOwn || !isHidden(name) { walk(url, own: inOwn, count: &count) }
            } else if wanted(name, own: own),
                      let status = (try? url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]))?.ubiquitousItemDownloadingStatus,
                      status != .current {
                try? fm.startDownloadingUbiquitousItem(at: url)
                count += 1
            }
        }
    }
}
