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

  private func scriptCountsAndDestination(
    _ script: [DiffEngine.Edit], old: [[UInt8]], new: [[UInt8]]
  ) -> (keeps: Int, changes: Int, destination: [[UInt8]]) {
    var keeps = 0
    var changes = 0
    var destination: [[UInt8]] = []
    destination.reserveCapacity(new.count)
    for step in script {
      switch step {
      case .keep(let o, _):
        keeps += 1
        destination.append(old[o])
      case .delete:
        changes += 1
      case .insert(let n):
        changes += 1
        destination.append(new[n])
      }
    }
    return (keeps, changes, destination)
  }

  @Test func largeRepetitiveOrderReversedInputsStayMinimalAndSymmetric() {
    let a: [UInt8] = [0x41]
    let b: [UInt8] = [0x42]
    let c: [UInt8] = [0x43]

    let x = Array(repeating: a, count: 6_000) + Array(repeating: b, count: 6_000)
    let y = Array(repeating: b, count: 6_000) + [a]

    let forward = DiffEngine.edits(old: x, new: y)
    #expect(valid(forward, x, y, keeps: 6_000))
    let forwardStats = scriptCountsAndDestination(forward, old: x, new: y)
    #expect(forwardStats.keeps == 6_000)
    #expect(forwardStats.changes == 6_001)
    #expect(forwardStats.destination == y)

    let reverse = DiffEngine.edits(old: y, new: x)
    #expect(valid(reverse, y, x, keeps: 6_000))
    let reverseStats = scriptCountsAndDestination(reverse, old: y, new: x)
    #expect(reverseStats.keeps == 6_000)
    #expect(reverseStats.changes == 6_001)
    #expect(reverseStats.destination == x)

    // Multi-block repeated runs where neither side is a subsequence of the other.
    let multiOld =
      Array(repeating: a, count: 2_000)
      + Array(repeating: b, count: 2_000)
      + Array(repeating: c, count: 2_000)
    let multiNew = Array(repeating: b, count: 2_000) + [c, a]
    let multiFwd = DiffEngine.edits(old: multiOld, new: multiNew)
    let multiRev = DiffEngine.edits(old: multiNew, new: multiOld)
    #expect(valid(multiFwd, multiOld, multiNew, keeps: 2_001))
    #expect(valid(multiRev, multiNew, multiOld, keeps: 2_001))
    #expect(scriptCountsAndDestination(multiFwd, old: multiOld, new: multiNew).changes == 4_000)
    #expect(scriptCountsAndDestination(multiRev, old: multiNew, new: multiOld).changes == 4_000)
  }

  @Test func splitRunsAcrossInterveningMismatchesMatchExactLCS() {
    // Classic split-run case: matching `a` across intervening `b`/`c` beats keeping whole runs.
    let a: [UInt8] = [0x41]
    let b: [UInt8] = [0x42]
    let c: [UInt8] = [0x43]
    let d: [UInt8] = [0x44]
    let scaledOld =
      Array(repeating: a, count: 80) + Array(repeating: b, count: 20)
      + Array(repeating: a, count: 80) + Array(repeating: c, count: 20)
      + Array(repeating: d, count: 20)
    let scaledNew =
      Array(repeating: d, count: 20) + Array(repeating: a, count: 40)
      + Array(repeating: c, count: 20) + Array(repeating: a, count: 100)
      + Array(repeating: b, count: 20)
    #expect(valid(DiffEngine.edits(old: scaledOld, new: scaledNew), scaledOld, scaledNew, keeps: 140))
    #expect(valid(DiffEngine.edits(old: scaledNew, new: scaledOld), scaledNew, scaledOld, keeps: 140))

    // Exhaustive verification of exact RLE DP against independent DP LCS on all 3-symbol sequences up to length 4.
    var seqs: [[Int]] = [[]]
    var level: [[Int]] = [[]]
    for _ in 0..<4 {
      level = level.flatMap { prefix in [0, 1, 2].map { prefix + [$0] } }
      seqs.append(contentsOf: level)
    }
    for lhs in seqs {
      for rhs in seqs {
        var removed = [Bool](repeating: false, count: lhs.count)
        var inserted = [Bool](repeating: false, count: rhs.count)
        let ok = DiffEngine.rleExactDiff(
          lhs, 0, lhs.count, rhs, 0, rhs.count, idCount: 3,
          removed: &removed, inserted: &inserted, requireCompression: false)
        #expect(ok)
        let keptL = lhs.indices.compactMap { removed[$0] ? nil : lhs[$0] }
        let keptR = rhs.indices.compactMap { inserted[$0] ? nil : rhs[$0] }
        #expect(keptL == keptR)
        let expected = longestCommonSubsequence(lhs.map { [UInt8($0)] }, rhs.map { [UInt8($0)] })
        #expect(keptL.count == expected)
      }
    }
  }

  @Test func nonRunCompressibleLargeAsymmetricInputsStayMinimalAndSymmetric() {
    let a: [UInt8] = [0x41]
    let b: [UInt8] = [0x42]
    let c: [UInt8] = [0x43]
    let d: [UInt8] = [0x44]

    // Alternating non-run-compressible blocks reversed across both directions.
    let oldAlt =
      Array(repeating: [a, b], count: 1_500).flatMap { $0 }
      + Array(repeating: [c, d], count: 1_500).flatMap { $0 }
    let newAlt = Array(repeating: [c, d], count: 1_500).flatMap { $0 } + [a, b]
    let altFwd = DiffEngine.edits(old: oldAlt, new: newAlt)
    let altRev = DiffEngine.edits(old: newAlt, new: oldAlt)
    #expect(valid(altFwd, oldAlt, newAlt, keeps: 3_000))
    #expect(valid(altRev, newAlt, oldAlt, keeps: 3_000))
    let altFwdStats = scriptCountsAndDestination(altFwd, old: oldAlt, new: newAlt)
    let altRevStats = scriptCountsAndDestination(altRev, old: newAlt, new: oldAlt)
    #expect(altFwdStats.changes == 3_002)
    #expect(altRevStats.changes == 3_002)
    #expect(altFwdStats.destination == newAlt)
    #expect(altRevStats.destination == oldAlt)

    // Asymmetric tall/thin non-subsequence exercising exact linear-space Hirschberg switchover in both orientations.
    let tall = Array(repeating: [a, b], count: 2_000).flatMap { $0 } + [c]
    let thin = [c, c, b, a, b, a, b, a]
    let tallToThin = DiffEngine.edits(old: tall, new: thin)
    let thinToTall = DiffEngine.edits(old: thin, new: tall)
    #expect(valid(tallToThin, tall, thin, keeps: 6))
    #expect(valid(thinToTall, thin, tall, keeps: 6))
    #expect(scriptCountsAndDestination(tallToThin, old: tall, new: thin).changes == 3_997)
    #expect(scriptCountsAndDestination(thinToTall, old: thin, new: tall).changes == 3_997)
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
