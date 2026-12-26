import Testing

@testable import DiffEngine

/// Wave 48 Track A (WP-48B, F08): Verifies pre-tokenization byte and token-count
/// budgets, source-backed zero-copy token interning, and coarse fallback before
/// large intermediate allocations.
@Suite("Wave 48 DiffEngine Token Budget")
struct Wave48DiffTokenBudgetTests {

  private func marked(_ segments: [DiffSegment]) -> String {
    segments.map { segment in
      switch segment {
      case .unchanged(let text): return text
      case .changed(let text): return "[\(text)]"
      }
    }.joined()
  }

  // MARK: - 1. F08 Primary Reproducer: Two Disjoint 1 MiB Punctuation-Heavy Lines

  @Test func twoDisjointOneMiBPunctuationLinesFallBackCoarselyAndFast() {
    let old = String(repeating: "!", count: 1_048_576)
    let new = String(repeating: "?", count: 1_048_576)

    let clock = ContinuousClock()

    let refineStart = clock.now
    let pair = DiffEngine.refine(old: old, new: new)
    let refineElapsed = clock.now - refineStart
    #expect(refineElapsed < .milliseconds(500))
    #expect(pair.old == [.changed(old)])
    #expect(pair.new == [.changed(new)])

    let linesStart = clock.now
    let diffLines = DiffEngine.lines(old: old, new: new)
    let linesElapsed = clock.now - linesStart
    #expect(linesElapsed < .milliseconds(500))
    #expect(diffLines.count == 2)
    #expect(diffLines[0].kind == .removed)
    #expect(diffLines[0].segments == [.changed(old)])
    #expect(diffLines[0].note == nil)
    #expect(diffLines[1].kind == .inserted)
    #expect(diffLines[1].segments == [.changed(new)])
    #expect(diffLines[1].note == nil)

    let markupStart = clock.now
    let markupLines = DiffEngine.lines(old: old, new: new, markup: true)
    let markupElapsed = clock.now - markupStart
    #expect(markupElapsed < .milliseconds(500))
    #expect(markupLines.count == 2)
    #expect(markupLines[0].segments == [.changed(old)])
    #expect(markupLines[1].segments == [.changed(new)])

    let runsStart = clock.now
    let runs = DiffEngine.runs(old: old, new: new)
    let runsElapsed = clock.now - runsStart
    #expect(runsElapsed < .milliseconds(500))
    #expect(runs.count == 2)
    if case .removed(let r) = runs[0], case .inserted(let ins) = runs[1] {
      #expect(r == old)
      #expect(ins == new)
    } else {
      Issue.record("expected coarse .removed + .inserted runs for oversized pair")
    }
  }

  // MARK: - 2. Byte Budget Boundary (maxRefinementLineBytes)

  @Test func byteBudgetRefinesAtCapAndFallsBackAboveCap() {
    // Under/at maxRefinementLineBytes (16,384) with few tokens -> refines at token granularity.
    let sharedWord = String(repeating: "a", count: 8_000)
    let oldAtCap = sharedWord + " old"
    let newAtCap = sharedWord + " new"
    #expect(oldAtCap.utf8.count + newAtCap.utf8.count <= DiffEngine.maxRefinementLineBytes)

    let refined = DiffEngine.refine(old: oldAtCap, new: newAtCap)
    #expect(refined.old == [.unchanged(sharedWord + " "), .changed("old")])
    #expect(refined.new == [.unchanged(sharedWord + " "), .changed("new")])

    // Strictly above maxRefinementLineBytes -> coarse whole-line fallback.
    let oversizedWord = String(repeating: "a", count: DiffEngine.maxRefinementLineBytes / 2 + 1)
    let oldOver = oversizedWord + " old"
    let newOver = oversizedWord + " new"
    #expect(oldOver.utf8.count + newOver.utf8.count > DiffEngine.maxRefinementLineBytes)

    let coarse = DiffEngine.refine(old: oldOver, new: newOver)
    #expect(coarse.old == [.changed(oldOver)])
    #expect(coarse.new == [.changed(newOver)])
  }

  // MARK: - 3. Token-Count Budget Boundary (maxRefinementTokensPerPair)

  @Test func tokenCountBudgetAbortsToCoarseBeforeInterning() {
    // Well below byte budget (5,000 bytes <= 16,384), but 5,000 punctuation tokens > 4,096.
    let old = String(repeating: "!", count: 2_500)
    let new = String(repeating: "?", count: 2_500)
    #expect(old.utf8.count + new.utf8.count <= DiffEngine.maxRefinementLineBytes)

    let coarse = DiffEngine.refine(old: old, new: new)
    #expect(coarse.old == [.changed(old)])
    #expect(coarse.new == [.changed(new)])

    // Below BOTH byte and token budgets (4,006 bytes, 4,002 tokens <= 4,096) -> granular diff.
    let prefix = String(repeating: "a ", count: 1_000)
    let granular = DiffEngine.refine(old: prefix + "old", new: prefix + "new")
    #expect(granular.old == [.unchanged(prefix), .changed("old")])
    #expect(granular.new == [.unchanged(prefix), .changed("new")])
  }

  // MARK: - 4. Multi-Line Oversized Punctuation Changes Bound pairs() & reflowed()

  @Test func multiLineOneMiBPunctuationChangeCompletesQuickly() {
    let old = String(repeating: "!", count: 1_048_576) + "\n" + String(repeating: ";", count: 1_048_576)
    let new = String(repeating: "?", count: 1_048_576) + "\n" + String(repeating: ":", count: 1_048_576)

    let clock = ContinuousClock()
    let start = clock.now
    let diffLines = DiffEngine.lines(old: old, new: new)
    let elapsed = clock.now - start

    #expect(elapsed < .seconds(1))
    #expect(diffLines.count == 4)
    #expect(diffLines[0].kind == .removed)
    #expect(diffLines[1].kind == .removed)
    #expect(diffLines[2].kind == .inserted)
    #expect(diffLines[3].kind == .inserted)
  }

  // MARK: - 5. Identical Oversized Lines & Normal Line Parity

  @Test func identicalOversizedLinesRemainUnchangedAndFast() {
    let huge = String(repeating: "!", count: 1_048_576)
    let clock = ContinuousClock()
    let start = clock.now
    let pair = DiffEngine.refine(old: huge, new: huge)
    let lines = DiffEngine.lines(old: huge, new: huge)
    let elapsed = clock.now - start

    #expect(elapsed < .milliseconds(500))
    #expect(pair.old == [.unchanged(huge)])
    #expect(pair.new == [.unchanged(huge)])
    #expect(lines.count == 1)
    #expect(lines[0].kind == .unchanged)
  }

  @Test func normalProseMarkupAndNotesRemainExact() {
    let prose = DiffEngine.refine(old: "Gold-tooled binding", new: "Gilt-tooled binding")
    #expect(marked(prose.old) == "[Gold]-tooled binding")
    #expect(marked(prose.new) == "[Gilt]-tooled binding")

    let xml = DiffEngine.refine(
      old: #"<w xml:id="w1" facs="#p1-wz1">alpha</w> <w xml:id="w2">gamma</w>"#,
      new: #"<w xml:id="w1" facs="#p39-wz1">alpha</w> <w xml:id="w3">beta</w> <w xml:id="w2">gamma</w>"#,
      markup: true)
    #expect(marked(xml.old) == #"<w xml:id="w1" facs="#[p1]-wz1">alpha</w> <w xml:id="w2">gamma</w>"#)
    #expect(
      marked(xml.new)
        == #"<w xml:id="w1" facs="#[p39]-wz1">alpha</w>[ <w xml:id="w3">beta</w>] <w xml:id="w2">gamma</w>"#
    )

    // Large identical ASCII prefix + lookalike non-ASCII suffix still detects `.lookalike` fast.
    let prefix = String(repeating: "x", count: 100_000)
    let lookalikeLines = DiffEngine.lines(old: prefix + "\u{2013}", new: prefix + "\u{2014}")
    #expect(lookalikeLines.count == 2)
    guard case .lookalike? = lookalikeLines[0].note else {
      Issue.record("expected .lookalike note on trailing dash change")
      return
    }

    // Large spacing-only change still detects `.spacing` fast without allocating full buffers.
    let spacingLines = DiffEngine.lines(old: prefix + "  a", new: prefix + " a")
    #expect(spacingLines.count == 2)
    guard case .spacing? = spacingLines[0].note else {
      Issue.record("expected .spacing note on trailing space change")
      return
    }
  }
}
