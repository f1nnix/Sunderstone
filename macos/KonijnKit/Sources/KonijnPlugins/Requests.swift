// Carrying out what plugins ask for: every asynchronous call of the API
// (`native.send`) lands here, on the main actor, and is done through
// `PluginHostApp` the way a user action is.

import Foundation
import KonijnCore
import KonijnMarkdown

extension PluginManager {
    /// Carry out a request of a plugin's load `generation`; nil if it
    /// answers later by itself.
    func request(_ plugin: String, _ generation: Int, _ call: UInt64, _ method: String, _ args: JSONValue) -> Result<JSONValue, PluginAPIError>? {
        guard let app else { return .failure(.failed("no window")) }
        let entry = entry(plugin)
        func may(_ permission: String) -> Bool { entry?.manifest.may(permission) ?? false }
        let openNote = seen.note
        let root = self.root
        func abs(_ rel: String) -> Result<URL, PluginAPIError> {
            guard let root else { return .failure(.failed("no vault is open")) }
            return vaultPath(root, rel)
        }
        func needsVault(_ rel: String) -> PluginAPIError? {
            trimmedPath(rel) == openNote || may("vault") ? nil : .permission("vault")
        }
        func arg(_ key: String) -> String { args[key]?.string ?? "" }
        let ok: Result<JSONValue, PluginAPIError> = .success(.null)
        func failed(_ m: String) -> Result<JSONValue, PluginAPIError> { .failure(.failed(m)) }
        func permission(_ p: String) -> Result<JSONValue, PluginAPIError> { .failure(.permission(p)) }

        switch method {
        // -- Commands --
        case "commands.register":
            let id = arg("id")
            guard id.hasPrefix("\(plugin).") else { return failed("bad command id") }
            let menus = (args["menus"]?.array ?? []).map { PluginMenuPlacement(menu: $0["menu"]?.string ?? "", group: $0["group"]?.string) }
            let c = PluginCommand(plugin: plugin, pluginName: pluginName(plugin), id: id, name: arg("name"),
                                  hotkeys: (args["hotkeys"]?.array ?? []).compactMap(\.string),
                                  when: PluginWhen(rawValue: arg("when")) ?? .always, menus: menus,
                                  hidden: args["hidden"]?.bool ?? false, icon: args["icon"]?.string)
            commands.removeAll { $0.id == id }
            commands.append(c)
            app.addPluginCommand(c)
            return ok
        case "commands.update":
            let id = arg("id")
            guard id.hasPrefix("\(plugin).") else { return failed("bad command id") }
            if let i = commands.firstIndex(where: { $0.id == id }) {
                if let name = args["name"]?.string { commands[i].name = name }
                if let enabled = args["enabled"]?.bool { commands[i].enabled = enabled }
                if let checked = args["checked"]?.bool { commands[i].checked = checked }
                app.updatePluginCommand(commands[i])
            }
            return ok
        case "commands.unregister":
            let id = arg("id")
            if id.hasPrefix("\(plugin).") {
                commands.removeAll { $0.id == id }
                app.removePluginCommand(id)
            }
            return ok
        case "commands.run":
            // Announced once, as `commands:run`: by `runPluginCommand`, or
            // by the app for a built-in one (`runBuiltinCommand`).
            let id = arg("id")
            if commands.contains(where: { $0.id == id }) {
                return runPluginCommand(id, source: .api, args: args["args"]) ? ok : failed("\(id) can’t run now")
            }
            return app.runBuiltinCommand(id) ? ok : failed("no command \(id)")

        // -- Settings --
        case "settings.schema":
            let schema = args["schema"]?.object?.pairs ?? []
            if let i = entries.firstIndex(where: { $0.id == plugin }) {
                entries[i].schema = schema.map { (key: $0.key, spec: $0.value) }
            }
            onChange?()
            return ok
        case "settings.set":
            let key = arg("key")
            guard entry?.schema.contains(where: { $0.key == key }) == true else { return failed("no setting \(key)") }
            setSetting(plugin, key, args["value"] ?? .null)
            onChange?()
            return ok

        // -- Interface --
        case "ui.notice":
            let timeout = args["timeout"]?.double.map { min(max($0, 500), 60_000) / 1000 }
            notice(arg("message"), timeout: timeout)
            return ok
        case "ui.error":
            notice("\(pluginName(plugin)): \(arg("message"))")
            return ok
        case "ui.pick":
            let items = (args["items"]?.array ?? []).map { PluginPickItem(title: $0["title"]?.string ?? "", detail: $0["detail"]?.string ?? "") }
            let placeholder = args["placeholder"]?.string ?? "Choose…"
            let selected = args["selected"]?.int ?? 0
            Task { @MainActor [weak self, weak app] in
                let chosen = await app?.pick(items, placeholder: placeholder, selected: selected)
                self?.reply(plugin, generation, call, .success(chosen.map(JSONValue.int) ?? .null))
            }
            return nil
        case "ui.prompt":
            let title = args["title"]?.string
            let placeholder = args["placeholder"]?.string ?? ""
            let value = args["value"]?.string
            Task { @MainActor [weak self, weak app] in
                let text = await app?.prompt(title: title, placeholder: placeholder, value: value)
                self?.reply(plugin, generation, call, .success(.string(text)))
            }
            return nil
        case "ui.confirm":
            let confirmation = PluginConfirmation(title: arg("title"), message: args["message"]?.string,
                                                  confirm: args["confirm"]?.string ?? "OK", cancel: args["cancel"]?.string ?? "Cancel",
                                                  destructive: args["destructive"]?.bool ?? false)
            Task { @MainActor [weak self, weak app] in
                let yes = await app?.confirm(confirmation) ?? false
                self?.reply(plugin, generation, call, .success(.bool(yes)))
            }
            return nil

        // -- Workspace --
        case "workspace.open":
            let rel = trimmedPath(arg("path"))
            let url: URL
            switch abs(rel) {
            case .failure(let e): return .failure(e)
            case .success(let u): url = u
            }
            if !Support.isFile(url) {
                guard args["create"]?.bool == true else { return failed("no note \(rel)") }
                if let e = needsVault(rel) { return .failure(e) }
                if let e = Support.createFile(url, "") { return failed(e) }
            }
            app.rescanVault()
            app.setPlannerVisible(false)
            app.openNote(url)
            if let mode = args["mode"]?.string { app.setReadingMode(mode == "reading") }
            if let select = args["select"], let (a, h) = Support.positionRange(app.editorText, select) {
                app.setEditorSelection(anchor: a, head: h, reveal: true)
            } else if let line = args["line"]?.int {
                app.revealLine(line)
            }
            if args["focusTitle"]?.bool == true { app.focusTitle() }
            return ok
        case "workspace.back":
            app.goBack()
            return ok
        case "workspace.forward":
            app.goForward()
            return ok
        case "workspace.setMode":
            app.setReadingMode(arg("mode") == "reading")
            return ok
        case "workspace.showPlanner":
            app.setPlannerVisible(args["show"]?.bool ?? true)
            return ok
        case "planner.show":
            guard let value = args["day"], !value.isNull else {
                app.setPlannerVisible(true)
                return ok
            }
            guard let day = value.string else { return failed("not a day: \(value.serialized())") }
            guard LocalDate(day) != nil else { return failed("not a day: \(day)") }
            app.showPlanner(day: day)
            return ok
        case "workspace.setSidebarVisible":
            app.setSidebarVisible(args["visible"]?.bool ?? true)
            return ok
        case "workspace.revealInSidebar":
            switch abs(arg("path")) {
            case .failure(let e): return .failure(e)
            case .success(let url):
                app.setSidebarVisible(true)
                app.revealInSidebar(url)
                return ok
            }
        case "workspace.openVault":
            let path = arg("path")
            let url = URL(fileURLWithPath: path, isDirectory: true)
            guard !path.isEmpty, Support.isFolder(url) else { return failed("not a folder") }
            app.openVault(url)
            return ok

        // -- Editor --
        case "editor.edit":
            let base = args["base"]?.uint ?? UInt64.max
            let reveal = args["reveal"]?.bool ?? false
            let state = app.editorState
            guard state.note != nil, UInt64(clamping: max(0, state.version)) == base else { return .success(false) }
            let units = Array(app.editorText.utf16)
            var edits: [PluginTextEdit] = []
            for e in args["edits"]?.array ?? [] {
                guard let from = e["from"]?.int, let to = e["to"]?.int,
                      Support.isBoundary(units, from), Support.isBoundary(units, to)
                else { return .success(false) }
                edits.append(PluginTextEdit(range: min(from, to)..<max(from, to), text: e["text"]?.string ?? ""))
            }
            edits.sort { ($0.range.lowerBound, $0.range.upperBound) < ($1.range.lowerBound, $1.range.upperBound) }
            if zip(edits, edits.dropFirst()).contains(where: { $0.range.upperBound > $1.range.lowerBound }) { return .success(false) }
            let applied = edits.isEmpty ? true : app.applyEdits(edits, reveal: reveal)
            // The selection is in the coordinates of the new text.
            if applied, let sel = args["selection"], !sel.isNull {
                let after = Array(app.editorText.utf16)
                func offset(_ v: JSONValue?) -> Int {
                    let o = v?.int ?? 0
                    return Support.isBoundary(after, o) ? o : 0
                }
                app.setEditorSelection(anchor: offset(sel["anchor"]), head: offset(sel["head"]), reveal: reveal)
            }
            return .success(.bool(applied))
        case "editor.select":
            let (a, h) = (args["anchor"]?.int ?? 0, args["head"]?.int ?? 0)
            let units = Array(app.editorText.utf16)
            if Support.isBoundary(units, a), Support.isBoundary(units, h) {
                app.setEditorSelection(anchor: a, head: h, reveal: args["reveal"]?.bool ?? true)
            }
            return ok
        case "editor.scroll":
            let offset = args["offset"]?.int ?? 0
            if Support.isBoundary(Array(app.editorText.utf16), offset) {
                app.scrollEditor(toOffset: offset, center: arg("where") != "nearest")
            }
            return ok
        case "editor.focus":
            app.setPlannerVisible(false)
            app.focusEditor()
            return ok
        case "editor.save":
            app.saveNote()
            return ok

        // -- Vault --
        case "vault.read":
            let rel = trimmedPath(arg("path"))
            if let e = needsVault(rel) { return .failure(e) }
            if rel == openNote { return .success(.string(app.editorText)) }
            switch abs(rel) {
            case .failure(let e): return .failure(e)
            case .success(let url):
                do {
                    return .success(.string(try Disk.readNote(url).text))
                } catch {
                    return failed("\(rel): \(PluginManager.describe(error))")
                }
            }
        case "vault.write":
            let rel = trimmedPath(arg("path"))
            if let e = needsVault(rel) { return .failure(e) }
            switch abs(rel) {
            case .failure(let e): return .failure(e)
            case .success(let url): return writeNote(url, arg("text"), expect: args["expect"]?.string).map(JSONValue.bool)
            }
        case "metadata.setProperty", "metadata.removeProperty":
            let rel = trimmedPath(arg("path"))
            let key = arg("key")
            let value = args["value"] ?? .null
            if let e = needsVault(rel) { return .failure(e) }
            let url: URL
            switch abs(rel) {
            case .failure(let e): return .failure(e)
            case .success(let u): url = u
            }
            var result = failed("the note kept changing")
            for _ in 0..<5 {
                let current: String
                switch readCurrent(url) {
                case .failure(let e): return .failure(e)
                case .success(let t): current = t
                }
                let next = method == "metadata.setProperty"
                    ? setProperty(current, key: key, value: Support.yamlValue(value))
                    : removeProperty(current, key: key)
                switch writeNote(url, next, expect: current) {
                case .success(true):
                    result = ok
                case .success(false):
                    continue
                case .failure(let e):
                    result = .failure(e)
                }
                break
            }
            return result
        case "vault.create":
            let rel = trimmedPath(arg("path"))
            guard may("vault") else { return permission("vault") }
            var url: URL
            switch abs(rel) {
            case .failure(let e): return .failure(e)
            case .success(let u): url = u
            }
            if Support.exists(url) {
                guard arg("ifExists") == "unique" else { return failed("\(rel) already exists") }
                url = Support.uniquePath(url)
            }
            if let e = Support.createFile(url, arg("text")) { return failed(e) }
            app.rescanVault()
            changed([url])
            return .success(.string(root.flatMap { relativePath($0, url) }))
        case "vault.createFolder":
            guard may("vault") else { return permission("vault") }
            switch abs(arg("path")) {
            case .failure(let e): return .failure(e)
            case .success(let url):
                do {
                    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                } catch {
                    return failed(PluginManager.describe(error))
                }
                app.rescanVault()
                changed([url])
                return ok
            }
        case "vault.rename":
            guard may("vault") else { return permission("vault") }
            let from: URL, to: URL
            switch (abs(arg("path")), abs(arg("newPath"))) {
            case (.success(let a), .success(let b)): (from, to) = (a, b)
            case (.failure(let e), _), (_, .failure(let e)): return .failure(e)
            }
            do {
                try app.movePath(from, to: to, updateLinks: args["updateLinks"]?.bool ?? true)
            } catch {
                return failed(PluginManager.describe(error))
            }
            changed([from, to])
            return ok
        case "vault.trash":
            guard may("vault") else { return permission("vault") }
            switch abs(arg("path")) {
            case .failure(let e): return .failure(e)
            case .success(let url):
                guard Support.exists(url) else { return failed("no such file") }
                do {
                    try app.trashPath(url)
                } catch {
                    return failed(PluginManager.describe(error))
                }
                changed([url])
                return ok
            }

        // -- System --
        case "system.openUrl":
            app.openExternalURL(arg("url"))
            return ok
        case "system.revealInFinder":
            switch abs(arg("path")) {
            case .failure(let e): return .failure(e)
            case .success(let url):
                app.revealInFinder(url)
                return ok
            }
        case "system.readClipboard":
            guard may("clipboard") else { return permission("clipboard") }
            return .success(.string(app.readClipboard()))
        case "system.writeClipboard":
            guard may("clipboard") else { return permission("clipboard") }
            app.writeClipboard(arg("text"))
            return ok
        default:
            return failed("\(method) is not available in this version of Konijn")
        }
    }

    /// Files a plugin changed: the app refreshes what shows them, and
    /// watching plugins hear of it.
    func changed(_ urls: [URL]) {
        app?.pluginChangedFiles(urls)
        vaultChanged()
    }

    static func describe(_ error: any Error) -> String {
        if let e = error as? PluginAppError { return e.message }
        return error.localizedDescription
    }

    func isOpen(_ url: URL) -> Bool {
        guard let note = app?.editorState.note else { return false }
        return note.standardizedFileURL.path(percentEncoded: false) == url.standardizedFileURL.path(percentEncoded: false)
    }

    /// A note's text as Konijn sees it: the editor's for the open note.
    func readCurrent(_ url: URL) -> Result<String, PluginAPIError> {
        if isOpen(url), let app { return .success(app.editorText) }
        do {
            return .success(try Disk.readNote(url).text)
        } catch {
            return .failure(.failed(PluginManager.describe(error)))
        }
    }

    /// Replace a note's text; with `expect`, only if it still reads that.
    /// The open note takes the change in the editor (one undo step); others
    /// are written atomically, keeping their encoding and line endings.
    func writeNote(_ url: URL, _ text: String, expect: String?) -> Result<Bool, PluginAPIError> {
        guard let app else { return .failure(.failed("no window")) }
        let wrote: Bool
        if isOpen(url) {
            if let expect, expect != app.editorText { return .success(false) }
            wrote = app.replaceEditorText(text)
        } else {
            let file: NoteFile
            do {
                file = try Disk.readNote(url)
            } catch {
                return .failure(.failed(PluginManager.describe(error)))
            }
            if let expect, expect != file.text { return .success(false) }
            if file.text != text {
                // Writing back a file that isn't UTF-8 would corrupt it.
                guard !file.lossy else { return .failure(.failed("\(url.lastPathComponent) is not UTF-8 text")) }
                do {
                    try Disk.writeNote(url, text: text, format: file.format)
                } catch {
                    return .failure(.failed(PluginManager.describe(error)))
                }
            }
            wrote = true
        }
        if wrote { changed([url]) }
        return .success(wrote)
    }
}
