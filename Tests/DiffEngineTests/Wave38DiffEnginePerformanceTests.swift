import Testing

@testable import DiffEngine

@Suite("Wave 38 DiffEngine Performance")
struct Wave38DiffEnginePerformanceTests {

  private struct Pair: Equatable {
    let old: Int
    let new: Int
  }

  private func asPairs(_ raw: [(Int, Int)]) -> [Pair] {
    raw.map { Pair(old: $0.0, new: $0.1) }
  }

  /// Reference naive concatenation FNV-1a bag matching the original byte layout
  /// (`[0] + token`, `[1]/[2] + name + [0] + inner` for markup; raw token otherwise).
  private func naiveBag(_ text: String, markup: Bool) -> [UInt64] {
    var out: [UInt64] = []
    func fnv1a(_ bytes: [UInt8]) -> UInt64 {
      var hash: UInt64 = 0xcbf2_9ce4_8422_2325
      for byte in bytes {
        hash ^= UInt64(byte)
        hash = hash &* 0x0000_0100_0000_01B3
      }
      return hash
    }
    if markup {
      for token in DiffEngine.markupTokens(text) where !DiffEngine.isSpace(token) {
        out.append(fnv1a([0] + Array(token.utf8)))
        if let form = DiffEngine.tagForm(token) {
          let tagPrefix: [UInt8]
          switch form {
          case .start(let name): tagPrefix = [1] + name + [0]
          case .selfClosing(let name): tagPrefix = [2] + name + [0]
          }
          for inner in DiffEngine.tokens(token) where !DiffEngine.isSpace(inner) {
            let innerBytes = Array(inner.utf8)
            if innerBytes.count == 1 {
              let b = innerBytes[0]
              if b == 0x3C || b == 0x3E || b == 0x2F || b == 0x3D || b == 0x22 || b == 0x27 {
                continue
              }
            }
            out.append(fnv1a(tagPrefix + innerBytes))
          }
        }
      }
    } else {
      for token in DiffEngine.tokens(text) where !DiffEngine.isSpace(token) {
        out.append(fnv1a(Array(token.utf8)))
      }
    }
    out.sort()
    return out
  }

  // MARK: - Finding #5: Bounded alignment token-comparison work

  @Test func pairsAndLinesBoundTokenComparisonWorkAndFallBackPositionally() {
    let old = String(repeating: "a ", count: 100_000)
    let newLines = Array(repeating: "b", count: 100_000)
    let new = newLines.joined(separator: "\n")

    let clock = ContinuousClock()
    let pairsStart = clock.now
    let paired = DiffEngine.pairs([old], newLines, markup: false)
    let pairsElapsed = clock.now - pairsStart

    #expect(pairsElapsed < .seconds(1))
    #expect(asPairs(paired) == [Pair(old: 0, new: 0)])

    let linesStart = clock.now
    let diffLines = DiffEngine.lines(old: old, new: new)
    let linesElapsed = clock.now - linesStart

    #expect(linesElapsed < .seconds(1))
    #expect(diffLines.count == 100_001)
    #expect(diffLines[0].kind == .removed)
    #expect(diffLines[1].kind == .inserted)

    // Exceeding `alignableTokenWork` (while staying within `alignable` line pairs)
    // skips likeness DP and falls back to positional (0, 0) even when a later line matches.
    let overOld = [String(repeating: "a ", count: 5_000)]
    let overAdded = Array(repeating: "b", count: 900) + ["a"]
    #expect(asPairs(DiffEngine.pairs(overOld, overAdded, markup: false)) == [Pair(old: 0, new: 0)])

    // Just beneath `alignableTokenWork`, DP runs and anchors the matching trailing line.
    let underAdded = Array(repeating: "b", count: 700) + ["a"]
    #expect(
      asPairs(DiffEngine.pairs(overOld, underAdded, markup: false)) == [Pair(old: 0, new: 700)])
  }

  // MARK: - Finding #6: Streaming FNV-1a prefix continuation in markup bag

  @Test func markupBagStreamsPrefixHashFastAndBitIdentically() {
    let hugeTag =
      "<" + String(repeating: "a", count: 50_000) + " x=\""
      + String(repeating: "w ", count: 50_000) + "\"/>"

    let clock = ContinuousClock()
    let start = clock.now
    let diffLines = DiffEngine.lines(old: hugeTag, new: "b\nc", markup: true)
    let elapsed = clock.now - start

    #expect(elapsed < .seconds(1))
    #expect(diffLines.count == 3)
    #expect(diffLines[0].kind == .removed && diffLines[0].content == hugeTag)
    #expect(diffLines[1].kind == .inserted && diffLines[1].content == "b")
    #expect(diffLines[2].kind == .inserted && diffLines[2].content == "c")

    // Verify bit-for-bit FNV-1a identity against naive byte concatenation across
    // opening tags, self-closing tags with edited attributes, comments, CDATA,
    // processing instructions, UTF-8 text, and plain tokenization.
    let samples = [
      #"<w xml:id="w1" facs="#p1-wz1">hello</w>"#,
      #"<w xml:id="w1" facs="#p39-wz1">hello</w>"#,
      #"<zone xml:id="p39-wz107" type="word" points="342.89,386.52 373.89,385.63"/>"#,
      #"<zone xml:id="p39-wz107" type="word" points="342.91,386.52 373.89,385.63"/>"#,
      #"<p title="a>b" data-note='c<d'>café — naïve</p>"#,
      #"<!-- comment --><hi rend="italic">word</hi><![CDATA[x & y]]><?pi k="v"?>"#,
      #"<lb/> plain text 1603–5"#,
      #"<empty/>"#,
    ]
    for sample in samples {
      #expect(DiffEngine.bag(sample, markup: true) == naiveBag(sample, markup: true))
      #expect(DiffEngine.bag(sample, markup: false) == naiveBag(sample, markup: false))
    }
  }

  // MARK: - Preserved alignment accuracy within budget

  @Test func normalSizedPairsStillAlignInsertedAndReorderedLinesAccurately() {
    let plainRemoved = [
      "alpha beta gamma delta",
      "the quick brown fox jumps",
    ]
    let plainAdded = [
      "a brand new opening line",
      "alpha beta gamma epsilon",
      "the quick brown fox leaps",
    ]
    #expect(
      asPairs(DiffEngine.pairs(plainRemoved, plainAdded, markup: false))
        == [Pair(old: 0, new: 1), Pair(old: 1, new: 2)])

    let markupRemoved = [
      #"<zone xml:id="p39-wz107" type="word" points="342.89,386.52 373.89,385.63"/>"#,
      #"<zone xml:id="p39-wz108" type="word" points="377.62,390.07 402.45,389.35"/>"#,
    ]
    let markupAdded = [
      #"<zone xml:id="p39-wz106" type="word" points="310.00,386.00 340.00,386.00"/>"#,
      #"<zone xml:id="p39-wz107" type="word" points="342.91,386.52 373.89,385.63"/>"#,
      #"<zone xml:id="p39-wz108" type="word" points="377.62,390.07 402.48,389.35"/>"#,
    ]
    #expect(
      asPairs(DiffEngine.pairs(markupRemoved, markupAdded, markup: true))
        == [Pair(old: 0, new: 1), Pair(old: 1, new: 2)])
  }
}
