import Testing

@testable import DiffEngine

/// Regression tests for reflow region metadata and extended-grapheme-safe markup diff boundaries:
/// - Multi-note `DiffEngine.Line` and independent structural vs textual
///   reflow classification so changed figure regions, block boundaries, roles,
///   and token formatting are never concealed by adjacent whitespace reflow.
/// - Extended-grapheme-safe markup diff segment boundaries so combining
///   marks, variation selectors, and prepend characters adjacent to XML tags
///   never bisect an extended grapheme cluster of the source string.
@Suite("DiffEngine Reflow Region and Grapheme Boundaries")
struct DiffReflowRegionAndGraphemeTests {

  // MARK: - Helpers

  private func graphemeBoundaries(of string: String) -> Set<Int> {
    var offsets: Set<Int> = [0, string.utf8.count]
    var idx = string.startIndex
    var byteOffset = 0
    while idx < string.endIndex {
      let next = string.index(after: idx)
      byteOffset += string[idx..<next].utf8.count
      offsets.insert(byteOffset)
      idx = next
    }
    return offsets
  }

  private func verifyGraphemeSafeSegments(_ segments: [DiffSegment], in original: String) {
    let reconstructed = segments.map(\.text).joined()
    #expect(reconstructed.utf8.elementsEqual(original.utf8))

    let validBoundaries = graphemeBoundaries(of: original)
    var offset = 0
    for segment in segments {
      #expect(validBoundaries.contains(offset), "Segment start \(offset) bisects grapheme in \(original.debugDescription)")
      offset += segment.text.utf8.count
      #expect(validBoundaries.contains(offset), "Segment end \(offset) bisects grapheme in \(original.debugDescription)")
    }
  }

  // MARK: - Figure Region & Structural Metadata Preserved Across Reflow

  @Test func figureRegionChangeAdjacentToWhitespaceReflowPreservesRegionNote() {
    let old = [
      DiffEngine.RenderedLine(
        tokens: [.init(kind: .figure, text: "Device", style: ["region 1,1,2,2"])],
        opensBlock: true, role: "figure"),
      DiffEngine.RenderedLine(tokens: [.init(text: "a  b")], opensBlock: true, role: ""),
    ]
    let new = [
      DiffEngine.RenderedLine(
        tokens: [.init(kind: .figure, text: "Device", style: ["region 1,1,3,2"])],
        opensBlock: true, role: "figure"),
      DiffEngine.RenderedLine(tokens: [.init(text: "a b")], opensBlock: true, role: ""),
    ]

    let lines = DiffEngine.lines(old: old, new: new)
    #expect(lines.count == 4)
    #expect(lines[0].kind == .removed)
    #expect(lines[1].kind == .removed)
    #expect(lines[2].kind == .inserted)
    #expect(lines[3].kind == .inserted)

    // Figure lines preserve `.region` and are not misclassified as `.spacing`.
    #expect(lines[0].hasNote(.region))
    #expect(!lines[0].hasNote(.spacing))
    #expect(lines[0].notes == [.region])
    #expect(lines[2].hasNote(.region))
    #expect(!lines[2].hasNote(.spacing))
    #expect(lines[2].notes == [.region])

    // Adjacent text lines still report `.spacing` with exact changed spaces.
    #expect(lines[1].hasNote(.spacing))
    #expect(!lines[1].hasNote(.region))
    #expect(lines[1].segments == [.unchanged("a"), .changed("  "), .unchanged("b")])
    #expect(lines[3].hasNote(.spacing))
    #expect(!lines[3].hasNote(.region))
    #expect(lines[3].segments == [.unchanged("a"), .changed(" "), .unchanged("b")])
  }

  @Test func simultaneousFigureRegionAndTextSpacingOrLookalikeReportsAllNotes() {
    let oldSpacing = [
      DiffEngine.RenderedLine(
        tokens: [.init(kind: .figure, text: "Fig  1", style: ["region 1,1,2,2"])],
        opensBlock: true, role: "figure")
    ]
    let newSpacing = [
      DiffEngine.RenderedLine(
        tokens: [.init(kind: .figure, text: "Fig 1", style: ["region 1,1,3,2"])],
        opensBlock: true, role: "figure")
    ]
    let spacingLines = DiffEngine.lines(old: oldSpacing, new: newSpacing)
    #expect(spacingLines.count == 2)
    #expect(spacingLines[0].hasNote(.region))
    #expect(spacingLines[0].hasNote(.spacing))
    #expect(spacingLines[0].notes == [.region, .spacing])
    #expect(spacingLines[0].note == .region)
    #expect(spacingLines[1].notes == [.region, .spacing])

    // Simultaneous figure region + lookalike dash in caption.
    let oldLookalike = [
      DiffEngine.RenderedLine(
        tokens: [.init(kind: .figure, text: "Fig 1\u{2013}2", style: ["region 1,1,2,2"])],
        opensBlock: true, role: "figure")
    ]
    let newLookalike = [
      DiffEngine.RenderedLine(
        tokens: [.init(kind: .figure, text: "Fig 1\u{2014}2", style: ["region 1,1,3,2"])],
        opensBlock: true, role: "figure")
    ]
    let lookalikeLines = DiffEngine.lines(old: oldLookalike, new: newLookalike)
    #expect(lookalikeLines[0].hasNote(.region))
    #expect(lookalikeLines[0].hasNote(.lookalike))
    #expect(lookalikeLines[0].notes == [.region, .lookalike])

    // Simultaneous figure region + break-kind change.
    let oldBreak = [
      DiffEngine.RenderedLine(
        tokens: [.init(kind: .figure, text: "Device", style: ["region 1,1,2,2"])],
        opensBlock: true, role: "figure")
    ]
    let newBreak = [
      DiffEngine.RenderedLine(
        tokens: [.init(kind: .figure, text: "Device", style: ["region 1,1,3,2"])],
        opensBlock: false, role: "figure")
    ]
    let breakLines = DiffEngine.lines(old: oldBreak, new: newBreak)
    #expect(breakLines[0].hasNote(.region))
    #expect(breakLines[0].hasNote(.breakKind))
    #expect(breakLines[0].notes == [.region, .breakKind])
  }

  @Test func breakKindChangeAlongsideSpacingReflowReportsBothNotes() {
    let old = [DiffEngine.RenderedLine(tokens: [.init(text: "a  b")], opensBlock: true, role: "")]
    let new = [DiffEngine.RenderedLine(tokens: [.init(text: "a b")], opensBlock: false, role: "")]
    let lines = DiffEngine.lines(old: old, new: new)
    #expect(lines.count == 2)
    #expect(lines[0].hasNote(.breakKind))
    #expect(lines[0].hasNote(.spacing))
    #expect(lines[0].notes == [.breakKind, .spacing])
    #expect(lines[1].notes == [.breakKind, .spacing])
  }

  @Test func figureRegionChangeAdjacentToMultiLineWrapReflowStillPreservesRegion() {
    // Non-empty caption figure adjacent to 1-to-2 line wrap.
    let old = [
      DiffEngine.RenderedLine(
        tokens: [.init(kind: .figure, text: "Device", style: ["region 1,1,2,2"])],
        opensBlock: true, role: "figure"),
      DiffEngine.RenderedLine(tokens: [.init(text: "alpha beta gamma")], opensBlock: true, role: ""),
    ]
    let new = [
      DiffEngine.RenderedLine(
        tokens: [.init(kind: .figure, text: "Device", style: ["region 1,1,3,2"])],
        opensBlock: true, role: "figure"),
      DiffEngine.RenderedLine(tokens: [.init(text: "alpha beta")], opensBlock: true, role: ""),
      DiffEngine.RenderedLine(tokens: [.init(text: "gamma")], opensBlock: false, role: ""),
    ]
    let lines = DiffEngine.lines(old: old, new: new)
    let removedFig = lines.first { $0.kind == .removed && $0.content.hasFigure }
    let insertedFig = lines.first { $0.kind == .inserted && $0.content.hasFigure }
    #expect(removedFig?.hasNote(.region) == true)
    #expect(insertedFig?.hasNote(.region) == true)

    // Empty-caption figure adjacent to 1-to-2 line wrap still pairs figures and reports `.region`.
    let oldEmpty = [
      DiffEngine.RenderedLine(tokens: [.init(text: "alpha beta gamma")], opensBlock: true, role: ""),
      DiffEngine.RenderedLine(
        tokens: [.init(kind: .figure, text: "", style: ["region 1,1,2,2"])],
        opensBlock: true, role: "figure"),
    ]
    let newEmpty = [
      DiffEngine.RenderedLine(tokens: [.init(text: "alpha beta")], opensBlock: true, role: ""),
      DiffEngine.RenderedLine(tokens: [.init(text: "gamma")], opensBlock: false, role: ""),
      DiffEngine.RenderedLine(
        tokens: [.init(kind: .figure, text: "", style: ["region 1,1,3,2"])],
        opensBlock: true, role: "figure"),
    ]
    let emptyLines = DiffEngine.lines(old: oldEmpty, new: newEmpty)
    let removedEmptyFig = emptyLines.first { $0.kind == .removed && $0.content.hasFigure }
    let insertedEmptyFig = emptyLines.first { $0.kind == .inserted && $0.content.hasFigure }
    #expect(removedEmptyFig?.hasNote(.region) == true)
    #expect(insertedEmptyFig?.hasNote(.region) == true)
  }

  @Test func pureProseReflowAndUnchangedFigureCaptionSpacingRetainExpectedNotes() {
    // Pure 1-to-2 continuation reflow with identical role and style still classifies as `.spacing`.
    let oldWrap = [
      DiffEngine.RenderedLine(tokens: [.init(text: "To be or not to be", style: ["italic"])], opensBlock: true)
    ]
    let newWrap = [
      DiffEngine.RenderedLine(tokens: [.init(text: "To be or", style: ["italic"])], opensBlock: true),
      DiffEngine.RenderedLine(tokens: [.init(text: "not to be", style: ["italic"])], opensBlock: false),
    ]
    let wrapLines = DiffEngine.lines(old: oldWrap, new: newWrap)
    #expect(wrapLines.count == 3)
    for line in wrapLines {
      #expect(line.notes == [.spacing])
    }
    #expect(wrapLines[1].breakChanged == true)

    // Caption spacing edit with unchanged figure geometry reports `.spacing` only (no false `.region`).
    let oldCap = [
      DiffEngine.RenderedLine(
        tokens: [.init(kind: .figure, text: "Fig  1", style: ["region 1,1,2,2"])],
        opensBlock: true, role: "figure")
    ]
    let newCap = [
      DiffEngine.RenderedLine(
        tokens: [.init(kind: .figure, text: "Fig 1", style: ["region 1,1,2,2"])],
        opensBlock: true, role: "figure")
    ]
    let capLines = DiffEngine.lines(old: oldCap, new: newCap)
    #expect(capLines[0].hasNote(.spacing))
    #expect(!capLines[0].hasNote(.region))
    #expect(capLines[1].hasNote(.spacing))
    #expect(!capLines[1].hasNote(.region))
  }

  @Test func roleStyleOrSpaceWidthChangeDoesNotTakePureReflowFastPath() {
    // Role change paired with adjacent whitespace reflow must not collapse to a single reflow block.
    let oldRole = [
      DiffEngine.RenderedLine(tokens: [.init(text: "Enter")], opensBlock: true, role: "stage"),
      DiffEngine.RenderedLine(tokens: [.init(text: "a  b")], opensBlock: true, role: ""),
    ]
    let newRole = [
      DiffEngine.RenderedLine(tokens: [.init(text: "Enter")], opensBlock: true, role: "speaker"),
      DiffEngine.RenderedLine(tokens: [.init(text: "a b")], opensBlock: true, role: ""),
    ]
    let roleLines = DiffEngine.lines(old: oldRole, new: newRole)
    #expect(roleLines.count == 4)
    #expect(roleLines[0].notes.isEmpty)
    #expect(roleLines[2].notes.isEmpty)
    #expect(roleLines[1].notes == [.spacing])
    #expect(roleLines[3].notes == [.spacing])

    // Explicit `<space>` width style change alongside adjacent whitespace reflow is preserved.
    let oldSpaceWidth = [
      DiffEngine.RenderedLine(tokens: [.init(text: " ", style: ["space 2 em"]), .init(text: "a  b")])
    ]
    let newSpaceWidth = [
      DiffEngine.RenderedLine(tokens: [.init(text: " ", style: ["space 4 em"]), .init(text: "a b")])
    ]
    let spaceWidthLines = DiffEngine.lines(old: oldSpaceWidth, new: newSpaceWidth)
    #expect(spaceWidthLines.count == 2)
    #expect(spaceWidthLines[0].content.tokens[0].style == ["space 2 em"])
    #expect(spaceWidthLines[1].content.tokens[0].style == ["space 4 em"])
    #expect(spaceWidthLines[0].notes.isEmpty)
    #expect(spaceWidthLines[1].notes.isEmpty)
  }

  @Test func inlineStyleOrFigureCaptionBoundaryShiftAcrossBreakKindDoesNotReportBreakKind() {
    let oldStyleShift = [
      DiffEngine.RenderedLine(
        tokens: [.init(text: "hello ", style: ["italic"]), .init(text: "world")],
        opensBlock: true)
    ]
    let newStyleShift = [
      DiffEngine.RenderedLine(
        tokens: [.init(text: "h", style: ["italic"]), .init(text: "ello world")],
        opensBlock: false)
    ]
    let styleShiftLines = DiffEngine.lines(old: oldStyleShift, new: newStyleShift)
    #expect(styleShiftLines.count == 2)
    #expect(!styleShiftLines[0].hasNote(.breakKind))
    #expect(styleShiftLines[0].notes.isEmpty)
    #expect(styleShiftLines[1].notes.isEmpty)

    let oldFigureBoundary = [
      DiffEngine.RenderedLine(
        tokens: [
          .init(kind: .figure, text: "Fig", style: ["region 1,1,2,2"]),
          .init(text: " 1"),
        ],
        opensBlock: true, role: "figure")
    ]
    let newFigureBoundary = [
      DiffEngine.RenderedLine(
        tokens: [
          .init(kind: .figure, text: "Fig 1", style: ["region 1,1,2,2"]),
          .init(text: ""),
        ],
        opensBlock: false, role: "figure")
    ]
    let figureBoundaryLines = DiffEngine.lines(old: oldFigureBoundary, new: newFigureBoundary)
    #expect(figureBoundaryLines.count == 2)
    #expect(!figureBoundaryLines[0].hasNote(.breakKind))
    #expect(figureBoundaryLines[0].notes.isEmpty)

    // Matching inline style + lookalike dash + break-kind change reports both notes.
    let oldLookalikeBreak = [
      DiffEngine.RenderedLine(
        tokens: [.init(text: "1603\u{2013}5", style: ["italic"])],
        opensBlock: true)
    ]
    let newLookalikeBreak = [
      DiffEngine.RenderedLine(
        tokens: [.init(text: "1603\u{2014}5", style: ["italic"])],
        opensBlock: false)
    ]
    let lookalikeBreakLines = DiffEngine.lines(old: oldLookalikeBreak, new: newLookalikeBreak)
    #expect(lookalikeBreakLines.count == 2)
    #expect(lookalikeBreakLines[0].notes == [.breakKind, .lookalike])
    #expect(lookalikeBreakLines[1].notes == [.breakKind, .lookalike])
  }

  @Test func roleOrInlineStyleChangeAlongsideSpacingOrLookalikeSuppressesTextOnlyNotes() {
    let roleSpacingLines = DiffEngine.lines(
      old: [DiffEngine.RenderedLine(tokens: [.init(text: "a  b")], role: "stage")],
      new: [DiffEngine.RenderedLine(tokens: [.init(text: "a b")], role: "speaker")])
    #expect(roleSpacingLines.count == 2)
    #expect(roleSpacingLines[0].notes.isEmpty)
    #expect(roleSpacingLines[1].notes.isEmpty)

    let roleLookalikeLines = DiffEngine.lines(
      old: [DiffEngine.RenderedLine(tokens: [.init(text: "1603\u{2013}5")], role: "heading")],
      new: [DiffEngine.RenderedLine(tokens: [.init(text: "1603\u{2014}5")], role: "")])
    #expect(roleLookalikeLines.count == 2)
    #expect(roleLookalikeLines[0].notes.isEmpty)
    #expect(roleLookalikeLines[1].notes.isEmpty)

    let styleSpacingLines = DiffEngine.lines(
      old: [DiffEngine.RenderedLine(tokens: [.init(text: "a  b", style: ["italic"])])],
      new: [DiffEngine.RenderedLine(tokens: [.init(text: "a b")])])
    #expect(styleSpacingLines.count == 2)
    #expect(styleSpacingLines[0].notes.isEmpty)
    #expect(styleSpacingLines[1].notes.isEmpty)

    let styleLookalikeLines = DiffEngine.lines(
      old: [DiffEngine.RenderedLine(tokens: [.init(text: "1603\u{2013}5", style: ["italic"])])],
      new: [DiffEngine.RenderedLine(tokens: [.init(text: "1603\u{2014}5")])])
    #expect(styleLookalikeLines.count == 2)
    #expect(styleLookalikeLines[0].notes.isEmpty)
    #expect(styleLookalikeLines[1].notes.isEmpty)

    let styleBoundaryLookalikeLines = DiffEngine.lines(
      old: [DiffEngine.RenderedLine(tokens: [.init(text: "1603\u{2013}", style: ["italic"]), .init(text: "5")])],
      new: [DiffEngine.RenderedLine(tokens: [.init(text: "1603", style: ["italic"]), .init(text: "\u{2014}5")])])
    #expect(styleBoundaryLookalikeLines.count == 2)
    #expect(styleBoundaryLookalikeLines[0].notes.isEmpty)
    #expect(styleBoundaryLookalikeLines[1].notes.isEmpty)
  }

  @Test func styledWhitespaceBoundaryChangesAreNotMaskedAsPureReflow() {
    let oldTrailing = [
      DiffEngine.RenderedLine(tokens: [.init(text: "a ", style: ["underline"]), .init(text: "b")])
    ]
    let newTrailing = [
      DiffEngine.RenderedLine(tokens: [.init(text: "a", style: ["underline"]), .init(text: " b")])
    ]
    #expect(!DiffEngine.RenderedLine.canReflow(old: oldTrailing, new: newTrailing))
    let trailingLines = DiffEngine.lines(old: oldTrailing, new: newTrailing)
    #expect(trailingLines.count == 2)
    #expect(trailingLines[0].notes.isEmpty)

    // Styled trailing space shift paired with double-space change still suppresses `.spacing`.
    let oldTrailingDouble = [
      DiffEngine.RenderedLine(tokens: [.init(text: "a  ", style: ["underline"]), .init(text: "b")])
    ]
    #expect(!DiffEngine.RenderedLine.canReflow(old: oldTrailingDouble, new: newTrailing))
    let trailingDoubleLines = DiffEngine.lines(old: oldTrailingDouble, new: newTrailing)
    #expect(trailingDoubleLines.count == 2)
    #expect(trailingDoubleLines[0].notes.isEmpty)

    let oldLeading = [
      DiffEngine.RenderedLine(tokens: [.init(text: "a"), .init(text: " b", style: ["underline"])])
    ]
    let newLeading = [
      DiffEngine.RenderedLine(tokens: [.init(text: "a "), .init(text: "b", style: ["underline"])])
    ]
    #expect(!DiffEngine.RenderedLine.canReflow(old: oldLeading, new: newLeading))

    let oldContinuous = [
      DiffEngine.RenderedLine(tokens: [.init(text: "a b", style: ["underline"])])
    ]
    let newSplit = [
      DiffEngine.RenderedLine(tokens: [
        .init(text: "a", style: ["underline"]),
        .init(text: " "),
        .init(text: "b", style: ["underline"]),
      ])
    ]
    #expect(!DiffEngine.RenderedLine.canReflow(old: oldContinuous, new: newSplit))

    let newRemovedSpace = [
      DiffEngine.RenderedLine(tokens: [.init(text: "ab", style: ["underline"])])
    ]
    #expect(!DiffEngine.RenderedLine.canReflow(old: oldContinuous, new: newRemovedSpace))
    let removedSpaceLines = DiffEngine.lines(old: oldContinuous, new: newRemovedSpace)
    #expect(removedSpaceLines.count == 2)
    #expect(removedSpaceLines[0].notes.isEmpty)
  }

  // MARK: - Extended-Grapheme-Safe Markup Diff Presentation Boundaries

  @Test func markupRefineNeverSplitsCombiningMarkAfterOpeningTag() {
    let old = "<w>\u{0301}</w>"
    let new = "<w>\u{0302}</w>"

    let pair = DiffEngine.refine(old: old, new: new, markup: true)
    verifyGraphemeSafeSegments(pair.old, in: old)
    verifyGraphemeSafeSegments(pair.new, in: new)
    #expect(pair.old == [.unchanged("<w"), .changed(">\u{0301}"), .unchanged("</w>")])
    #expect(pair.new == [.unchanged("<w"), .changed(">\u{0302}"), .unchanged("</w>")])

    let diffLines = DiffEngine.lines(old: old, new: new, markup: true)
    #expect(diffLines.count == 2)
    verifyGraphemeSafeSegments(diffLines[0].segments, in: old)
    verifyGraphemeSafeSegments(diffLines[1].segments, in: new)
  }

  @Test func markupRefinePreservesGraphemeBoundariesAcrossTagsCommentsCDATAAndPrepend() {
    let cases: [(old: String, new: String)] = [
      // Combining mark deleted or inserted immediately after `>`.
      ("<w>\u{0301}</w>", "<w></w>"),
      ("<w>a</w>", "<w>\u{0301}a</w>"),
      // Stacked combining marks after `>`.
      ("<w>\u{0301}\u{0323}</w>", "<w>\u{0302}\u{0323}</w>"),
      // Combining mark after XML comment, CDATA, and processing instruction.
      ("<!--c-->\u{0301}x", "<!--c-->\u{0302}x"),
      ("<![CDATA[a]]>\u{0301}x", "<![CDATA[a]]>\u{0302}x"),
      ("<?pi?>\u{0301}x", "<?pi?>\u{0302}x"),
      // Variation selector following `>`.
      ("<w>\u{FE0F}</w>", "<w>\u{FE0E}</w>"),
      // Prepend character (Arabic number sign U+0600) immediately before `<`.
      ("\u{0600}<w>a</w>", "\u{0600}<hi>a</hi>"),
      // Combining mark after attribute quote inside intra-tag refinement.
      ("<w rend=\"\u{0301}\">x</w>", "<w rend=\"\u{0302}\">x</w>"),
      // Markup whitespace reflow containing combining mark after `>`.
      ("<w>\u{0301}</w>  <w>b</w>", "<w>\u{0301}</w> <w>b</w>"),
    ]

    for sample in cases {
      let pair = DiffEngine.refine(old: sample.old, new: sample.new, markup: true)
      verifyGraphemeSafeSegments(pair.old, in: sample.old)
      verifyGraphemeSafeSegments(pair.new, in: sample.new)

      let lines = DiffEngine.lines(old: sample.old, new: sample.new, markup: true)
      for line in lines {
        verifyGraphemeSafeSegments(line.segments, in: line.content)
      }
    }
  }

  @Test func runsNeverSplitExtendedGraphemeClusters() {
    let cases: [(old: String, new: String)] = [
      ("a\u{0301} b", "a\u{0302} b"),
      ("foo#\u{FE0F}\u{20E3}bar", "foo*\u{FE0F}\u{20E3}bar"),
      ("\u{1F469}\u{200D}\u{2764}\u{FE0F}\u{200D}\u{1F468} x", "\u{1F468}\u{200D}\u{2764}\u{FE0F}\u{200D}\u{1F468} x"),
      ("\u{0915}\u{094D}\u{0937} x", "\u{0915}\u{094D}\u{0924}\u{093F} x"),
    ]
    for sample in cases {
      let runs = DiffEngine.runs(old: sample.old, new: sample.new)
      var oldSegs: [DiffSegment] = []
      var newSegs: [DiffSegment] = []
      for run in runs {
        switch run {
        case .unchanged(let text):
          oldSegs.append(.unchanged(text))
          newSegs.append(.unchanged(text))
        case .removed(let text):
          oldSegs.append(.changed(text))
        case .inserted(let text):
          newSegs.append(.changed(text))
        }
      }
      verifyGraphemeSafeSegments(oldSegs, in: sample.old)
      verifyGraphemeSafeSegments(newSegs, in: sample.new)
    }
  }
}
