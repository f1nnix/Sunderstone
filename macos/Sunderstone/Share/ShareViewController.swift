// «Поделиться» in other apps on the iPhone: takes whatever is given, leaves
// it in the box for the app and opens the app, which puts it into the folder
// of notes. There is nothing to choose here, so nothing is shown but a sign
// that it's working.

import SunderstoneShare
import UIKit
import UniformTypeIdentifiers

@objc(ShareViewController)
final class ShareViewController: UIViewController {
    private let sign = UIActivityIndicatorView(style: .large)

    override func viewDidLoad() {
        super.viewDidLoad()
        sign.startAnimating()
        view.addSubview(sign)
        Task { await run() }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        sign.center = CGPoint(x: view.bounds.midX, y: view.bounds.midY)
    }

    private func run() async {
        guard let context = extensionContext else { return }
        do {
            guard let box = ShareBox.common else { throw CocoaError(.fileNoSuchFile) }
            var parcel = try box.pack()
            for case let item as NSExtensionItem in context.inputItems {
                let title = (item.attributedTitle ?? item.attributedContentText)?.string
                for p in item.attachments ?? [] { await Gift(p).add(to: &parcel, title: title) }
                // Some apps give only this.
                if item.attachments?.isEmpty != false, let title { parcel.add(.text(title)) }
            }
            guard !parcel.parts.isEmpty else {
                box.drop(parcel)
                throw CocoaError(.fileReadUnknown)
            }
            try box.send(parcel)
        } catch {
            return context.cancelRequest(withError: error)
        }
        await openApp()
        await context.completeRequest(returningItems: nil)
    }

    /// An extension has no call for this; the app that shows it, up the
    /// chain of responders, does. If it ever refuses, the app takes the
    /// parcel when it's opened next.
    private func openApp() async {
        guard let id = Bundle.main.bundleIdentifier, let url = URL(string: "\((id as NSString).deletingPathExtension)://shared") else { return }
        var r: UIResponder? = self
        while let now = r {
            if let app = now as? UIApplication {
                _ = await app.open(url)
                return
            }
            r = now.next
        }
    }
}

/// One thing that is given, in whatever form the other app has it.
@MainActor private struct Gift {
    let provider: NSItemProvider
    init(_ p: NSItemProvider) { provider = p }

    /// What was loaded: a copy, as the system takes its file back.
    private enum Thing: Sendable {
        case file(URL), text(String), link(URL), data(Data)
    }

    func add(to parcel: inout ShareBox.Parcel, title: String?) async {
        for type in types {
            guard let thing = await load(type) else { continue }
            switch thing {
            case .file(let u):
                defer { try? FileManager.default.removeItem(at: u.deletingLastPathComponent()) }
                guard (try? parcel.add(file: u, named: name(u.lastPathComponent, type))) != nil else { continue }
            case .text(let t): parcel.add(.text(t))
            case .link(let u): parcel.add(.link(u, title: title))
            case .data(let d): guard (try? parcel.add(data: d, named: name(nil, type))) != nil else { continue }
            }
            return
        }
    }

    /// The best form first: a file, a link, a picture or whatever it is,
    /// plain text.
    private var types: [UTType] {
        let all = provider.registeredTypeIdentifiers.compactMap { UTType($0) }
        func rank(_ t: UTType) -> Int { t.conforms(to: .fileURL) ? 0 : t.conforms(to: .url) ? 1 : t.conforms(to: .plainText) ? 3 : t.conforms(to: .text) ? 4 : 2 }
        return all.enumerated().sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }.map(\.element)
    }

    private func name(_ file: String?, _ type: UTType) -> String {
        let ext = type.preferredFilenameExtension
        // A picture without a name of its own, by the moment it came.
        let own = provider.suggestedName ?? file ?? Date().formatted(.verbatim("\(year: .defaultDigits)-\(month: .twoDigits)-\(day: .twoDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)).\(minute: .twoDigits).\(second: .twoDigits)", timeZone: .current, calendar: .current))
        guard (own as NSString).pathExtension.isEmpty else { return own }
        let e = file.map { ($0 as NSString).pathExtension }.flatMap { $0.isEmpty ? nil : $0 } ?? ext
        return e.map { own + "." + $0 } ?? own
    }

    private func load(_ type: UTType) async -> Thing? {
        await withCheckedContinuation { done in
            provider.loadItem(forTypeIdentifier: type.identifier) { item, _ in
                done.resume(returning: Self.thing(item, type))
            }
        }
    }

    private nonisolated static func thing(_ item: (any NSSecureCoding)?, _ type: UTType) -> Thing? {
        switch item {
        case let u as URL: u.isFileURL ? copy(u).map(Thing.file) : .link(u)
        case let s as String: .text(s)
        case let s as NSAttributedString: .text(s.string)
        case let i as UIImage: i.pngData().map(Thing.data)
        case let d as Data:
            if type.conforms(to: .url) { URL(dataRepresentation: d, relativeTo: nil).flatMap { thing($0 as NSURL, type) } }
            else if type == .plainText || type == .utf8PlainText, let s = String(data: d, encoding: .utf8) { .text(s) }
            else { .data(d) }
        default: nil
        }
    }

    private nonisolated static func copy(_ u: URL) -> URL? {
        let scoped = u.startAccessingSecurityScopedResource()
        defer { if scoped { u.stopAccessingSecurityScopedResource() } }
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString), to = dir.appending(path: u.lastPathComponent)
        var failure: NSError?, done = false
        NSFileCoordinator().coordinate(readingItemAt: u, options: .withoutChanges, error: &failure) { at in
            done = (try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)) != nil && (try? FileManager.default.copyItem(at: at, to: to)) != nil
        }
        return done ? to : nil
    }
}
