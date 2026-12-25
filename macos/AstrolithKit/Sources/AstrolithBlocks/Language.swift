// The languages of the interface. The texts are in Localizable.xcstrings by
// their Russian wording; what stands after a ` · ` there tells two meanings
// of one word apart.

public import Foundation
import os

public enum Language: String, CaseIterable, Sendable {
    case en, ru, uk, de, fr, nl

    /// What it calls itself.
    public var name: String {
        switch self {
        case .en: "English"
        case .ru: "Русский"
        case .uk: "Українська"
        case .de: "Deutsch"
        case .fr: "Français"
        case .nl: "Nederlands"
        }
    }

    private struct State {
        var language: Language
        var bundle: Bundle
        var locale: Locale
        var dates: [String: DateFormatter] = [:]

        init(_ l: Language) {
            language = l
            bundle = Bundle.module.path(forResource: l.rawValue, ofType: "lproj").flatMap(Bundle.init(path:)) ?? .module
            let region = Locale.current.region.map { "_" + $0.identifier } ?? ""
            locale = Locale.current.language.languageCode?.identifier == l.rawValue ? .current : Locale(identifier: l.rawValue + region)
        }
    }

    /// Bases are read off the main thread.
    private static let state = OSAllocatedUnfairLock(uncheckedState: State(.ru))

    /// The one the app speaks now.
    public static var now: Language {
        get { state.withLockUnchecked { $0.language } }
        set { state.withLockUnchecked { if $0.language != newValue { $0 = State(newValue) } } }
    }

    /// It, in the user's part of the world.
    public static var locale: Locale { state.withLockUnchecked { $0.locale } }

    fileprivate static var bundle: Bundle { state.withLockUnchecked { $0.bundle } }

    /// Writes dates with these parts (`dMMMyyyy`), in the language's order.
    public static func dates(_ parts: String) -> DateFormatter {
        state.withLockUnchecked { s in
            if let f = s.dates[parts] { return f }
            let f = DateFormatter()
            f.locale = s.locale
            f.setLocalizedDateFormatFromTemplate(parts)
            s.dates[parts] = f
            return f
        }
    }
}

/// The text in the language the app speaks now.
public func tr(_ text: String.LocalizationValue) -> String { String(localized: text, bundle: Language.bundle, locale: Language.locale) }

/// One whose wording is only known as the app runs: a theme's name.
public func tr(named text: String) -> String { tr(String.LocalizationValue(text)) }
