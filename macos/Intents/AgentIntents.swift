// Ask Agent: an agent run in the vault (the agent_command setting: Claude
// Code by default) with a prompt, a skill or both, from Shortcuts. It runs
// as Konijn's own runs do (its pane, its questions); the action waits for
// its answer, up to a timeout, and a run that outlasts it goes on in Konijn.

#if os(macOS)
import AppIntents
import Foundation
import KonijnIntents

// MARK: - Skills

/// A skill agents have in the vault (`.claude/skills/<name>/SKILL.md`).
struct SkillEntity: AppEntity {
    static var typeDisplayRepresentation: TypeDisplayRepresentation { "Agent Skill" }
    static let defaultQuery = SkillQuery()

    /// Its name.
    let id: String
    let summary: String

    var displayRepresentation: DisplayRepresentation {
        summary.isEmpty ? DisplayRepresentation(title: "\(id)") : DisplayRepresentation(title: "\(id)", subtitle: "\(summary)")
    }
}

/// The skills of the active note's folder and the folders above it, the
/// vault's included (the core's agent context).
struct SkillQuery: EntityStringQuery {
    @MainActor
    func all() async throws -> [SkillEntity] {
        try await KonijnIntents.performing("SkillQuery", foreground: false) { host in
            try await KonijnIntents.ready(host, "SkillQuery")
            return host.skills().map { SkillEntity(id: $0.name, summary: $0.description) }
        }
    }

    /// A skill a shortcut saved stays itself even when this folder doesn't
    /// list it (the run says if it isn't there).
    func entities(for identifiers: [String]) async throws -> [SkillEntity] {
        let known = (try? await all()) ?? []
        return identifiers.map { id in known.first { $0.id == id } ?? SkillEntity(id: id, summary: "") }
    }

    func entities(matching string: String) async throws -> [SkillEntity] {
        try await all().filter { $0.id.localizedStandardContains(string) || $0.summary.localizedStandardContains(string) }
    }

    func suggestedEntities() async throws -> [SkillEntity] {
        try await all()
    }
}

// MARK: - Ask Agent

struct AskAgentIntent: AppIntent {
    static let title: LocalizedStringResource = "Ask Agent"
    static let description = IntentDescription(
        "Starts an agent in Konijn’s vault with a prompt, a skill or both, and gives its answer. It shows in Konijn as its runs do; one that takes longer than the timeout goes on there.")
    static let supportedModes: IntentModes = .background

    @Parameter(title: "Prompt", description: "What the agent should do.",
               inputOptions: String.IntentInputOptions(keyboardType: .default, multiline: true),
               requestValueDialog: "What should the agent do?", inputConnectionBehavior: .connectToPreviousIntentResult)
    var prompt: String?

    @Parameter(title: "Skill", description: "One of the vault’s skills (.claude/skills).")
    var skill: SkillEntity?

    @Parameter(title: "Folder", description: "Where the agent runs, relative to the vault (“/” for the vault itself); the active note’s folder when empty.")
    var folder: String?

    @Parameter(title: "Wait for the Answer", description: "Wait until the agent is done and give its answer.", default: true)
    var wait: Bool

    @Parameter(title: "Timeout", description: "Seconds to wait for the answer.", default: 300, controlStyle: .field,
               inclusiveRange: (lowerBound: 1, upperBound: 3600))
    var timeout: Int

    static var parameterSummary: some ParameterSummary {
        When(\.$wait, .equalTo, true) {
            Summary("Ask the agent \(\.$prompt)") {
                \.$skill
                \.$folder
                \.$wait
                \.$timeout
            }
        } otherwise: {
            Summary("Ask the agent \(\.$prompt)") {
                \.$skill
                \.$folder
                \.$wait
            }
        }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        var prompt = prompt?.trimmingCharacters(in: .whitespacesAndNewlines)
        if prompt?.isEmpty == true { prompt = nil }
        let skill = skill?.id
        if prompt == nil, skill == nil {
            // Nothing asked: Shortcuts asks (never in a scripted run).
            guard !KonijnIntents.isScripted else { throw KonijnIntentError("Say what the agent should do: a prompt or a skill.") }
            prompt = try await $prompt.requestValue("What should the agent do?")
        }
        let folder = folder.map { $0.trimmingCharacters(in: .whitespaces) }.flatMap { f -> String? in
            if f.isEmpty { return nil }
            return f == "/" || f == "." ? "" : f.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        }
        let (wait, timeout) = (wait, max(1, timeout))
        let answer = try await KonijnIntents.performing("AskAgent", foreground: false) { host in
            let request = await host.startAgent(prompt: prompt, skill: skill, folder: folder)
            // Not waiting: until it is under way (or couldn't start).
            let deadline = Date().addingTimeInterval(wait ? Double(timeout) : 5)
            var run: KonijnAgentRun?
            while true {
                run = host.agentRun(request: request)
                if let r = run, r.ended || (!wait && r.state != .starting) { break }
                if Date() > deadline { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            guard let run else { throw KonijnIntentError("Konijn didn’t start the agent.") }
            switch run.state {
            case .done(ok: true):
                return run.result ?? ""
            case .done(ok: false):
                throw KonijnIntentError(run.result.flatMap { $0.isEmpty ? nil : $0 } ?? "The agent failed.")
            case let .failed(message):
                throw KonijnIntentError(message)
            case .cancelled:
                throw KonijnIntentError("The agent was stopped in Konijn.")
            case .starting, .running:
                return wait ? "Still running in Konijn after \(timeout) s: \(run.title)." : "Running in Konijn: \(run.title)."
            }
        }
        return .result(value: answer)
    }
}
#endif
