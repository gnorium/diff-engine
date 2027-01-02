import Testing

@testable import DiffEngine

/// Regression tests for diff algorithm selection, reflow boundaries, checked work budget, and atomic formulas:
/// - Ordinary line and token comparisons compute exact minimal shortest edit
///   scripts via run-length LCS and iterative Myers / Hirschberg divide-and-conquer,
///   while `histogramEdits` remains separately available.
/// - Rendered reflow signatures flush at every block boundary and role
///   transition, encoding `(blockBoundaryIndex, opensBlock, role)`.
/// - Histogram work-budget span and scaling run in checked `Int64`,
///   saturating at `maxHistogramWorkBudget` so WASI32 never traps.
/// - Atomic `.formula` tokens are never split during refinement; when
///   differing in text or style, both complete formula spans are `.changed`.
@Suite("DiffEngine Algorithm, Reflow, and Formula Boundaries")
struct DiffAlgorithmReflowAndFormulaTests {

  // MARK: - Budgeted Myers Algorithm Selection & Count/Render Parity

  @Test func repeatedAlternatingLinesUseMinimalTwoEditScript() {
    let oldList = Array(repeating: ["A", "B"], count: 65).flatMap { $0 }
    let newList = Array(repeating: ["B", "A"], count: 65).flatMap { $0 }

    let script = DiffEngine.edits(
      old: oldList.map { Array($0.utf8) },
      new: newList.map { Array($0.utf8) })
    var scriptKept = 0
    var scriptDeleted = 0
    var scriptInserted = 0
    for step in script {
      switch step {
      case .keep: scriptKept += 1
      case .delete: scriptDeleted += 1
      case .insert: scriptInserted += 1
      }
    }
    #expect(scriptKept == 129)
    #expect(scriptDeleted == 1)
    #expect(scriptInserted == 1)

    let diffLines = DiffEngine.lines(
      old: oldList.joined(separator: "\n"),
      new: newList.joined(separator: "\n"))
    #expect(diffLines.count == 131)
    #expect(diffLines.filter { $0.kind == .unchanged }.count == scriptKept)
    #expect(diffLines.filter { $0.kind == .removed }.count == scriptDeleted)
    #expect(diffLines.filter { $0.kind == .inserted }.count == scriptInserted)
    #expect(diffLines.first?.kind == .removed)
    #expect(diffLines.first?.content == "A")
    #expect(diffLines.last?.kind == .inserted)
    #expect(diffLines.last?.content == "A")

    let oldMarkup = Array(repeating: ["<w>A</w>", "<w>B</w>"], count: 65).flatMap { $0 }
    let newMarkup = Array(repeating: ["<w>B</w>", "<w>A</w>"], count: 65).flatMap { $0 }
    let markupLines = DiffEngine.lines(
      old: oldMarkup.joined(separator: "\n"),
      new: newMarkup.joined(separator: "\n"),
      markup: true)
    #expect(markupLines.count == 131)
    #expect(markupLines.filter { $0.kind == .unchanged }.count == 129)
    #expect(markupLines.filter { $0.kind == .removed }.count == 1)
    #expect(markupLines.filter { $0.kind == .inserted }.count == 1)

    let oldRendered = oldList.map { DiffEngine.RenderedLine(tokens: [.init(text: $0)]) }
    let newRendered = newList.map { DiffEngine.RenderedLine(tokens: [.init(text: $0)]) }
    let renderedLines = DiffEngine.lines(old: oldRendered, new: newRendered)
    #expect(renderedLines.count == 131)
    #expect(renderedLines.filter { $0.kind == .unchanged }.count == 129)
    #expect(renderedLines.filter { $0.kind == .removed }.count == 1)
    #expect(renderedLines.filter { $0.kind == .inserted }.count == 1)
  }

  @Test func repeatedAlternatingTokensUseMinimalRefinement() {
    let oldList = Array(repeating: ["A", "B"], count: 65).flatMap { $0 }
    let newList = Array(repeating: ["B", "A"], count: 65).flatMap { $0 }
    let oldText = oldList.joined(separator: " ")
    let newText = newList.joined(separator: " ")
    let shared = Array(newList.dropLast()).joined(separator: " ")

    let pair = DiffEngine.refine(old: oldText, new: newText)
    #expect(pair.old == [.changed("A "), .unchanged(shared)])
    #expect(pair.new == [.unchanged(shared), .changed(" A")])
  }

  // MARK: - Block Boundaries & Role Transitions in Reflow Classification

  @Test func movingTextFromHeadingToBodyIsNotClassifiedAsSpacing() {
    let old = [
      DiffEngine.RenderedLine(tokens: [.init(text: "Alpha Beta")], opensBlock: true, role: "heading"),
      DiffEngine.RenderedLine(tokens: [.init(text: "Gamma")], opensBlock: true, role: ""),
    ]
    let new = [
      DiffEngine.RenderedLine(tokens: [.init(text: "Alpha")], opensBlock: true, role: "heading"),
      DiffEngine.RenderedLine(tokens: [.init(text: "Beta Gamma")], opensBlock: true, role: ""),
    ]

    #expect(!DiffEngine.RenderedLine.canReflow(old: old, new: new))

    let lines = DiffEngine.lines(old: old, new: new)
    #expect(lines.count == 4)
    for line in lines {
      #expect(!line.hasNote(.spacing))
      #expect(line.notes.isEmpty)
    }
    #expect(lines[0].segments == [.unchanged("Alpha"), .changed(" Beta")])
    #expect(lines[1].segments == [.unchanged("Gamma")])
    #expect(lines[2].segments == [.unchanged("Alpha")])
    #expect(lines[3].segments == [.changed("Beta "), .unchanged("Gamma")])
  }

  @Test func movingTextAcrossConsecutiveParagraphsOrRoleChangesIsNotSpacing() {
    let oldParagraphs = [
      DiffEngine.RenderedLine(tokens: [.init(text: "Alpha Beta")], opensBlock: true, role: ""),
      DiffEngine.RenderedLine(tokens: [.init(text: "Gamma")], opensBlock: true, role: ""),
    ]
    let newParagraphs = [
      DiffEngine.RenderedLine(tokens: [.init(text: "Alpha")], opensBlock: true, role: ""),
      DiffEngine.RenderedLine(tokens: [.init(text: "Beta Gamma")], opensBlock: true, role: ""),
    ]
    #expect(!DiffEngine.RenderedLine.canReflow(old: oldParagraphs, new: newParagraphs))
    let paragraphLines = DiffEngine.lines(old: oldParagraphs, new: newParagraphs)
    #expect(paragraphLines.allSatisfy { !$0.hasNote(.spacing) })

    let oldRoles = [
      DiffEngine.RenderedLine(tokens: [.init(text: "Alpha Beta")], opensBlock: false, role: "heading"),
      DiffEngine.RenderedLine(tokens: [.init(text: "Gamma")], opensBlock: false, role: ""),
    ]
    let newRoles = [
      DiffEngine.RenderedLine(tokens: [.init(text: "Alpha")], opensBlock: false, role: "heading"),
      DiffEngine.RenderedLine(tokens: [.init(text: "Beta Gamma")], opensBlock: false, role: ""),
    ]
    #expect(!DiffEngine.RenderedLine.canReflow(old: oldRoles, new: newRoles))
    let roleLines = DiffEngine.lines(old: oldRoles, new: newRoles)
    #expect(roleLines.allSatisfy { !$0.hasNote(.spacing) })
  }

  @Test func intraBlockContinuationRewrapRemainsSpacing() {
    let old = [
      DiffEngine.RenderedLine(tokens: [.init(text: "Alpha")], opensBlock: true, role: ""),
      DiffEngine.RenderedLine(tokens: [.init(text: "Beta Gamma")], opensBlock: false, role: ""),
    ]
    let new = [
      DiffEngine.RenderedLine(tokens: [.init(text: "Alpha Beta")], opensBlock: true, role: ""),
      DiffEngine.RenderedLine(tokens: [.init(text: "Gamma")], opensBlock: false, role: ""),
    ]

    #expect(DiffEngine.RenderedLine.canReflow(old: old, new: new))
    let lines = DiffEngine.lines(old: old, new: new)
    #expect(lines.count == 4)
    #expect(lines.allSatisfy { $0.notes == [.spacing] })
  }

  // MARK: - Checked Int64 Histogram Work Budget

  @Test func histogramWorkBudgetSaturatesInInt64WithoutOverflow() {
    #expect(DiffEngine.histogramWorkBudget(oldLen: 0, newLen: 0) == DiffEngine.minHistogramWorkBudget)
    #expect(DiffEngine.histogramWorkBudget(oldLen: -5, newLen: -10) == DiffEngine.minHistogramWorkBudget)
    #expect(DiffEngine.histogramWorkBudget(oldLen: 10, newLen: 10) == DiffEngine.minHistogramWorkBudget)
    #expect(DiffEngine.histogramWorkBudget(oldLen: 1_000, newLen: 1_000) == 128_000)

    // 33,554,432 * 64 = 2,147,483,648 (exceeds signed 32-bit Int.max on WASI32).
    #expect(
      DiffEngine.histogramWorkBudget(oldLen: 33_554_432, newLen: 0)
        == DiffEngine.maxHistogramWorkBudget)
    #expect(
      DiffEngine.histogramWorkBudget(oldLen: 16_777_216, newLen: 16_777_216)
        == DiffEngine.maxHistogramWorkBudget)

    // 64-bit multiplication and addition overflow boundaries.
    #expect(
      DiffEngine.histogramWorkBudget(oldLen: Int.max / 64 + 1, newLen: 0)
        == DiffEngine.maxHistogramWorkBudget)
    #expect(
      DiffEngine.histogramWorkBudget(oldLen: Int.max, newLen: Int.max)
        == DiffEngine.maxHistogramWorkBudget)
  }

  // MARK: - Atomic Formula Boundaries Through Refinement

  @Test func addingSecondMathMLIdentifierMarksBothWholeFormulasChanged() {
    let oldFormula = "<math><mi>x</mi></math>"
    let newFormula = "<math><mi>x</mi><mi>y</mi></math>"
    let old = [DiffEngine.RenderedLine(tokens: [.init(kind: .formula, text: oldFormula)])]
    let new = [DiffEngine.RenderedLine(tokens: [.init(kind: .formula, text: newFormula)])]

    let lines = DiffEngine.lines(old: old, new: new)
    #expect(lines.count == 2)
    #expect(lines[0].kind == .removed)
    #expect(lines[0].segments == [.changed(oldFormula)])
    #expect(lines[1].kind == .inserted)
    #expect(lines[1].segments == [.changed(newFormula)])
  }

  @Test func changedFormulaPreservesUnchangedContextAndMarksBothFormulasWhole() {
    let oldFormula = "<math><mi>x</mi></math>"
    let newFormula = "<math><mi>x</mi><mi>y</mi></math>"
    let old = [
      DiffEngine.RenderedLine(tokens: [
        .init(text: "so "),
        .init(kind: .formula, text: oldFormula),
        .init(text: " holds"),
      ])
    ]
    let new = [
      DiffEngine.RenderedLine(tokens: [
        .init(text: "so "),
        .init(kind: .formula, text: newFormula),
        .init(text: " holds"),
      ])
    ]

    let lines = DiffEngine.lines(old: old, new: new)
    #expect(lines.count == 2)
    #expect(lines[0].segments == [.unchanged("so "), .changed(oldFormula), .unchanged(" holds")])
    #expect(lines[1].segments == [.unchanged("so "), .changed(newFormula), .unchanged(" holds")])
  }

  @Test func unchangedFormulaRemainsUnchangedWhenAnotherFormulaChanges() {
    let kept = "<math><mi>a</mi></math>"
    let oldChanged = "<math><mi>x</mi></math>"
    let newChanged = "<math><mi>x</mi><mi>y</mi></math>"
    let old = [
      DiffEngine.RenderedLine(tokens: [
        .init(kind: .formula, text: kept),
        .init(text: " and "),
        .init(kind: .formula, text: oldChanged),
      ])
    ]
    let new = [
      DiffEngine.RenderedLine(tokens: [
        .init(kind: .formula, text: kept),
        .init(text: " and "),
        .init(kind: .formula, text: newChanged),
      ])
    ]

    let lines = DiffEngine.lines(old: old, new: new)
    #expect(lines.count == 2)
    #expect(lines[0].segments == [.unchanged(kept + " and "), .changed(oldChanged)])
    #expect(lines[1].segments == [.unchanged(kept + " and "), .changed(newChanged)])
  }

  @Test func formulaStyleKindAndWhitespaceChangesRemainAtomic() {
    let markup = "<math><mi>x</mi></math>"
    let styleLines = DiffEngine.lines(
      old: [DiffEngine.RenderedLine(tokens: [.init(kind: .formula, text: markup, style: [])])],
      new: [DiffEngine.RenderedLine(tokens: [.init(kind: .formula, text: markup, style: ["display"])])])
    #expect(styleLines.count == 2)
    #expect(styleLines[0].segments == [.changed(markup)])
    #expect(styleLines[1].segments == [.changed(markup)])

    let kindLines = DiffEngine.lines(
      old: [DiffEngine.RenderedLine(tokens: [.init(kind: .text, text: markup)])],
      new: [DiffEngine.RenderedLine(tokens: [.init(kind: .formula, text: markup)])])
    #expect(kindLines.count == 2)
    #expect(!kindLines[0].hasNote(.spacing))
    #expect(kindLines[0].segments == [.changed(markup)])
    #expect(kindLines[1].segments == [.changed(markup)])

    let spacedMarkup = "<math><mi>x</mi> </math>"
    let wsLines = DiffEngine.lines(
      old: [DiffEngine.RenderedLine(tokens: [.init(kind: .formula, text: markup)])],
      new: [DiffEngine.RenderedLine(tokens: [.init(kind: .formula, text: spacedMarkup)])])
    #expect(wsLines.count == 2)
    #expect(!wsLines[0].hasNote(.spacing))
    #expect(wsLines[0].segments == [.changed(markup)])
    #expect(wsLines[1].segments == [.changed(spacedMarkup)])
  }

  @Test func formulaAdjacentToTextWithoutSpacesAndOversizedFormulaStayAtomic() {
    let adjacentLines = DiffEngine.lines(
      old: [
        DiffEngine.RenderedLine(tokens: [
          .init(text: "so"),
          .init(kind: .formula, text: "x^2"),
          .init(text: "."),
        ])
      ],
      new: [
        DiffEngine.RenderedLine(tokens: [
          .init(text: "so"),
          .init(kind: .formula, text: "x^3"),
          .init(text: "."),
        ])
      ])
    #expect(adjacentLines.count == 2)
    #expect(adjacentLines[0].segments == [.unchanged("so"), .changed("x^2"), .unchanged(".")])
    #expect(adjacentLines[1].segments == [.unchanged("so"), .changed("x^3"), .unchanged(".")])

    let padding = String(repeating: "<mi>a</mi>", count: 900)
    let bigOld = "<math>" + padding + "</math>"
    let bigNew = "<math>" + padding + "<mi>y</mi></math>"
    #expect(bigOld.utf8.count + bigNew.utf8.count > DiffEngine.maxRefinementLineBytes)
    let bigLines = DiffEngine.lines(
      old: [DiffEngine.RenderedLine(tokens: [.init(kind: .formula, text: bigOld)])],
      new: [DiffEngine.RenderedLine(tokens: [.init(kind: .formula, text: bigNew)])])
    #expect(bigLines.count == 2)
    #expect(bigLines[0].segments == [.changed(bigOld)])
    #expect(bigLines[1].segments == [.changed(bigNew)])
  }
}
