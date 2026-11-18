import Testing
@testable import KonijnDesign

@Test func concentricRadii() {
    #expect(RadiusToken.concentric(16, inset: 8) == 8)
    #expect(RadiusToken.concentric(6, inset: 8) == 0)
    // Crest's rule: concentric with the panel, at most half the row.
    #expect(RadiusToken.selection(panel: 26, inset: 8, rowHeight: 44) == 18)
    #expect(RadiusToken.selection(panel: 26, inset: 8, rowHeight: 28) == 14)
    #expect(RadiusToken.selection(panel: 18, inset: 8, rowHeight: 28) == 10)
}

@Test func spacingScaleIsIncreasing() {
    let scale = [Spacing.xxs, Spacing.xs, Spacing.s, Spacing.m, Spacing.l, Spacing.xl, Spacing.xxl, Spacing.section, Spacing.screen]
    #expect(scale == scale.sorted())
    #expect(Motion.reducedFade <= Motion.disclosure)
}
