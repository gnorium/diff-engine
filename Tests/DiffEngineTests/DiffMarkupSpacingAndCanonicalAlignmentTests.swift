import Testing

@testable import DiffEngine

@Suite("Markup-aware spacing, rendered-token Unicode normalization, and canonical line alignment")
struct DiffMarkupSpacingAndCanonicalAlignmentTests {
  typealias RenderedLine = DiffEngine.RenderedLine
  typealias Token = DiffEngine.Token

  // MARK: - Markup-aware spacing classification

  @Test func elementAndAttributeNameChangesAreNotClassifiedAsSpacing() {
    // Single-line (reflow fast path): `<a bc="x"/>` vs `<ab c="x"/>`.
    let single = DiffEngine.lines(old: #"<a bc="x"/>"#, new: #"<ab c="x"/>"#, markup: true)
    #expect(single.count == 2)
    #expect(single.allSatisfy { !$0.hasNote(.spacing) })
    #expect(!DiffEngine.markupSpacingEqual(#"<a bc="x"/>"#, #"<ab c="x"/>"#))

    // Multi-line reflow path: line break inside tag plus shifted element/attribute boundary.
    let multiline = DiffEngine.lines(
      old: "<a\nbc=\"x\"/>",
      new: "<ab\nc=\"x\"/>",
      markup: true
    )
    #expect(multiline.allSatisfy { !$0.hasNote(.spacing) })

    // Pairwise path: second line has a real edit so reflow does not trigger.
    let pairwise = DiffEngine.lines(
      old: "<a bc=\"x\"/>\n<w>alpha</w>",
      new: "<ab c=\"x\"/>\n<w>beta</w>",
      markup: true
    )
    let removedTag = pairwise.first { $0.kind == .removed && $0.oldNumber == 1 }
    let insertedTag = pairwise.first { $0.kind == .inserted && $0.newNumber == 1 }
    #expect(removedTag?.hasNote(.spacing) == false)
    #expect(insertedTag?.hasNote(.spacing) == false)
  }

  @Test func attributeValueWhitespaceAndTokenStructureChangesAreNotSpacing() {
    let nonSpacingPairs: [(String, String)] = [
      (#"<w n="1 2"/>"#, #"<w n="1  2"/>"#),
      (#"<w n="a b"/>"#, #"<w n="ab"/>"#),
      ("a < b >", "a<b>"),
      ("& amp;", "&amp;"),
      ("<?pi a?>", "<?p ia?>"),
      ("<![CDATA[a b]]>", "<![CDATA[a  b]]>"),
      ("<!--a b-->", "<!--a  b-->"),
      (#"<a b="x"/>"#, #"<a b="x">"#),
      ("<w>a</w>b", "<w>ab</w>"),
    ]
    for (old, new) in nonSpacingPairs {
      #expect(!DiffEngine.markupSpacingEqual(old, new), "Expected non-spacing for \(old) vs \(new)")
      let lines = DiffEngine.lines(old: old, new: new, markup: true)
      #expect(lines.allSatisfy { !$0.hasNote(.spacing) }, "Unexpected .spacing for \(old) vs \(new)")
    }
  }

  @Test func genuineXMLWhitespaceOnlyChangesStillClassifyAsSpacing() {
    let spacingPairs: [(String, String)] = [
      (#"<w a="1" b="2"/>"#, #"<w  a = "1"   b = "2" />"#),
      ("<w>a b</w>", "<w>a  b</w>"),
      ("<w>a</w><w>b</w>", "<w>a</w>\n  <w>b</w>"),
      ("<w>hello</w>", "  <w >hello</w >"),
      (#"<w a="1" b="2">hi there</w>"#, "<w\n  a=\"1\"\n  b=\"2\">hi\n  there</w>"),
    ]
    for (old, new) in spacingPairs {
      #expect(DiffEngine.markupSpacingEqual(old, new), "Expected spacing for \(old) vs \(new)")
      let lines = DiffEngine.lines(old: old, new: new, markup: true)
      #expect(lines.allSatisfy { $0.hasNote(.spacing) }, "Missing .spacing for \(old) vs \(new)")
    }

    // Pairwise path retains `.spacing` for valid XML spacing changes alongside an unrelated edit.
    let pairwise = DiffEngine.lines(
      old: "<w>a b</w>\n<w>alpha</w>",
      new: "<w>a  b</w>\n<w>beta</w>",
      markup: true
    )
    let line1Old = pairwise.first { $0.kind == .removed && $0.oldNumber == 1 }
    let line1New = pairwise.first { $0.kind == .inserted && $0.newNumber == 1 }
    #expect(line1Old?.notes == [.spacing])
    #expect(line1New?.notes == [.spacing])
  }

  // MARK: - Contiguous same-style Unicode normalization across rendered-token boundaries

  @Test func combiningMarksSpanningIdenticallyStyledTokensClassifyAsLookalike() {
    // Unstyled split combining marks (U+0301 CCC=230 before U+0323 CCC=220).
    let oldUnstyled = [RenderedLine(tokens: [Token(text: "a\u{301}"), Token(text: "\u{323}")])]
    let newUnstyled = [RenderedLine(tokens: [Token(text: "a\u{323}\u{301}")])]
    #expect(DiffEngine.looksAlike(oldUnstyled[0].text, newUnstyled[0].text))
    let unstyledDiff = DiffEngine.lines(old: oldUnstyled, new: newUnstyled)
    #expect(unstyledDiff.count == 2)
    #expect(unstyledDiff[0].notes == [.lookalike])
    #expect(unstyledDiff[1].notes == [.lookalike])

    // Identically styled split tokens (including empty intervening token and breakKind change).
    let oldStyled = [
      RenderedLine(
        tokens: [
          Token(text: "a", style: ["italic"]),
          Token(text: "\u{301}", style: ["italic"]),
          Token(text: "", style: []),
          Token(text: "\u{323}", style: ["italic"]),
        ],
        opensBlock: true
      )
    ]
    let newStyled = [
      RenderedLine(
        tokens: [Token(text: "a\u{323}\u{301}", style: ["italic"])],
        opensBlock: false
      )
    ]
    let styledDiff = DiffEngine.lines(old: oldStyled, new: newStyled)
    #expect(styledDiff.count == 2)
    #expect(styledDiff[0].notes == [.breakKind, .lookalike])
    #expect(styledDiff[1].notes == [.breakKind, .lookalike])
  }

  @Test func combiningMarksAcrossDistinctStylesOrFormulasFlushNormalizationState() {
    // Distinct style boundary on combining mark must NOT be mislabeled as lookalike.
    let oldDiffStyle = [
      RenderedLine(tokens: [Token(text: "a\u{301}", style: ["italic"]), Token(text: "\u{323}", style: [])])
    ]
    let newDiffStyle = [
      RenderedLine(tokens: [Token(text: "a\u{323}\u{301}", style: ["italic"])])
    ]
    let diffStyle = DiffEngine.lines(old: oldDiffStyle, new: newDiffStyle)
    #expect(diffStyle.count == 2)
    #expect(diffStyle[0].notes.isEmpty)
    #expect(diffStyle[1].notes.isEmpty)

    // Formula boundary flushes normalization state.
    let oldFormula = [
      RenderedLine(tokens: [
        Token(text: "a\u{301}"),
        Token(kind: .formula, text: "x"),
        Token(text: "\u{323}"),
      ])
    ]
    let newFormula = [
      RenderedLine(tokens: [
        Token(text: "a\u{323}\u{301}"),
        Token(kind: .formula, text: "x"),
      ])
    ]
    let formulaDiff = DiffEngine.lines(old: oldFormula, new: newFormula)
    #expect(formulaDiff.allSatisfy { !$0.hasNote(.lookalike) })
  }

  // MARK: - Canonical-skeleton secondary line alignment

  @Test func insertionDoesNotStealAlignmentOfCanonicallyEquivalentLine() {
    let pairs = DiffEngine.pairs(["é"], ["inserted", "e\u{301}"], markup: false)
    #expect(pairs.count == 1)
    #expect(pairs[0].0 == 0 && pairs[0].1 == 1)

    let lines = DiffEngine.lines(old: "é", new: "inserted\ne\u{301}")
    #expect(lines.count == 3)

    let removed = lines.first { $0.kind == .removed }
    let insertedFirst = lines.first { $0.kind == .inserted && $0.newNumber == 1 }
    let insertedSecond = lines.first { $0.kind == .inserted && $0.newNumber == 2 }

    // Byte-exact edit script & segments preserved.
    #expect(removed?.content.utf8.elementsEqual("é".utf8) == true)
    #expect(removed?.segments == [.changed("é")])
    #expect(removed?.notes == [.lookalike])

    #expect(insertedFirst?.content == "inserted")
    #expect(insertedFirst?.segments == [.changed("inserted")])
    #expect(insertedFirst?.notes.isEmpty == true)

    #expect(insertedSecond?.content.utf8.elementsEqual("e\u{301}".utf8) == true)
    #expect(insertedSecond?.segments == [.changed("e\u{301}")])
    #expect(insertedSecond?.notes == [.lookalike])
  }

  @Test func canonicalSkeletonBreaksExactOverlapTiesWithoutOverridingStrongerExactOverlap() {
    // Tied exact token overlap ("alpha"): canonical skeleton breaks tie in favor of (0, 1).
    let tiedPlain = DiffEngine.pairs(["alpha é"], ["alpha beta", "alpha e\u{301}"], markup: false)
    #expect(tiedPlain.count == 1)
    #expect(tiedPlain[0].0 == 0 && tiedPlain[0].1 == 1)

    // Tied markup overlap (`<w>`, `</w>`): canonical skeleton pairs `<w>é</w>` with `<w>e\u{301}</w>`.
    let tiedMarkup = DiffEngine.pairs(
      ["<w>é</w>"],
      ["<w>inserted</w>", "<w>e\u{301}</w>"],
      markup: true
    )
    #expect(tiedMarkup.count == 1)
    #expect(tiedMarkup[0].0 == 0 && tiedMarkup[0].1 == 1)

    // Strictly greater exact token overlap still wins over secondary skeleton match.
    let exactWins = DiffEngine.pairs(["é"], ["é x", "e\u{301}"], markup: false)
    #expect(exactWins.count == 1)
    #expect(exactWins[0].0 == 0 && exactWins[0].1 == 0)

    // RenderedLine alignment preserves `.lookalike` after an inserted line.
    let rendered = DiffEngine.lines(
      old: [RenderedLine(tokens: [Token(text: "é")])],
      new: [
        RenderedLine(tokens: [Token(text: "inserted")]),
        RenderedLine(tokens: [Token(text: "e\u{301}")]),
      ]
    )
    let rem = rendered.first { $0.kind == .removed }
    let ins1 = rendered.first { $0.kind == .inserted && $0.newNumber == 1 }
    let ins2 = rendered.first { $0.kind == .inserted && $0.newNumber == 2 }
    #expect(rem?.notes == [.lookalike])
    #expect(ins1?.notes.isEmpty == true)
    #expect(ins2?.notes == [.lookalike])
  }
}
