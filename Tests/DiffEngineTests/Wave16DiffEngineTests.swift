import Testing

@testable import DiffEngine

@Suite("Wave 16 DiffEngine Hardening")
struct Wave16DiffEngineTests {

  private func marked(_ segments: [DiffSegment]) -> String {
    segments.map { segment in
      switch segment {
      case .unchanged(let text): return text
      case .changed(let text): return "[\(text)]"
      }
    }.joined()
  }

  private func reconstruct(_ segments: [DiffSegment]) -> String {
    segments.map(\.text).joined()
  }

  // MARK: - DIFF-01: Bounded Markup Balancing

  @Test func balancedSlidesSkipsUnbalancedPathologicalTagRunsFast() {
    let old = String(repeating: "<a>", count: 2_000) + "x" + String(repeating: "</a>", count: 2_000)
    let new = String(repeating: "<a>", count: 4_000) + "x" + String(repeating: "</a>", count: 4_000)

    let clock = ContinuousClock()
    let start = clock.now
    let pair = DiffEngine.refine(old: old, new: new, markup: true)
    let elapsed = clock.now - start

    #expect(elapsed < .milliseconds(500))
    #expect(reconstruct(pair.old) == old)
    #expect(reconstruct(pair.new) == new)
  }

  @Test func balancedSlidesEnforcesSharedBudgetOnDeepZeroNetDepthMismatches() {
    // Zero net depth with ~600 minDepth candidate offsets that each scan deeply before mismatching `</b>`.
    let unit = String(repeating: "<a></a>", count: 600) + "<a></b>"
    let input: [(DiffEngine.Operation, String)] = [
      (.equal, unit),
      (.insert, unit),
      (.equal, unit),
    ]

    let clock = ContinuousClock()
    let start = clock.now
    let result = DiffEngine.balancedSlides(input)
    let elapsed = clock.now - start

    #expect(elapsed < .milliseconds(500))
    let reconstructed = result.map(\.1).joined()
    #expect(reconstructed == unit + unit + unit)
    // Original edit stays in place when budget aborts search without finding a balanced rotation.
    #expect(result.count == 3)
    #expect(result[1].0 == .insert)
    #expect(result[1].1 == unit)
  }

  @Test func balancedSlidesPreservesValidBalancedTagSlides() {
    let pair = DiffEngine.refine(
      old: "<w>a</w> <w>c</w>",
      new: "<w>a</w> <w>b</w> <w>c</w>",
      markup: true)
    #expect(marked(pair.old) == "<w>a</w> <w>c</w>")
    #expect(marked(pair.new) == "<w>a</w>[ <w>b</w>] <w>c</w>")

    // Direct cyclic slide where `minDepth < 0` requires shifting to offset 1 (` <w>b</w>`).
    let slid = DiffEngine.balancedSlides([
      (.equal, "<w>a</w> <w>"),
      (.insert, "b</w> <w>"),
      (.equal, "c</w>"),
    ])
    #expect(slid.count == 3)
    #expect(slid[0].0 == .equal && slid[0].1 == "<w>a</w>")
    #expect(slid[1].0 == .insert && slid[1].1 == " <w>b</w>")
    #expect(slid[2].0 == .equal && slid[2].1 == " <w>c</w>")
  }

  @Test func balancedHelperRespectsExplicitWorkBudget() {
    let kinds: [DiffEngine.TagKind] = [
      .start(Array("a".utf8)),
      .start(Array("b".utf8)),
      .end(Array("b".utf8)),
      .end(Array("a".utf8)),
    ]
    var enough = 4
    #expect(DiffEngine.balanced(kinds[...], budget: &enough))
    #expect(enough == 0)

    var short = 3
    #expect(!DiffEngine.balanced(kinds[...], budget: &short))
    #expect(short == 0)
  }

  // MARK: - DIFF-02: Pinned Unicode 16.0.0 UAX #29 Tables

  @Test func tokenizeBytesMatchesServerTokensAcrossUnicode16Clusters() {
    let samples = [
      // Combining Cyrillic Vzmet (U+A66F) on punctuation and inside words
      "!\u{A66F}",
      "a\u{A66F}b",
      "!\u{A66F}?\u{A66F}",
      // Devanagari Extended combining marks (U+A8E0..U+A8F1)
      "a\u{A8E0}b",
      "!\u{A8E0}\u{A8E1}",
      // Ethiopic combining marks (U+135D..U+135F)
      "\u{1200}\u{135D}\u{135F} \u{1201}\u{135E}",
      "!\u{135D}",
      // Keycap sequences
      "#\u{FE0F}\u{20E3}",
      "1\u{FE0F}\u{20E3} 2\u{FE0F}\u{20E3}",
      // ZWJ emoji sequences & skin tone modifiers
      "\u{1F469}\u{200D}\u{2764}\u{FE0F}\u{200D}\u{1F468}",
      "\u{1F468}\u{1F3FD}\u{200D}\u{1F4BB}",
      // Indic conjuncts (Devanagari, Bengali, Malayalam) + ZWNJ break
      "\u{0915}\u{094D}\u{0937}",
      "\u{0915}\u{094D}\u{0924}\u{093F}",
      "\u{0915}\u{094D}\u{200C}\u{0937}",
      "\u{0995}\u{09CD}\u{09B7}",
      "\u{0D15}\u{0D4D}\u{0D37}",
      // Hangul syllables (composed and Jamo L+V+T)
      "\u{AC00}\u{AC01}",
      "\u{1100}\u{1161}\u{11A8} \u{1100}\u{1161}",
      // Prepend + base (Arabic number sign U+0600)
      "\u{0600}123",
      // Regional indicator flag pairs & CRLF
      "\u{1F1FA}\u{1F1F8}\u{1F1EC}\u{1F1E7}\r\nnext",
    ]
    for sample in samples {
      #expect(
        DiffEngine.tokenizeBytes(Array(sample.utf8)) == DiffEngine.tokens(sample),
        "Mismatch on sample \(sample.unicodeScalars.map { String($0.value, radix: 16) })")
    }

    // Specifically verify `!\u{A66F}` stays a single punctuation grapheme cluster token.
    #expect(DiffEngine.tokenizeBytes(Array("!\u{A66F}".utf8)) == ["!\u{A66F}"])
    #expect(DiffEngine.tokenizeBytes(Array("a\u{A66F}b".utf8)) == ["a\u{A66F}b"])
    #expect(UnicodeTables.isGraphemeExtend(0xA66F))
    #expect(UnicodeTables.isGraphemeExtend(0xA8E0))
    #expect(UnicodeTables.isGraphemeExtend(0x135D))
    #expect(!UnicodeTables.isIndicConjunctExtend(0x200C))
    #expect(UnicodeTables.isIndicConjunctExtend(0x200D))
  }

  // MARK: - DIFF-03: Cross-Platform Canonical (NFD) Lookalike

  @Test func looksAlikeAndSkeletonHandleCanonicalEquivalenceAndMixedLookalikes() {
    // Precomposed vs decomposed Latin
    #expect(DiffEngine.looksAlike("\u{00E9}", "e\u{0301}"))
    #expect(DiffEngine.skeleton("\u{00E9}") == DiffEngine.skeleton("e\u{0301}"))

    // Mixed canonical equivalence + lookalike dash (previously broken even on SERVER)
    #expect(DiffEngine.looksAlike("\u{00E9}\u{2014}a", "e\u{0301}-a"))
    #expect(DiffEngine.skeleton("\u{00E9}\u{2014}a") == DiffEngine.skeleton("e\u{0301}-a"))

    // Canonical combining-mark reordering (CCC 230 acute vs CCC 220 dot below)
    #expect(DiffEngine.looksAlike("e\u{0301}\u{0323}", "e\u{0323}\u{0301}"))
    #expect(DiffEngine.skeleton("e\u{0301}\u{0323}") == DiffEngine.skeleton("e\u{0323}\u{0301}"))

    // Algorithmic Hangul LV and LVT canonical decomposition
    #expect(DiffEngine.looksAlike("\u{AC00}", "\u{1100}\u{1161}"))
    #expect(DiffEngine.skeleton("\u{AC00}") == DiffEngine.skeleton("\u{1100}\u{1161}"))
    #expect(DiffEngine.looksAlike("\u{AC01}", "\u{1100}\u{1161}\u{11A8}"))
    #expect(DiffEngine.skeleton("\u{AC01}") == DiffEngine.skeleton("\u{1100}\u{1161}\u{11A8}"))

    // Multi-level canonical decomposition (e.g. U+1EBF `ế` -> e + U+0302 + U+0301)
    #expect(DiffEngine.looksAlike("\u{1EBF}", "e\u{0302}\u{0301}"))
    #expect(DiffEngine.skeleton("\u{1EBF}") == [0x0065, 0x0302, 0x0301])

    // Identical bytes must return false
    #expect(!DiffEngine.looksAlike("\u{00E9}", "\u{00E9}"))
    #expect(!DiffEngine.looksAlike("e\u{0301}", "e\u{0301}"))
    #expect(!DiffEngine.looksAlike("plain", "plain"))

    // Compatibility-only decompositions (NFKD, NOT NFD) must NOT be treated as canonically equivalent
    #expect(!DiffEngine.looksAlike("\u{FB01}", "fi"))
    #expect(!DiffEngine.looksAlike("\u{00B2}", "2"))
    #expect(!DiffEngine.looksAlike("\u{017F}leepe", "sleepe"))

    // Long combining-mark run (>32 marks) exercises linear counting-sort path stably
    let acuteGrave = String(repeating: "\u{0301}\u{0300}", count: 10)  // 20 marks, all CCC 230
    let dotBelow = String(repeating: "\u{0323}", count: 20)            // 20 marks, all CCC 220
    #expect(DiffEngine.looksAlike("e" + acuteGrave + dotBelow, "e" + dotBelow + acuteGrave))
    // Stability check: relative order of equal-CCC marks (`\u{0301}` before `\u{0300}`) is preserved
    let graveAcute = String(repeating: "\u{0300}\u{0301}", count: 10)
    #expect(!DiffEngine.looksAlike("e" + acuteGrave + dotBelow, "e" + dotBelow + graveAcute))

    // Byte-exact diffing in `refine()` and `lines()` is completely preserved
    let refined = DiffEngine.refine(old: "caf\u{00E9}", new: "cafe\u{0301}")
    #expect(refined.old == [.changed("caf\u{00E9}")])
    #expect(refined.new == [.changed("cafe\u{0301}")])

    let diffLines = DiffEngine.lines(old: "\u{00E9}\u{2014}a", new: "e\u{0301}-a")
    #expect(diffLines.count == 2)
    guard case .lookalike? = diffLines[0].note else {
      Issue.record("expected .lookalike note for mixed canonical + dash spelling")
      return
    }
  }
}
