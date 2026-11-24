#if os(macOS)
// The app's side of the App Intents (KonijnIntents): readiness, the
// palette's commands and running one, the vault, captures and agent runs —
// all the core's.
//
// A capture or an agent start goes to the core with a number of ours; the
// answer is polled from the core's state (`captureResult`, `agentRun`),
// not from snapshots, which are the store's. Actions that show Konijn bring
// its windows first (`leaveHeadless`); the others leave a Konijn launched
// for them in the background (see `AppStore.headless`).

import AppKit
import KonijnIntents
import KonijnRust

@MainActor
final class AppIntentHost: KonijnIntentHost {
    /// The numbers of captures and agent starts: unique while the app runs.
    private var nextRequest: UInt64 = 1
    /// Actions under way, and whether one that shows Konijn began (both
    /// also before the store is made: an action may come at launch).
    private(set) static var running = 0
    private(set) static var foregroundBegun = false

    func waitUntilReady(command: String?) async -> Bool {
        // Up to 5 s: the core reads its settings and opens the vault at launch.
        for _ in 0..<200 {
            if let store = AppStore.shared, store.snapshot.ready, store.snapshot.vault != nil,
               command.map({ store.commandsByID[$0] != nil }) ?? true {
                return true
            }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return false
    }

    func commands() -> [(id: String, title: String)] {
        (AppStore.shared?.commands ?? [])
            .filter(\.palette)
            .map { ($0.id, "\($0.category): \($0.name)") }
            .sorted { $0.1.localizedStandardCompare($1.1) == .orderedAscending }
    }

    func run(command id: String) -> Bool {
        guard let store = AppStore.shared, let c = store.commandsByID[id], c.enabled || c.owner == .shell else { return false }
        bringForward(store)
        return store.run(id)
    }

    var vaultPath: String? {
        AppStore.shared?.snapshot.vault?.root ?? AppStore.shared?.settings.vault
    }

    // MARK: - Background launches

    func intentBegan(_ name: String, foreground: Bool) {
        Self.running += 1
        if foreground { Self.foregroundBegun = true }
        AppStore.shared?.intentBegan(foreground: foreground)
    }

    func intentEnded(_ name: String) {
        Self.running = max(0, Self.running - 1)
        AppStore.shared?.intentEnded()
    }

    /// Konijn in front, its windows shown, the active one key.
    private func bringForward(_ store: AppStore) {
        store.leaveHeadless()
        NSApp.activate()
        store.activeWindow?.window?.makeKeyAndOrderFront(nil)
    }

    /// The store, once the app made it (at launch, before the vault).
    private func store() async -> AppStore? {
        for _ in 0..<200 {
            if let s = AppStore.shared { return s }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return nil
    }

    private func request() -> UInt64 {
        defer { nextRequest += 1 }
        return nextRequest
    }

    // MARK: - Captures

    func capture(_ capture: KonijnCapture) async -> KonijnCaptureAnswer {
        guard let store = await store() else { return KonijnCaptureAnswer(ok: false, message: "Konijn didn’t start.") }
        let action: CaptureAction
        switch capture {
        case let .newBlock(text, files, title, open):
            if open { bringForward(store) }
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
            bringForward(store)
            action = .openDailyNote(day: day)
        case let .getDailyNote(day):
            action = .getDailyNote(day: day)
        }
        let n = request()
        // Open notes hand their text over first (Add to Today may write to one).
        store.flushEditors()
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

    // MARK: - Agents

    func skills() -> [KonijnSkill] {
        guard let store = AppStore.shared else { return [] }
        var out: [KonijnSkill] = []
        var names: Set<String> = []
        // The active note's folder chain (the vault's skills included), else any window's.
        let windows = [store.snapshot.activeWindow].compactMap { $0 } + store.snapshot.windows.map(\.id)
        for id in windows {
            guard let context = store.core.agentContext(window: id) else { continue }
            for s in context.skills where names.insert(s.name).inserted {
                out.append(KonijnSkill(name: s.name, description: s.description, folder: s.folder))
            }
            break
        }
        // No window: the vault's own skills, from its folder.
        if out.isEmpty, let root = store.snapshot.vault?.root {
            out = Self.vaultSkills(root)
        }
        return out.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// `<vault>/.claude/skills/<name>/SKILL.md`, with the description in its frontmatter.
    static func vaultSkills(_ root: String) -> [KonijnSkill] {
        let dir = URL(filePath: root, directoryHint: .isDirectory).appending(path: ".claude/skills")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path(percentEncoded: false))) ?? []
        return names.filter { !$0.hasPrefix(".") }.compactMap { name in
            guard let text = try? String(contentsOf: dir.appending(path: "\(name)/SKILL.md"), encoding: .utf8) else { return nil }
            let description = text.split(separator: "\n").lazy
                .first { $0.hasPrefix("description:") }
                .map { $0.dropFirst("description:".count).trimmingCharacters(in: .whitespaces) } ?? ""
            return KonijnSkill(name: name, description: description, folder: "")
        }
    }

    func startAgent(prompt: String?, skill: String?, folder: String?) async -> UInt64 {
        let n = request()
        guard let store = await store() else { return n }
        // Starts aren't queued until a vault is open: wait for it a moment
        // (without one, the core makes the run, failed, saying so).
        for _ in 0..<200 where store.snapshot.vault == nil {
            try? await Task.sleep(for: .milliseconds(25))
        }
        store.flushEditors()
        store.send(.agent(input: .start(folder: folder, skill: skill, prompt: prompt, note: nil, request: n)))
        return n
    }

    func agentRun(request: UInt64) -> KonijnAgentRun? {
        guard let r = AppStore.shared?.core.agentRun(request: request) else { return nil }
        let state: KonijnAgentRun.State = switch r.state {
        case .starting: .starting
        case .running: .running
        case let .done(ok): .done(ok: ok)
        case let .failed(message): .failed(message)
        case .cancelled: .cancelled
        }
        return KonijnAgentRun(title: r.title, state: state, result: r.result)
    }
}
#endif
