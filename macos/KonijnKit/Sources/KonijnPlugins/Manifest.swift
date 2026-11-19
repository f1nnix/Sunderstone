// What a plugin is: its manifest, where it lives, whether it is on, and the
// settings it declared (src/plugins/host.rs:34-52, mod.rs:40-84,
// settings_page.rs).

public import Foundation

/// A plugin's `manifest.json`.
public struct Manifest: Sendable, Equatable {
    /// `[a-z0-9-]+`, also the plugin's folder name.
    public var id: String
    public var name: String
    public var version = ""
    public var description = ""
    public var author = ""
    public var authorURL = ""
    /// The entry file, `main.js` when nil.
    public var main: String?
    /// Of `vault`, `network`, `clipboard`, `reminders`, `calendar`.
    public var permissions: [String] = []
    /// The Konijn versions it works with (stored, not checked; `larch` or
    /// `safire` in manifests written under the app's older names).
    public var konijn: String?

    public init(id: String, name: String, version: String = "", description: String = "", author: String = "",
                authorURL: String = "", main: String? = nil, permissions: [String] = [], konijn: String? = nil) {
        self.id = id
        self.name = name
        self.version = version
        self.description = description
        self.author = author
        self.authorURL = authorURL
        self.main = main
        self.permissions = permissions
        self.konijn = konijn
    }

    /// A manifest from JSON text: `id` and `name` are required, the rest
    /// default; a field of the wrong type makes the manifest invalid (as
    /// serde reads it).
    public init?(json text: String) {
        guard let v = JSONValue.parse(text) else { return nil }
        self.init(json: v)
    }

    public init?(json v: JSONValue) {
        guard case .object(let o) = v, let id = o["id"]?.string, let name = o["name"]?.string else { return nil }
        func text(_ key: String) -> String?? {
            switch o[key] {
            case nil, .null?: return .some(nil)
            case .string(let s)?: return .some(s)
            default: return nil
            }
        }
        guard let version = text("version"), let description = text("description"), let author = text("author"),
              let authorURL = text("authorUrl"), let main = text("main"), let konijn = text("konijn"),
              let larch = text("larch"), let safire = text("safire")
        else { return nil }
        var permissions: [String] = []
        switch o["permissions"] {
        case nil, .null?: break
        case .array(let items)?:
            for item in items {
                guard let s = item.string else { return nil }
                permissions.append(s)
            }
        default: return nil
        }
        self.init(id: id, name: name, version: version ?? "", description: description ?? "", author: author ?? "",
                  authorURL: authorURL ?? "", main: main, permissions: permissions, konijn: konijn ?? larch ?? safire)
    }

    /// The manifest as the plugin sees it (`this.manifest`), in the order of
    /// the Rust struct's fields.
    public var json: JSONValue {
        [
            "id": .string(id), "name": .string(name), "version": .string(version), "description": .string(description),
            "author": .string(author), "authorUrl": .string(authorURL), "main": .string(main),
            "permissions": .strings(permissions), "konijn": .string(konijn),
        ]
    }

    public var mainFile: String { main ?? "main.js" }

    public func may(_ permission: String) -> Bool { permissions.contains(permission) }

    /// `[a-z0-9-]+`.
    public static func validID(_ id: String) -> Bool {
        !id.isEmpty && id.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-" }
    }
}

/// A plugin that ships inside Konijn (`JS/plugins/<id>/` in the bundle).
public struct BuiltinPlugin: Sendable {
    public var manifest: Manifest
    public var code: String

    public init(manifest: Manifest, code: String) {
        self.manifest = manifest
        self.code = code
    }

    /// The plugins in this module's bundle (Daily Notes), sorted by folder.
    public static let bundled: [BuiltinPlugin] = {
        guard let dir = PluginResources.url("plugins") else { return [] }
        let folders = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        return folders.sorted { $0.lastPathComponent < $1.lastPathComponent }.compactMap { folder in
            guard let text = try? String(contentsOf: folder.appending(path: "manifest.json"), encoding: .utf8),
                  let manifest = Manifest(json: text),
                  let code = try? String(contentsOf: folder.appending(path: manifest.mainFile), encoding: .utf8)
            else { return nil }
            return BuiltinPlugin(manifest: manifest, code: code)
        }
    }()
}

/// Files in the module's `JS` resource folder.
enum PluginResources {
    static func url(_ path: String) -> URL? {
        let url = Bundle.module.resourceURL?.appending(path: "JS").appending(path: path)
        return url.flatMap { FileManager.default.fileExists(atPath: $0.path(percentEncoded: false)) ? $0 : nil }
    }

    /// The `konijn` module and globals every plugin gets.
    static let prelude: String = {
        guard let url = url("prelude.js"), let text = try? String(contentsOf: url, encoding: .utf8) else { return "" }
        return text
    }()
}

/// Where a plugin is in its life.
public enum PluginStatus: Sendable, Equatable {
    case off
    case starting
    case running
    case failed(String)

    public var isActive: Bool { self == .running || self == .starting }
}

/// One plugin as Settings ▸ Plugins lists it.
public struct PluginEntry: Sendable {
    public var manifest: Manifest
    public var builtin: Bool
    /// `<vault>/.konijn/plugins/<id>`: its code (unless built in), settings and data.
    public var dir: URL
    public var enabled: Bool
    public var status: PluginStatus
    /// The settings the plugin declared (`this.settings(...)`), in order.
    public var schema: [(key: String, spec: JSONValue)] = []
    /// The saved values (`settings.json`).
    public var settings: JSONObject
    var codeStamp: Date?

    public var id: String { manifest.id }
    var codeURL: URL { dir.appending(path: manifest.mainFile) }

    /// The switch's description: the manifest's, then "Version 1.0.0 · built
    /// in · can read and change notes" (settings_page.rs:23-45).
    public var about: String {
        var parts: [String] = []
        if !manifest.description.isEmpty { parts.append(manifest.description) }
        var line: [String] = []
        if !manifest.version.isEmpty { line.append("Version \(manifest.version)") }
        if builtin {
            line.append("built in")
        } else if !manifest.author.isEmpty {
            line.append("by \(manifest.author)")
        }
        // Only what a permission grants now: `network`, `reminders` and
        // `calendar` are accepted, but no API uses them yet.
        let granted = manifest.permissions.filter(PluginEntry.grantingPermissions.contains)
        if !granted.isEmpty {
            line.append("can " + granted.map(PluginEntry.permissionText).joined(separator: ", "))
        }
        if !line.isEmpty { parts.append(line.joined(separator: " · ")) }
        return parts.joined(separator: "\n")
    }

    /// "Stopped: …" (shown in red) or "Starting…"; nil when there is nothing to say.
    public var statusText: String? {
        switch status {
        case .failed(let m): "Stopped: \(m)"
        case .starting: "Starting…"
        default: nil
        }
    }

    /// The permissions some API needs.
    public static let grantingPermissions: Set = ["vault", "clipboard"]

    public static func permissionText(_ p: String) -> String {
        switch p {
        case "vault": "read and change notes"
        case "network": "connect to the internet"
        case "clipboard": "use the clipboard"
        case "reminders": "see your Reminders lists"
        case "calendar": "see your Calendar events"
        default: p
        }
    }
}

/// One declared plugin setting, as Settings ▸ Plugins shows it
/// (settings_page.rs:80-146).
public struct PluginSetting: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        /// A switch.
        case toggle
        /// A number field (Rust's defaults: f64::MIN, f64::MAX, step 1).
        case number(min: Double, max: Double, step: Double)
        /// A dropdown of `(value, title)`.
        case choice([PluginChoice])
        /// A dropdown of "Vault root" and the vault's folders (`PluginManager.folderChoices`).
        case folder
        /// A text field (`note` too, which has no picker yet). Values are trimmed.
        case text
    }

    public var key: String
    public var title: String
    public var description: String?
    public var placeholder: String?
    public var kind: Kind
    /// The declared type (`text`, `note`, `switch`, …).
    public var type: String
    public var defaultValue: JSONValue

    init(key: String, spec: JSONValue) {
        self.key = key
        title = spec["title"]?.string ?? key
        description = spec["description"]?.string
        placeholder = spec["placeholder"]?.string
        type = spec["type"]?.string ?? "text"
        defaultValue = spec["default"] ?? .null
        switch type {
        case "switch": kind = .toggle
        case "number":
            kind = .number(min: spec["min"]?.double ?? -Double.greatestFiniteMagnitude,
                           max: spec["max"]?.double ?? Double.greatestFiniteMagnitude,
                           step: spec["step"]?.double ?? 1)
        case "choice":
            let options = spec["options"]?.array ?? []
            kind = .choice(options.map { o in
                let v = o["value"]?.string ?? ""
                return PluginChoice(value: v, title: o["title"]?.string ?? v)
            })
        case "folder": kind = .folder
        default: kind = .text
        }
    }
}

public struct PluginChoice: Sendable, Equatable {
    public var value: String
    public var title: String

    public init(value: String, title: String) {
        self.value = value
        self.title = title
    }
}
