// Scripted runs (`--script`, KonijnUI's ScriptRunner) perform the actions
// in-process, as Shortcuts would: `intent:NAME key=value|key=value`
// constructs the intent struct here, sets its parameters and calls
// `perform()`. Files are paths (relative to the working directory); a path
// written `data:PATH` is handed over as its data, as Shortcuts hands over
// what it has no file for. Days are `YYYY-MM-DD`; Bools `yes`/`no`.

#if os(macOS)
import AppIntents
import Foundation
import KonijnIntents

enum ScriptedIntents {
    @MainActor static func install() {
        KonijnIntents.scripted = { name, parameters in try await perform(name, parameters) }
    }

    @MainActor
    static func perform(_ name: String, _ p: [String: String]) async throws -> KonijnScriptedIntent {
        switch name {
        case "OpenDailyNote":
            let i = OpenDailyNoteIntent()
            i.day = try p["day"].map(date)
            _ = try await i.perform()
            return KonijnScriptedIntent(value: nil)
        case "NewBlock":
            let i = NewBlockIntent()
            i.text = p["text"]
            i.title = p["title"]
            i.files = try p["files"].map(files)
            i.open = bool(p["open"]) ?? false
            return KonijnScriptedIntent(value: try await i.perform().value)
        case "AddToToday":
            let i = AddToTodayIntent()
            i.text = p["text"]
            i.files = try p["files"].map(files)
            if let t = p["target"] {
                guard let target = CaptureTargetOption(rawValue: t) else { throw KonijnIntentError("no target \(t)") }
                i.target = target
            }
            i.day = try p["day"].map(date)
            return KonijnScriptedIntent(value: try await i.perform().value)
        case "GetDailyNote":
            let i = GetDailyNoteIntent()
            i.day = try p["day"].map(date)
            return KonijnScriptedIntent(value: try await i.perform().value)
        case "SaveToDayFolder":
            let i = SaveToDayFolderIntent()
            i.files = try files(p["files"] ?? "")
            return KonijnScriptedIntent(value: try await i.perform().value?.joined(separator: "\n"))
        case "AddVoiceNote":
            let i = AddVoiceNoteIntent()
            guard let audio = try files(p["audio"] ?? "").first else { throw KonijnIntentError("no audio") }
            i.audio = audio
            i.transcribe = bool(p["transcribe"]) ?? true
            i.title = p["title"]
            AddVoiceNoteIntent.lastDialog = nil
            let value = try await i.perform().value
            return KonijnScriptedIntent(value: value, dialog: AddVoiceNoteIntent.lastDialog)
        case "ResumeLastBlock":
            _ = try await ResumeLastBlockIntent().perform()
            return KonijnScriptedIntent(value: nil)
        case "RunCommand":
            let i = RunCommandIntent()
            let id = p["command"] ?? ""
            guard let c = try await CommandQuery().entities(for: [id]).first else { throw KonijnIntentError("no command \(id)") }
            i.command = c
            _ = try await i.perform()
            return KonijnScriptedIntent(value: nil)
        case "GetVault":
            return KonijnScriptedIntent(value: try await GetVaultIntent().perform().value)
        case "AskAgent":
            let i = AskAgentIntent()
            i.prompt = p["prompt"]
            if let s = p["skill"] { i.skill = try await SkillQuery().entities(for: [s]).first }
            i.folder = p["folder"]
            i.wait = bool(p["wait"]) ?? true
            i.timeout = p["timeout"].flatMap(Int.init) ?? 300
            return KonijnScriptedIntent(value: try await i.perform().value)
        case "Skills":
            // The Skill parameter's list, as Shortcuts shows it.
            return KonijnScriptedIntent(value: try await SkillQuery().suggestedEntities().map(\.id).joined(separator: ","))
        default:
            throw KonijnIntentError("no intent \(name)")
        }
    }

    private static func bool(_ s: String?) -> Bool? {
        switch s {
        case "yes", "true", "1": true
        case "no", "false", "0": false
        default: nil
        }
    }

    private static func date(_ s: String) throws -> Date {
        let parts = s.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3,
              let d = Calendar.current.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2], hour: 12)) else {
            throw KonijnIntentError("not a day: \(s)")
        }
        return d
    }

    private static func files(_ list: String) throws -> [IntentFile] {
        try list.split(separator: ",").map { item in
            let s = String(item)
            let asData = s.hasPrefix("data:")
            let url = URL(filePath: asData ? String(s.dropFirst(5)) : s).absoluteURL
            guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else { throw KonijnIntentError("no file \(s)") }
            if asData { return IntentFile(data: try Data(contentsOf: url), filename: url.lastPathComponent) }
            return IntentFile(fileURL: url)
        }
    }
}
#endif
