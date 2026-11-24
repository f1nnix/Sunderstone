// The actions that write into the vault (the core's captures, see
// core/README.md "Shortcuts (App Intents)"): New Block for Today, Add to
// Daily Note, Save to Day Folder, Add Voice Note (the Mac's: it transcribes
// there); Get Daily Note; and Resume Last Block. Blocks are items of the
// day's page (an outline). Both apps have them. They need no window (only
// an open vault, which a capture at launch waits for), so they run in the
// background, except New Block with Open and Resume Last Block, which show
// Konijn.
//
// Files from Shortcuts are handed to the core as paths: a file's own (with
// its security scope) when Shortcuts gives one, else its data written to a
// folder of ours, removed once the core has copied it in.

import AppIntents
import Foundation
import KonijnIntents
import UniformTypeIdentifiers

// MARK: - New Block

struct NewBlockIntent: AppIntent {
    static let title: LocalizedStringResource = "New Block for Today"
    static let description = IntentDescription(
        "Adds a block at the end of today’s page: the title as its first line and the text under it (without a title, the text’s first paragraph is the block), and the files, copied into today’s folder, as its links. Gives the page’s link. With Open, Konijn shows it, ready for typing.")
    static let supportedModes: IntentModes = [.background, .foreground(.dynamic)]

    @Parameter(title: "Text", description: "The block’s text.", inputOptions: String.IntentInputOptions(keyboardType: .default, multiline: true),
               inputConnectionBehavior: .connectToPreviousIntentResult)
    var text: String?

    @Parameter(title: "Title", description: "The block’s first line, with the text under it.")
    var title: String?

    @Parameter(title: "Files", description: "Files copied into today’s folder and linked from the block.")
    var files: [IntentFile]?

    @Parameter(title: "Open", description: "Show today’s page in Konijn, ready for typing in the block.", default: false)
    var open: Bool

    static var parameterSummary: some ParameterSummary {
        Summary("New block for today with \(\.$text)") {
            \.$title
            \.$files
            \.$open
        }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let (text, title, files, open) = (text, title, files ?? [], open)
        if open, !KonijnIntents.isScripted, systemContext.currentMode.canContinueInForeground {
            try? await continueInForeground(alwaysConfirm: false)
        }
        let link = try await KonijnIntents.performing("NewBlock", foreground: open) { host in
            let staged = try StagedFiles(files)
            defer { staged.cleanUp() }
            let answer = await host.capture(.newBlock(text: text, files: staged.paths, title: title, open: open))
            return try answer.link(or: "Konijn couldn’t make the block.")
        }
        return .result(value: link)
    }
}

// MARK: - Add to Daily Note

/// Where Add to Daily Note adds.
enum CaptureTargetOption: String, AppEnum {
    case newBlock
    case lastBlock

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Place"
    static let caseDisplayRepresentations: [CaptureTargetOption: DisplayRepresentation] = [
        .newBlock: DisplayRepresentation(title: "New Block", subtitle: "A block of its own at the end of the page"),
        .lastBlock: DisplayRepresentation(title: "Under the Last Block", subtitle: "Under the page’s last block (a new one if there is none)"),
    ]

    var target: KonijnCaptureTarget {
        switch self {
        case .newBlock: .newBlock
        case .lastBlock: .lastBlock
        }
    }
}

struct AddToTodayIntent: AppIntent {
    static let title: LocalizedStringResource = "Add to Daily Note"
    static let description = IntentDescription(
        "Adds text and files to a day’s page in Konijn (today’s unless you pick a day), without showing it: as a new block, or under the page’s last block. Gives the page’s link.")
    static let supportedModes: IntentModes = .background

    @Parameter(title: "Text", description: "What to add.", inputOptions: String.IntentInputOptions(keyboardType: .default, multiline: true),
               requestValueDialog: "What should go into the day?", inputConnectionBehavior: .connectToPreviousIntentResult)
    var text: String?

    @Parameter(title: "Files", description: "Files copied into the day’s folder and linked where the text goes.")
    var files: [IntentFile]?

    @Parameter(title: "As", description: "Where it goes.", default: .newBlock)
    var target: CaptureTargetOption

    @Parameter(title: "Day", description: "The day whose page it goes to; today when empty.", kind: .date)
    var day: Date?

    static var parameterSummary: some ParameterSummary {
        Summary("Add \(\.$text) to the daily note as \(\.$target)") {
            \.$day
            \.$files
        }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        var text = text
        let files = files ?? []
        if (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, files.isEmpty {
            // Nothing given: Shortcuts asks (never in a scripted run).
            guard !KonijnIntents.isScripted else { throw KonijnIntentError("Give text or files to add.") }
            text = try await $text.requestValue("What should go into today?")
        }
        let target = target.target
        let day = day.map(dayString)
        let link = try await KonijnIntents.performing("AddToToday", foreground: false) { host in
            let staged = try StagedFiles(files)
            defer { staged.cleanUp() }
            let answer = await host.capture(.addToToday(text: text, files: staged.paths, target: target, day: day))
            return try answer.link(or: "Konijn couldn’t add to the daily note.")
        }
        return .result(value: link)
    }
}

// MARK: - Get Daily Note

struct GetDailyNoteIntent: AppIntent {
    static let title: LocalizedStringResource = "Get Daily Note"
    static let description = IntentDescription(
        "Gives the text of a day’s page in Konijn (today’s unless you pick a day): its blocks, as Markdown. The day must have a note.")
    static let supportedModes: IntentModes = .background

    @Parameter(title: "Day", description: "The day whose page to read; today when empty.", kind: .date)
    var day: Date?

    static var parameterSummary: some ParameterSummary {
        Summary("Get the daily note of \(\.$day)")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let day = day.map(dayString)
        let text = try await KonijnIntents.performing("GetDailyNote", foreground: false) { host in
            let answer = await host.capture(.getDailyNote(day: day))
            guard answer.ok else { throw KonijnIntentError(answer.message ?? "Konijn couldn’t read the daily note.") }
            return answer.text ?? ""
        }
        return .result(value: text)
    }
}

// MARK: - Save to Day Folder

struct SaveToDayFolderIntent: AppIntent {
    static let title: LocalizedStringResource = "Save to Day Folder"
    static let description = IntentDescription(
        "Copies files into today’s folder in Konijn’s vault, keeping their names, and gives their links (![[name]]).")
    static let supportedModes: IntentModes = .background

    @Parameter(title: "Files", description: "The files to save.", inputConnectionBehavior: .connectToPreviousIntentResult)
    var files: [IntentFile]

    static var parameterSummary: some ParameterSummary {
        Summary("Save \(\.$files) to today’s folder")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<[String]> {
        let files = files
        guard !files.isEmpty else { throw KonijnIntentError("Give files to save.") }
        let links = try await KonijnIntents.performing("SaveToDayFolder", foreground: false) { host in
            let staged = try StagedFiles(files)
            defer { staged.cleanUp() }
            let answer = await host.capture(.saveToDayFolder(files: staged.paths))
            let lines = try answer.link(or: "Konijn couldn’t save the files.")
            return lines.split(separator: "\n").map(String.init)
        }
        return .result(value: links)
    }
}

// MARK: - Add Voice Note

#if os(macOS)
struct AddVoiceNoteIntent: AppIntent {
    static let title: LocalizedStringResource = "Add Voice Note"
    static let description = IntentDescription(
        "Saves a recording into today’s folder and adds a block to today’s page with it and, if asked, its transcript under it (made on this Mac). Gives the page’s link.")
    static let supportedModes: IntentModes = .background

    @Parameter(title: "Audio", description: "The recording (Record Audio’s, say).", supportedContentTypes: [.audio],
               inputConnectionBehavior: .connectToPreviousIntentResult)
    var audio: IntentFile

    @Parameter(title: "Transcribe", description: "Put the transcript under the recording (on-device speech recognition).", default: true)
    var transcribe: Bool

    @Parameter(title: "Title", description: "The block’s first line, with the recording under it.")
    var title: String?

    static var parameterSummary: some ParameterSummary {
        Summary("Add voice note \(\.$audio)") {
            \.$transcribe
            \.$title
        }
    }

    /// What the last one said besides its link (scripted runs check it).
    @MainActor static var lastDialog: String?

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let (audio, transcribe, title) = (audio, transcribe, title)
        let (link, said) = try await KonijnIntents.performing("AddVoiceNote", foreground: false) { host in
            let staged = try StagedFiles([audio])
            defer { staged.cleanUp() }
            guard let path = staged.paths.first else { throw KonijnIntentError("The recording couldn’t be read.") }
            var transcript: String?
            var said: String
            if transcribe {
                // No transcribing (nor asking to) for a capture that can't be made.
                try await KonijnIntents.ready(host, "AddVoiceNote")
                let outcome = await VoiceTranscriber.transcribe(URL(filePath: path), mayAsk: !KonijnIntents.isScripted)
                transcript = outcome.text
                said = outcome.text ?? outcome.reason ?? "No transcript."
            } else {
                said = "Saved without a transcript."
            }
            let answer = await host.capture(.voiceNote(audio: path, transcript: transcript, title: title))
            return (try answer.link(or: "Konijn couldn’t add the voice note."), said)
        }
        Self.lastDialog = said
        return .result(value: link, dialog: IntentDialog(stringLiteral: said))
    }
}
#endif

// MARK: - Resume Last Block

struct ResumeLastBlockIntent: AppIntent {
    static let title: LocalizedStringResource = "Resume Last Block"
    static let description = IntentDescription(
        "Opens today’s page in Konijn, the caret at the end of its last block (in a new block if it has none).")
    static let supportedModes: IntentModes = .foreground(.immediate)

    @MainActor
    func perform() async throws -> some IntentResult {
        let id = "daily.resume-block"
        try await KonijnIntents.performing("ResumeLastBlock", foreground: true) { host in
            try await KonijnIntents.ready(host, command: id, "ResumeLastBlock")
            guard host.run(command: id) else { throw KonijnIntentError("Konijn can’t resume the last block now.") }
        }
        return .result()
    }
}

// MARK: - Files from Shortcuts

/// Files handed to the core by path, until it answered.
@MainActor
final class StagedFiles {
    private(set) var paths: [String] = []
    private var scoped: [URL] = []
    private var folder: URL?

    init(_ files: [IntentFile]) throws {
        do {
            for (i, file) in files.enumerated() { try add(file, i) }
        } catch {
            cleanUp()
            throw KonijnIntentError("A file couldn’t be read: \(error.localizedDescription)")
        }
    }

    private func add(_ file: IntentFile, _ i: Int) throws {
        if let url = file.fileURL, url.isFileURL {
            let scope = url.startAccessingSecurityScopedResource()
            let path = url.path(percentEncoded: false)
            var isDir: ObjCBool = false
            if FileManager.default.isReadableFile(atPath: path),
               FileManager.default.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue {
                if scope { scoped.append(url) }
                paths.append(path)
                return
            }
            if scope { url.stopAccessingSecurityScopedResource() }
        }
        // Its data, in a folder of its own (the core keeps the file's name).
        let root = try folder ?? makeFolder()
        let dir = root.appending(path: String(i), directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appending(path: Self.name(of: file))
        try file.data.write(to: dest)
        paths.append(dest.path(percentEncoded: false))
    }

    private func makeFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "Konijn-shortcut-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        folder = url
        return url
    }

    /// A safe file name: Shortcuts' own, else one from its type.
    static func name(of file: IntentFile) -> String {
        let given = file.filename.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !given.isEmpty, given != ".", given != ".." { return given }
        let ext = file.type?.preferredFilenameExtension.map { ".\($0)" } ?? ""
        return "File\(ext)"
    }

    func cleanUp() {
        for url in scoped { url.stopAccessingSecurityScopedResource() }
        scoped.removeAll()
        if let folder { try? FileManager.default.removeItem(at: folder) }
        folder = nil
    }
}

extension KonijnCaptureAnswer {
    /// The link, or the failure as Shortcuts shows it.
    func link(or fallback: String) throws -> String {
        guard ok else { throw KonijnIntentError(message ?? fallback) }
        return link ?? ""
    }
}
