import CoreText
import KonijnPlatform
import Testing
@testable import KonijnEditor

// Notes are set in the bundled Inter (issue #6): it registers, has the
// weights the editor asks for, italics for *emphasis*, and the letters of
// the languages notes are written in (on macOS and the iOS simulator).

@Test func notesAreSetInInterWithSemiBoldHeadings() {
    let style = EditorStyle()
    let body = style.bodyFont
    #expect(body.familyName == "Inter")
    #expect(body.pointSize == 15)
    #expect(style.calloutFont.familyName == "Inter")
    #expect(style.footnoteFont.familyName == "Inter")
    for level in 1...6 {
        let h = style.headingFont(level)
        #expect(h.familyName == "Inter")
        #expect(h.fontName != body.fontName, "level \(level) is SemiBold, not Regular")
    }
    #expect(style.headingFont(1).fontName == NoteFont.font(12, .semibold).fontName)
    #expect(NoteFont.font(12, .bold).fontName != NoteFont.font(12, .semibold).fontName)
    #expect(style.monoFont.familyName != "Inter", "code stays in SF Mono")
}

@Test func interHasItalicsAndBoldForEmphasis() {
    let body = EditorStyle().bodyFont
    let fm = NSFontManager.shared
    let italic = fm.convert(body, toHaveTrait: .italicFontMask)
    let bold = fm.convert(body, toHaveTrait: .boldFontMask)
    let both = fm.convert(bold, toHaveTrait: .italicFontMask)
    for f in [italic, bold, both] { #expect(f.familyName == "Inter") }
    #expect(fm.traits(of: italic).contains(.italicFontMask))
    #expect(fm.traits(of: bold).contains(.boldFontMask))
    #expect(fm.traits(of: both).contains([.boldFontMask, .italicFontMask]))
}

@Test func interCoversAccentedLatinAndCyrillic() {
    let covered = CTFontCopyCharacterSet(EditorStyle().bodyFont as CTFont) as CharacterSet
    let text = "Ångström, café, Łódź, Straße, naïve, Ærø, Şişli — Привет, ёжик, Їжак, Ўзбек"
    let missing = text.unicodeScalars.filter { !$0.properties.isWhitespace && !covered.contains($0) }
    #expect(missing.isEmpty, "not in Inter: \(String(String.UnicodeScalarView(missing)))")
}
