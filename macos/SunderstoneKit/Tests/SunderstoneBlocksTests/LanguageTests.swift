// Every text of the interface is in the catalog, in every language, with the
// same places for names and numbers.

import Foundation
import Testing
@testable import SunderstoneBlocks

@Suite struct LanguageTests {
    private static let package = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private struct Catalog: Decodable {
        struct Unit: Decodable { var value: String }
        struct Variant: Decodable { var stringUnit: Unit }
        struct Variations: Decodable { var plural: [String: Variant] }
        struct Entry: Decodable {
            var stringUnit: Unit?
            var variations: Variations?
            var all: [String] { stringUnit.map { [$0.value] } ?? variations.map { $0.plural.values.map(\.stringUnit.value) } ?? [] }
        }
        struct Text: Decodable { var localizations: [String: Entry] }
        var strings: [String: Text]
    }

    private let catalog: Catalog

    init() throws { catalog = try JSONDecoder().decode(Catalog.self, from: Data(contentsOf: Self.package.appending(path: "Sources/SunderstoneBlocks/Localizable.xcstrings"))) }

    /// `%@` and `%lld` in order; `%2$@` says its own place.
    private func places(_ s: String) -> [String] {
        var out: [Int: String] = [:]
        for (i, m) in s.matches(of: /%(?:(\d+)\$)?(@|lld)/).enumerated() { out[m.1.flatMap { Int($0) } ?? i + 1] = String(m.2) }
        return out.sorted { $0.key < $1.key }.map(\.value)
    }

    @Test func everyTextIsInEveryLanguage() {
        #expect(catalog.strings.count > 280)
        for (key, text) in catalog.strings {
            for l in Language.allCases {
                let values = text.localizations[l.rawValue]?.all ?? []
                #expect(!values.isEmpty && values.allSatisfy { !$0.isEmpty }, "«\(key)» in \(l.name)")
                #expect(values.allSatisfy { places($0) == places(key) }, "The places of «\(key)» in \(l.name)")
                if ![.ru, .uk].contains(l) { #expect(values.allSatisfy { $0.firstMatch(of: /\p{Cyrillic}/) == nil }, "«\(key)» in \(l.name)") }
            }
        }
    }

    /// What the code asks for, with anything in the place of a name or a
    /// number.
    @Test func everyTextOfTheCodeIsInTheCatalog() throws {
        let known = Set(catalog.strings.keys.map { $0.replacing(/%(@|lld)/, with: "%") })
        var seen = 0
        for folder in [Self.package.appending(path: "Sources/SunderstoneBlocks"), Self.package.appending(path: "Sources/SunderstoneBlockEditor"), Self.package.deletingLastPathComponent().appending(path: "Sunderstone/App")] {
            for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) where file.pathExtension == "swift" {
                let code = try String(contentsOf: file, encoding: .utf8)
                for start in code.ranges(of: "tr(\"") {
                    guard start.lowerBound == code.startIndex || !code[code.index(before: start.lowerBound)].isLetter else { continue }
                    let key = Self.literal(code[start.upperBound...])
                    seen += 1
                    #expect(known.contains(key), "«\(key)» of \(file.lastPathComponent)")
                }
            }
        }
        #expect(seen > 280)
    }

    private static func literal(_ code: Substring) -> String {
        var out = "", i = code.startIndex
        while code[i] != "\"" {
            if code[i] == "\\" {
                i = code.index(after: i)
                if code[i] == "(" {
                    var depth = 0
                    repeat {
                        if code[i] == "(" { depth += 1 } else if code[i] == ")" { depth -= 1 }
                        i = code.index(after: i)
                    } while depth > 0
                    out += "%"
                    continue
                }
            }
            out.append(code[i])
            i = code.index(after: i)
        }
        return out
    }
}
