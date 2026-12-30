import Testing

@testable import DiffEngine

@Suite("Edit script and source line integrity")
struct DiffEditIntegrityTests {
  private func valid(
    _ script: [DiffEngine.Edit], _ old: [[UInt8]], _ new: [[UInt8]], keeps: Int
  ) -> Bool {
    var i = 0
    var j = 0
    var kept = 0
    var inserting = false
    for step in script {
      switch step {
      case .keep(let x, let y):
        guard i == x, j == y, i < old.count, j < new.count, old[i] == new[j] else {
          return false
        }
        i += 1
        j += 1
        kept += 1
        inserting = false
      case .delete(let x):
        guard !inserting, x == i, i < old.count else { return false }
        i += 1
      case .insert(let y):
        guard y == j, j < new.count else { return false }
        j += 1
        inserting = true
      }
    }
    return i == old.count && j == new.count && kept == keeps
  }

  private func longestCommonSubsequence(_ a: [[UInt8]], _ b: [[UInt8]]) -> Int {
    var row = [Int](repeating: 0, count: b.count + 1)
    for x in a {
      var previous = 0
      for j in b.indices {
        let above = row[j + 1]
        row[j + 1] = x == b[j] ? previous + 1 : max(above, row[j])
        previous = above
      }
    }
    return row[b.count]
  }

  @Test func shortScriptsMatchIndependentDistanceAndConsumeBothSides() {
    let alphabet: [[UInt8]] = [[], Array("é".utf8), Array("e\u{301}".utf8)]
    var inputs: [[[UInt8]]] = [[]]
    var level = inputs
    for _ in 0..<3 {
      level = level.flatMap { prefix in alphabet.map { prefix + [$0] } }
      inputs.append(contentsOf: level)
    }
    for old in inputs {
      for new in inputs {
        let script = DiffEngine.edits(old: old, new: new)
        #expect(valid(script, old, new, keeps: longestCommonSubsequence(old, new)))
      }
    }
  }

  @Test func deletionsAndInsertionsSurviveTrimmingAtEitherEndAndInTheMiddle() {
    let a = Array("किताब".utf8)
    let b = Array("👩🏽‍💻".utf8)
    let c = Array("e\u{301}".utf8)
    let full = [a, b, c]
    for short in [[], [a], [b, c], [a, c], full] {
      #expect(valid(DiffEngine.edits(old: full, new: short), full, short, keeps: short.count))
      #expect(valid(DiffEngine.edits(old: short, new: full), short, full, keeps: short.count))
      #expect(valid(DiffEngine.histogramEdits(old: full, new: short), full, short, keeps: short.count))
      #expect(valid(DiffEngine.histogramEdits(old: short, new: full), short, full, keeps: short.count))
    }
  }

  @Test func deletedLinesRemainInHunksWithSourceNumbersAndExactEndings() {
    let source = "first\r\nकि\r\n\nlast\n"
    let lines = DiffEngine.lines(old: source, new: "first\r\nlast\n")
    #expect(lines.map(\.oldNumber) == [1, 2, 3, 4, 5])
    #expect(lines.map(\.newNumber) == [1, nil, nil, 2, 3])
    #expect(lines.map(\.content).map { Array($0.utf8) } == [
      Array("first\r".utf8), Array("कि\r".utf8), [], Array("last".utf8), [],
    ])
    let minimal = DiffEngine.hunks(lines, context: Int.min)
    #expect(minimal.count == 1)
    #expect(minimal.first?.compactMap(\.oldNumber) == [2, 3])
    #expect(minimal.first?.first?.segments == [.changed("कि\r")])
    let expanded = DiffEngine.hunks(lines, context: 1)
    #expect(expanded.first?.compactMap(\.oldNumber) == [1, 2, 3, 4])
    #expect(expanded.first?.compactMap(\.newNumber) == [1, 2])
    #expect(DiffEngine.hunks(lines, context: Int.max).first?.count == 5)
    let deleted = DiffEngine.lines(old: source, new: "")
    #expect(deleted.compactMap(\.oldNumber) == [1, 2, 3, 4, 5])
    #expect(deleted.allSatisfy { $0.kind == .removed && $0.newNumber == nil })
    let added = DiffEngine.lines(old: "", new: source)
    #expect(added.compactMap(\.newNumber) == [1, 2, 3, 4, 5])
    #expect(added.allSatisfy { $0.kind == .inserted && $0.oldNumber == nil })
  }

  @Test func trailingLineFeedAndSingleLineRemovalAreObservable() {
    let trimmed = DiffEngine.lines(old: "word\n", new: "word")
    #expect(trimmed.map(\.oldNumber) == [1, 2])
    #expect(trimmed.map(\.newNumber) == [1, nil])
    #expect(trimmed.last?.segments == [.changed("")])
    #expect(DiffEngine.lines(old: "word", new: "").first?.segments == [.changed("word")])
    #expect(DiffEngine.lines(old: "", new: "").isEmpty)
    #expect(DiffEngine.hunks(DiffEngine.lines(old: "a\n", new: "a\n"), context: 1).isEmpty)
  }

  @Test func deletionsOnEitherSideOfTouchingContextMergeOnce() {
    let lines = DiffEngine.lines(old: "a\nx\nb\nc\ny\nd", new: "a\nb\nc\nd")
    #expect(DiffEngine.hunks(lines, context: 0).map { $0.compactMap(\.oldNumber) } == [[2], [5]])
    let joined = DiffEngine.hunks(lines, context: 1)
    #expect(joined.count == 1)
    #expect(joined.first?.compactMap(\.oldNumber) == [1, 2, 3, 4, 5, 6])
    #expect(joined.first?.compactMap(\.newNumber) == [1, 2, 3, 4])
  }

  @Test func tokenOnlyRemovalReconstructsRunsAndBothSegments() {
    let old = "a क्षि 👩🏽‍💻 b"
    let new = "a b"
    let pair = DiffEngine.refine(old: old, new: new)
    #expect(pair.old == [.unchanged("a "), .changed("क्षि 👩🏽‍💻 "), .unchanged("b")])
    #expect(pair.new == [.unchanged(new)])
    let runs = DiffEngine.runs(old: old, new: new)
    #expect(runs.count == 3)
    var before: [UInt8] = []
    var after: [UInt8] = []
    for run in runs {
      switch run {
      case .unchanged(let value):
        before.append(contentsOf: value.utf8)
        after.append(contentsOf: value.utf8)
      case .removed(let value): before.append(contentsOf: value.utf8)
      case .inserted(let value): after.append(contentsOf: value.utf8)
      }
    }
    #expect(before == Array(old.utf8))
    #expect(after == Array(new.utf8))
  }

  @Test func repeatedSubsequenceKeepsEveryShorterSideItemInEitherDirection() {
    let short = Array(repeating: [[UInt8(0)], [UInt8(1)]], count: 100).flatMap { $0 }
    let long = Array(repeating: [UInt8(1)], count: 4_000)
      + short + Array(repeating: [UInt8(0)], count: 4_000)
    #expect(valid(DiffEngine.edits(old: long, new: short), long, short, keeps: short.count))
    #expect(valid(DiffEngine.edits(old: short, new: long), short, long, keeps: short.count))
  }

  @Test func longRepetitiveMatchesAroundRareAnchorsStayInOrder() {
    let repeated = Array(repeating: [UInt8(0)], count: 8_000)
    let anchor = [UInt8(1)]
    let block = repeated + [anchor] + repeated + [anchor] + repeated
    let old = [[UInt8(2)]] + block + [[UInt8(3)]]
    let new = [[UInt8(4)]] + block + [[UInt8(5)]]
    #expect(valid(DiffEngine.histogramEdits(old: old, new: new), old, new, keeps: block.count))
    #expect(valid(DiffEngine.edits(old: old, new: new), old, new, keeps: block.count))
  }

  @Test func collidingLowHashBitsDoNotAlterByteIdentity() {
    // The low 14 bits of FNV-1a are identical for all of these distinct keys.
    var keys: [[UInt8]] = []
    for i in 0..<100_000 {
      let bytes = [UInt8(truncatingIfNeeded: i), UInt8(truncatingIfNeeded: i >> 8), UInt8(i >> 16)]
      var h: UInt64 = 0xcbf2_9ce4_8422_2325
      for byte in bytes { h = (h ^ UInt64(byte)) &* 0x0000_0100_0000_01B3 }
      if h & 0x3F00 == 0 {
        keys.append(bytes + [UInt8(truncatingIfNeeded: h)])
        if keys.count == 1_024 { break }
      }
    }
    #expect(keys.count == 1_024)
    let rotated = Array(keys.dropFirst()) + Array(keys.prefix(1))
    #expect(valid(DiffEngine.edits(old: keys, new: rotated), keys, rotated, keeps: keys.count - 1))
  }
}
