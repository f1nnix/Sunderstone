#if os(iOS)
// The iOS app's side of the App Intents (KonijnIntents): Shortcuts, Siri and
// Spotlight run Konijn's commands and write into the vault through it, all
// the core's, as on the Mac (KonijnUI's IntentHost).
//
// A capture goes to the core with a number of ours; the answer is polled
// from the core's state (`captureResult`), not from snapshots: a capture
// sent at launch waits in the core for the vault the app opens. Ask Agent
// is the Mac's (agents don't run on the phone).

import Foundation
import KonijnIntents
import KonijnRust

@MainActor
final class MobileIntentHost: KonijnIntentHost {
    weak var store: MobileStore?
    /// The numbers of captures: unique while the app runs.
    private var nextRequest: UInt64 = 1

    init(store: MobileStore) {
        self.store = store
    }

    func waitUntilReady(command: String?) async -> Bool {
        // Up to 5 s: the core reads its settings, the app opens the vault.
        for _ in 0..<200 {
            if let s = store, s.snapshot.ready, s.snapshot.vault != nil,
               command.map({ s.commandsByID[$0] != nil && !MobileStore.lacks($0) }) ?? true {
                return true
            }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return false
    }

    func commands() -> [(id: String, title: String)] {
        (store?.commands ?? [])
            .filter { $0.palette && !MobileStore.lacks($0.id) && !$0.id.hasPrefix("agent.") }
            .map { ($0.id, "\($0.category): \($0.name)") }
            .sorted { $0.1.localizedStandardCompare($1.1) == .orderedAscending }
    }

    func run(command id: String) -> Bool {
        guard let store, let c = store.commandsByID[id], c.enabled || c.owner == .shell else { return false }
        return store.run(id)
    }

    var vaultPath: String? {
        store?.snapshot.vault?.root
    }

    // MARK: - Captures

    func capture(_ capture: KonijnCapture) async -> KonijnCaptureAnswer {
        guard let store else { return KonijnCaptureAnswer(ok: false, message: "Konijn didn’t start.") }
        let action: CaptureAction
        switch capture {
        case let .newBlock(text, files, title, open):
            if open { store.expectNote() }
            action = .newBlock(text: text, files: files, title: title, open: open)
        case let .addToToday(text, files, target, day):
            let t: CaptureTarget = switch target {
            case .newBlock: .newBlock
            case .lastBlock: .lastBlock
            case .dayNote: .dayNote
            }
            action = .addToToday(text: text, files: files, target: t, day: day)
        case let .saveToDayFolder(files):
            action = .saveToDayFolder(files: files)
        case let .voiceNote(audio, transcript, title):
            action = .voiceNote(audio: audio, transcript: transcript, title: title)
        case let .openDailyNote(day):
            store.expectNote()
            action = .openDailyNote(day: day)
        case let .getDailyNote(day):
            action = .getDailyNote(day: day)
        }
        let n = nextRequest
        nextRequest += 1
        // The open note hands its text over first (Add to Today may write to it).
        store.flush()
        store.send(.capture(request: n, action: action))
        // Every ~50 ms, up to ~10 s (a capture sent at launch waits for the vault).
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if let r = store.core.captureResult(request: n) {
                return KonijnCaptureAnswer(ok: r.ok, path: r.path, link: r.link, paths: r.paths, message: r.message, text: r.text)
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return KonijnCaptureAnswer(ok: false, message: "Konijn didn’t answer in time.")
    }
}

extension MobileStore {
    /// Let Shortcuts run this store's commands and captures (the app calls
    /// it once, at launch, before an intent can arrive).
    public func installIntentHost() {
        KonijnIntents.host = MobileIntentHost(store: self)
    }
}
#endif
