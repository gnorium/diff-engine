import Testing

@testable import DiffEngine

@Suite("Unicode boundaries, reflow and rendered content")
struct DiffUnicodeAndSpacingTests {
  typealias Line = DiffEngine.RenderedLine
  typealias Token = DiffEngine.Token

  @Test func segmentEqualityDistinguishesCanonicalSpellings() {
    #expect(DiffSegment.changed("é") != .changed("e\u{301}"))
    #expect(DiffSegment.unchanged("क़") != .unchanged("क\u{93C}"))
    #expect(DiffSegment.changed("कि") == .changed("कि"))
    #expect(DiffSegment.changed("कि") != .unchanged("कि"))
  }

  @Test func matrasAndConjunctsStayWithTheirWordBeforeDanda() {
    let pair = DiffEngine.refine(old: "शक्ति।राम॥", new: "शक्ती।राम॥")
    #expect(pair.old == [.changed("शक्ति"), .unchanged("।राम॥")])
    #expect(pair.new == [.changed("शक्ती"), .unchanged("।राम॥")])
    let tokens = DiffEngine.tokens("कि।क्षि॥কী")
    #expect(tokens.map { Array($0.utf8) } == ["कि", "।", "क्षि", "॥", "কী"].map { Array($0.utf8) })
    for cluster in ["कि", "क्षि", "क्‍षि", "কী", "👩🏽‍💻", "e\u{301}", "\r\n"] {
      #expect(cluster.count == 1)
      let bytes = Array(cluster.utf8)
      #expect(DiffEngine.nextGraphemeClusterEnd(in: bytes, from: 0) == bytes.count)
    }
  }

  @Test func tokenizerRejectsInvalidRangesAndNonScalarEncodings() {
    let bytes = Array("a😀b".utf8)
    for (start, end) in [(-1, 2), (0, 7), (3, 2), (2, 5), (1, 4), (0, Int.max)] {
      var slices: [DiffEngine.TokenSlice] = []
      let ok = DiffEngine.tokenizeSlices(in: bytes, from: start, to: end, maxTokens: 3, into: &slices)
      #expect(!ok)
      #expect(slices.isEmpty)
    }
    let invalid: [[UInt8]] = [
      [0xED, 0xA0, 0x80], [0xED, 0xBF, 0xBF], [0xF4, 0x90, 0x80, 0x80],
      [0xE0, 0x80, 0x80], [0xF0, 0x80, 0x80, 0x80], [0xF0, 0x9F], [0x80],
    ]
    for input in invalid {
      var slices: [DiffEngine.TokenSlice] = []
      let ok = DiffEngine.tokenizeSlices(
        in: input, from: 0, to: input.count, maxTokens: 3, into: &slices)
      #expect(!ok)
    }
    var slices: [DiffEngine.TokenSlice] = []
    let valid = DiffEngine.tokenizeSlices(in: bytes, from: 1, to: 5, maxTokens: 1, into: &slices)
    #expect(valid)
    #expect(slices.first?.start == 1)
    #expect(slices.first?.end == 5)
  }

  @Test func reflowKeepsShortWordsAndMarksOnlyChangedWhitespace() {
    let lines = DiffEngine.lines(old: "a b c", new: "a  b  c")
    #expect(lines.first?.segments == [
      .unchanged("a"), .changed(" "), .unchanged("b"), .changed(" "), .unchanged("c"),
    ])
    #expect(lines.last?.segments == [
      .unchanged("a"), .changed("  "), .unchanged("b"), .changed("  "), .unchanged("c"),
    ])
    let split = DiffEngine.lines(old: "किताब", new: "कि\nताब")
    #expect(split.map(\.segments) == [[.unchanged("किताब")], [.unchanged("कि")], [.unchanged("ताब")]])
    #expect(split.map(\.breakChanged) == [false, true, false])
  }

  @Test func reflowSeparatesAnExistingBreakFromIndentationAndKeepsCRBytes() {
    let lines = DiffEngine.lines(old: "a \r\n  b", new: "a\r\n b")
    #expect(lines.count == 4)
    #expect(lines.allSatisfy { !$0.breakChanged && $0.notes == [.spacing] })
    #expect(lines.map(\.segments) == [
      [.unchanged("a"), .changed(" "), .unchanged("\r")],
      [.changed("  "), .unchanged("b")],
      [.unchanged("a\r")],
      [.changed(" "), .unchanged("b")],
    ])
    let changed = DiffEngine.lines(old: "a\r\nb\r\n", new: "a\nb\n")
    #expect(changed.map(\.oldNumber) == [1, 2, nil, nil, 3])
    #expect(changed.map(\.newNumber) == [nil, nil, 1, 2, 3])
    #expect(changed.first?.segments == [.unchanged("a"), .changed("\r")])
    #expect(changed.map { $0.segments.flatMap { Array($0.text.utf8) } }
      == changed.map { Array($0.content.utf8) })
    let inline = DiffEngine.refine(old: "a\r\nb", new: "a\nb")
    #expect(inline.old == [.unchanged("a"), .changed("\r\n"), .unchanged("b")])
  }

  @Test func manyBlankLinesCountAgainstTheReflowByteBudget() {
    let count = DiffEngine.maxRefinementLineBytes + 1
    let old = String(repeating: "\n", count: count)
    let lines = DiffEngine.lines(old: old, new: " ")
    #expect(lines.count == count + 2)
    #expect(lines.last?.newNumber == 1)
    #expect(lines.compactMap(\.oldNumber).last == count + 1)
    #expect(lines.filter { $0.hasNote(.spacing) }.count == 2)
    #expect(!lines.contains { $0.breakChanged })
  }

  @Test func formulaDeletionSurvivesMatchingTextOnBothSides() {
    let first = Token(kind: .formula, text: "a+b")
    let last = Token(kind: .formula, text: "x²")
    let old = Line(tokens: [first, .init(kind: .formula, text: "Δ"), last])
    let new = Line(tokens: [first, last])
    let lines = DiffEngine.lines(old: [old], new: [new])
    #expect(lines.first?.segments == [.unchanged("a+b"), .changed("Δ"), .unchanged("x²")])
    #expect(lines.last?.segments == [.unchanged("a+bx²")])
    let removed = DiffEngine.lines(old: [new, old, new], new: [new, new])
    #expect(removed.map(\.oldNumber) == [1, 2, 3])
    #expect(removed.map(\.newNumber) == [1, nil, 2])
  }

  @Test func formulasStayAtomicWhenTextReflowsOrClustersCrossTokenEdges() {
    let formula = Token(kind: .formula, text: "x+y")
    let old = Line(tokens: [.init(text: "so"), formula])
    let new = Line(tokens: [.init(text: "so "), formula])
    let reflow = DiffEngine.lines(old: [old], new: [new])
    #expect(reflow.first?.segments == [.unchanged("sox+y")])
    #expect(reflow.last?.segments == [.unchanged("so"), .changed(" "), .unchanged("x+y")])
    let accent = DiffEngine.lines(
      old: [Line(tokens: [formula, .init(text: "\u{301}!")])],
      new: [Line(tokens: [formula, .init(text: "\u{300}!")])])
    #expect(accent.first?.segments == [.changed("x+y\u{301}"), .unchanged("!")])
    #expect(accent.last?.segments == [.changed("x+y\u{300}"), .unchanged("!")])
    let edit = DiffEngine.lines(
      old: [Line(tokens: [formula])],
      new: [Line(tokens: [.init(kind: .formula, text: "x + y")])])
    #expect(edit.allSatisfy { $0.notes.isEmpty })
    #expect(edit.first?.segments == [.changed("x+y")])
    #expect(edit.last?.segments == [.changed("x + y")])
  }

  @Test func repeatedOutlineLevelsCoalesceAndPrependStaysWithPoint() {
    let a = String(repeating: "1.", count: 20_000)
    let b = String(repeating: "2.", count: 20_000)
    let pair = DiffEngine.outline(old: a, new: b)
    #expect(pair.old == [.changed(String(a.dropLast())), .unchanged(".")])
    #expect(pair.new == [.changed(String(b.dropLast())), .unchanged(".")])
    let emptyLevels = DiffEngine.outline(old: ".1..", new: ".1.")
    #expect(emptyLevels.old == [.unchanged(".1."), .changed(".")])
    #expect(emptyLevels.new == [.unchanged(".1.")])
    let joined = DiffEngine.outline(old: "1\u{600}.2", new: "1\u{600}.3")
    #expect(joined.old == [.unchanged("1"), .changed("\u{600}.2")])
    #expect(joined.new == [.unchanged("1"), .changed("\u{600}.3")])
  }

  @Test func streamingWhitespaceMatchesClusterStripping() {
    let samples = [
      "", " ", "\u{600} ", "\u{600}", " \u{301}", "\u{301}", " \u{200D}", "\u{200D}",
      "\r\n\u{301}", "\u{A0}कि", "कि", "\tकि ", " \u{93F}", "\u{93F}", "e\u{301}", "é",
    ]
    for left in samples {
      for right in samples {
        let expected = DiffEngine.withoutSpaces(left) == DiffEngine.withoutSpaces(right)
        #expect(DiffEngine.withoutSpacesEqual(left, right) == expected)
      }
    }
  }

  @Test func streamingCanonicalOrderSpansChunksAndDecomposedTibetanVowels() {
    var prefix = String(repeating: "Ω", count: 1_023)
    prefix.append("\u{301}")
    var text = prefix
    text.append("\u{F73}")
    text.append(String(repeating: "क", count: 3_000))
    var equivalent = String(repeating: "Ω", count: 1_023)
    equivalent.append("\u{F71}\u{F72}\u{301}")
    equivalent.append(String(repeating: "क", count: 3_000))
    #expect(DiffEngine.looksAlike(text, equivalent))
    let scalars = text.unicodeScalars.map(\.value)
    #expect(DiffEngine.skeleton(text) == UnicodeTables.canonicalDecompose(scalars))
    equivalent.append("x")
    #expect(!DiffEngine.looksAlike(text, equivalent))
  }

  @Test func multiScriptUnicodePunctuationTokenizesIndependentlyWithExactReconstruction() {
    let cases: [(input: String, expected: [String])] = [
      ("甲\u{FF0C}乙", ["甲", "\u{FF0C}", "乙"]),
      ("甲\u{FF01}乙\u{FF1F}", ["甲", "\u{FF01}", "乙", "\u{FF1F}"]),
      ("س\u{060C}ص", ["س", "\u{060C}", "ص"]),
      ("س\u{061B}ص\u{061F}", ["س", "\u{061B}", "ص", "\u{061F}"]),
      ("א\u{05BE}ב", ["א", "\u{05BE}", "ב"]),
      ("\u{FF08}甲\u{FF0C}乙\u{FF09}", ["\u{FF08}", "甲", "\u{FF0C}", "乙", "\u{FF09}"]),
      // Combining marks attached to multi-script punctuation stay within one grapheme cluster.
      ("س\u{060C}\u{0301}ص", ["س", "\u{060C}\u{0301}", "ص"]),
      ("甲\u{FF01}\u{0301}乙", ["甲", "\u{FF01}\u{0301}", "乙"]),
      // Deliberate ASCII underscore remains part of word tokens.
      ("foo_bar\u{FF0C}baz_qux", ["foo_bar", "\u{FF0C}", "baz_qux"]),
    ]

    for sample in cases {
      let bytes = Array(sample.input.utf8)
      let tokens = DiffEngine.tokens(sample.input)
      #expect(tokens.map { Array($0.utf8) } == sample.expected.map { Array($0.utf8) })
      #expect(tokens.flatMap { Array($0.utf8) } == bytes)
      #expect(DiffEngine.tokenizeBytes(bytes).map { Array($0.utf8) } == sample.expected.map { Array($0.utf8) })

      var slices: [DiffEngine.TokenSlice] = []
      let ok = DiffEngine.tokenizeSlices(
        in: bytes, from: 0, to: bytes.count, maxTokens: sample.expected.count, into: &slices)
      #expect(ok)
      #expect(slices.map { Array(bytes[$0.start..<$0.end]) } == sample.expected.map { Array($0.utf8) })
    }

    // Localized changes do not merge adjacent words across multi-script punctuation.
    let cjk = DiffEngine.refine(old: "甲\u{FF0C}乙", new: "甲\u{FF0C}丙")
    #expect(cjk.old == [.unchanged("甲\u{FF0C}"), .changed("乙")])
    #expect(cjk.new == [.unchanged("甲\u{FF0C}"), .changed("丙")])

    let arabic = DiffEngine.refine(old: "س\u{060C}ص", new: "س\u{060C}ض")
    #expect(arabic.old == [.unchanged("س\u{060C}"), .changed("ص")])
    #expect(arabic.new == [.unchanged("س\u{060C}"), .changed("ض")])

    let hebrew = DiffEngine.refine(old: "א\u{05BE}ב", new: "א\u{05BE}ג")
    #expect(hebrew.old == [.unchanged("א\u{05BE}"), .changed("ב")])
    #expect(hebrew.new == [.unchanged("א\u{05BE}"), .changed("ג")])

    let punctSwap = DiffEngine.refine(old: "甲\u{FF01}乙", new: "甲\u{FF1F}乙")
    #expect(punctSwap.old == [.unchanged("甲"), .changed("\u{FF01}"), .unchanged("乙")])
    #expect(punctSwap.new == [.unchanged("甲"), .changed("\u{FF1F}"), .unchanged("乙")])

    // Underscore remains a word character so identifier edits stay whole.
    let underscore = DiffEngine.refine(old: "foo_bar", new: "foo_baz")
    #expect(underscore.old == [.changed("foo_bar")])
    #expect(underscore.new == [.changed("foo_baz")])

    // Pinned Unicode 16.0.0 punctuation table lookup checks.
    for scalar: UInt32 in [0x060C, 0x05BE, 0xFF0C, 0xFF01, 0xFF1F] {
      #expect(UnicodeTables.isPunctuation(scalar))
      if case .punctuation = DiffEngine.CharacterClass(scalar) {} else {
        Issue.record("Expected punctuation class for U+\(String(scalar, radix: 16))")
      }
    }
    if case .word = DiffEngine.CharacterClass(0x005F) {} else {
      Issue.record("Expected ASCII underscore to remain .word")
    }
    for letter: UInt32 in [0x7532, 0x0633, 0x05D0] {
      #expect(!UnicodeTables.isPunctuation(letter))
      if case .word = DiffEngine.CharacterClass(letter) {} else {
        Issue.record("Expected word class for U+\(String(letter, radix: 16))")
      }
    }
  }
}
