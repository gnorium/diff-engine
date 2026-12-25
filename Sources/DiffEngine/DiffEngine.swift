/// Differences between two texts, line by line, as a unified diff has them:
/// the lines both keep, and at each change the old lines then the new. The
/// standard algorithm, as jsdiff and git's word diff have it, with no
/// thresholds (user, 2026-10-11): Myers on lines; within a change, each
/// removed line paired with the added one most like it, in order (`pairs`),
/// the rest k-th with k-th; within a pair, Myers on its
/// tokens (words, white space runs, each punctuation mark), the tokens that
/// differ marked whole, and diff-match-patch's semantic cleanup folding the
/// short equalities between changes into them.
///
/// Source text is diffed as its lines of characters; rendered text as its
/// lines of runs, so a line that changed only its formatting is a changed
/// line. A changed line paired with the line it replaced is annotated when
/// what parts them is something a reader cannot see: spacing, look-alike
/// characters, a figure's region, the kind of break before it.
///
/// Everything is compared byte for byte, never by Unicode equivalence. A
/// precomposed é and an e followed by a combining accent are different
/// characters in a diplomatic transcription, and a diff that normalized them
/// would hide exactly the change a reader came to see. It also keeps the
/// engine free of the Unicode tables Embedded Swift does not carry, so the
/// same code runs on the server and in the browser.
///
/// Pure Swift, no dependencies: macOS, iOS, Linux and WebAssembly.
public enum DiffEngine {

  // MARK: - Edit script

  /// One step from the old sequence to the new one. Steps come in reading
  /// order, and at every change what goes out comes before what comes in.
  public enum Edit: Sendable {
    case keep(old: Int, new: Int)
    case delete(old: Int)
    case insert(new: Int)
  }

  /// The shortest edit script between two sequences of byte strings.
  /// Computes an exact minimal edit script via iterative linear-space Myers
  /// divide-and-conquer (falling back to bounded histogram partitioning only
  /// if a pathological input exceeds the Myers step budget).
  public static func edits(old: [[UInt8]], new: [[UInt8]]) -> [Edit] {
    computeEdits(old: old, new: new, useHistogram: false)
  }

  /// Heuristic histogram edit script favoring rare shared anchors, using
  /// O(N log N) patience LIS alignment of unique anchors, balanced midpoint
  /// tie-breaking, and a measurable work budget.
  static func histogramEdits(old: [[UInt8]], new: [[UInt8]]) -> [Edit] {
    computeEdits(old: old, new: new, useHistogram: true)
  }

  private static func computeEdits(old: [[UInt8]], new: [[UInt8]], useHistogram: Bool) -> [Edit] {
    var prefix = 0
    let minCount = min(old.count, new.count)
    while prefix < minCount && old[prefix] == new[prefix] {
      prefix += 1
    }
    var suffix = 0
    let maxSuffix = min(old.count - prefix, new.count - prefix)
    while suffix < maxSuffix && old[old.count - 1 - suffix] == new[new.count - 1 - suffix] {
      suffix += 1
    }
    let oldMidCount = old.count - prefix - suffix
    let newMidCount = new.count - prefix - suffix
    var script: [Edit] = []
    script.reserveCapacity(old.count + new.count - prefix - suffix)
    for i in 0..<prefix {
      script.append(.keep(old: i, new: i))
    }
    if oldMidCount == 0 {
      for j in 0..<newMidCount {
        script.append(.insert(new: prefix + j))
      }
    } else if newMidCount == 0 {
      for i in 0..<oldMidCount {
        script.append(.delete(old: prefix + i))
      }
    } else {
      // Intern middle byte strings into dense Int IDs via a flat open-addressed
      // hash table so the diff operates on integers instead of byte arrays.
      let total = oldMidCount + newMidCount
      var capacity = 8
      while capacity < total * 2 { capacity &*= 2 }
      let mask = capacity - 1
      var slots = [Int](repeating: -1, count: capacity)
      var unique: [[UInt8]] = []
      unique.reserveCapacity(total)
      func intern(_ bytes: [UInt8]) -> Int {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in bytes {
          hash ^= UInt64(byte)
          hash = hash &* 0x0000_0100_0000_01B3
        }
        var slot = Int(truncatingIfNeeded: hash) & mask
        while true {
          let existing = slots[slot]
          if existing < 0 {
            let id = unique.count
            unique.append(bytes)
            slots[slot] = id
            return id
          }
          if unique[existing] == bytes {
            return existing
          }
          slot = (slot + 1) & mask
        }
      }
      var oldIDs: [Int] = []
      oldIDs.reserveCapacity(oldMidCount)
      for i in 0..<oldMidCount { oldIDs.append(intern(old[prefix + i])) }
      var newIDs: [Int] = []
      newIDs.reserveCapacity(newMidCount)
      for j in 0..<newMidCount { newIDs.append(intern(new[prefix + j])) }

      var removed = [Bool](repeating: false, count: oldMidCount)
      var inserted = [Bool](repeating: false, count: newMidCount)
      if useHistogram {
        histogramDiff(
          oldIDs, 0, oldMidCount, newIDs, 0, newMidCount, idCount: unique.count,
          removed: &removed, inserted: &inserted)
      } else {
        // Elements absent from the opposite sequence cannot be kept in any edit
        // script; eliminating them preserves exact shortest-edit optimality while
        // collapsing disjoint-token runs before Myers runs.
        var oldFreq = [Int](repeating: 0, count: unique.count)
        var newFreq = [Int](repeating: 0, count: unique.count)
        for id in oldIDs { oldFreq[id] += 1 }
        for id in newIDs { newFreq[id] += 1 }

        var filteredOldIDs: [Int] = []
        var filteredOldPos: [Int] = []
        filteredOldIDs.reserveCapacity(oldMidCount)
        filteredOldPos.reserveCapacity(oldMidCount)
        for i in 0..<oldMidCount {
          let id = oldIDs[i]
          if newFreq[id] > 0 {
            filteredOldIDs.append(id)
            filteredOldPos.append(i)
          } else {
            removed[i] = true
          }
        }

        var filteredNewIDs: [Int] = []
        var filteredNewPos: [Int] = []
        filteredNewIDs.reserveCapacity(newMidCount)
        filteredNewPos.reserveCapacity(newMidCount)
        for j in 0..<newMidCount {
          let id = newIDs[j]
          if oldFreq[id] > 0 {
            filteredNewIDs.append(id)
            filteredNewPos.append(j)
          } else {
            inserted[j] = true
          }
        }

        if filteredOldIDs.isEmpty {
          for pos in filteredNewPos { inserted[pos] = true }
        } else if filteredNewIDs.isEmpty {
          for pos in filteredOldPos { removed[pos] = true }
        } else {
          var filteredRemoved = [Bool](repeating: false, count: filteredOldIDs.count)
          var filteredInserted = [Bool](repeating: false, count: filteredNewIDs.count)
          myersDiff(
            filteredOldIDs, filteredNewIDs, idCount: unique.count,
            removed: &filteredRemoved, inserted: &filteredInserted)
          for k in 0..<filteredOldIDs.count where filteredRemoved[k] {
            removed[filteredOldPos[k]] = true
          }
          for k in 0..<filteredNewIDs.count where filteredInserted[k] {
            inserted[filteredNewPos[k]] = true
          }
        }
      }
      var i = 0
      var j = 0
      while i < oldMidCount || j < newMidCount {
        if i < oldMidCount && removed[i] {
          script.append(.delete(old: prefix + i))
          i += 1
        } else if j < newMidCount && inserted[j] {
          script.append(.insert(new: prefix + j))
          j += 1
        } else if i < oldMidCount && j < newMidCount {
          script.append(.keep(old: prefix + i, new: prefix + j))
          i += 1
          j += 1
        } else {
          break
        }
      }
    }
    let oldSuffixStart = old.count - suffix
    let newSuffixStart = new.count - suffix
    for k in 0..<suffix {
      script.append(.keep(old: oldSuffixStart + k, new: newSuffixStart + k))
    }
    return script
  }

  // MARK: - Lines

  /// One line of a unified diff.
  public struct Line<Content: Sendable>: Sendable {
    public enum Kind: Sendable {
      case unchanged, removed, inserted
    }

    public let kind: Kind
    public let content: Content
    /// The line's text, split by what changed against the line it is paired
    /// with: all of it for a line with no pair, none of it for a kept line.
    public let segments: [DiffSegment]
    /// Where it stands in each text, from 1; nil on the side it is not in.
    public let oldNumber: Int?
    public let newNumber: Int?
    /// On a changed line paired with the one it replaced: what parts the two
    /// when a reader could not see it.
    public let note: Note?
    /// Whether the line break ending it changed: put in (an inserted line)
    /// or taken out (a removed one), where a change re-broke its lines.
    public var breakChanged = false

    public var isChange: Bool {
      switch kind {
      case .unchanged: return false
      case .removed, .inserted: return true
      }
    }
  }

  /// What parts a changed line from the line it replaced, when it is nothing
  /// a reader could see.
  public enum Note: Sendable {
    /// White space alone: double spaces are diplomatic evidence, and a
    /// rendering collapses them.
    case spacing
    /// Characters that look alike and are not the same: a precomposed letter
    /// and its decomposed spelling, one dash for another.
    case lookalike
    /// The same caption, a different region of the facsimile.
    case region
    /// The same line, after a line break where there was a paragraph break,
    /// or the other way round.
    case breakKind
  }

  /// Two source texts, line by line. `markup` for XML (TEI): within a
  /// line its tags are tokens whole, and a change that can slide is put
  /// where it is balanced XML (`refine`).
  public static func lines(old: String, new: String, markup: Bool = false) -> [Line<String>] {
    let a = splitLines(old)
    let b = splitLines(new)
    return unified(
      a, b, keys: (a.map { Array($0.utf8) }, b.map { Array($0.utf8) }), text: { $0 }, markup: markup
    ) { x, y in
      note(x, y)
    }
  }

  /// Two rendered texts, line by line.
  public static func lines(old: [RenderedLine], new: [RenderedLine]) -> [Line<RenderedLine>] {
    unified(old, new, keys: (old.map { $0.key }, new.map { $0.key }), text: { $0.text }) { x, y in
      if Array(x.text.utf8) == Array(y.text.utf8) {
        if x.opensBlock != y.opensBlock && x.bodyKey == y.bodyKey { return .breakKind }
        if x.hasFigure && y.hasFigure && x.figureGeometryKey != y.figureGeometryKey { return .region }
        return nil
      }
      return note(x.text, y.text)
    }
  }

  /// The lines of both texts in unified order, pairing each change's
  /// removed lines with its inserted ones (`pairs`), for the note and the
  /// tokens that changed; a line past the other side's count stands whole.
  static func unified<C: Sendable>(
    _ a: [C], _ b: [C], keys: ([[UInt8]], [[UInt8]]), text: (C) -> String, markup: Bool = false,
    note: (C, C) -> Note?
  ) -> [Line<C>] {
    var out: [Line<C>] = []
    var removed: [Int] = []
    var added: [Int] = []
    func flush() {
      if let block = reflowed() {
        out += block
        removed = []
        added = []
        return
      }
      var oldNotes = [Note?](repeating: nil, count: removed.count)
      var newNotes = [Note?](repeating: nil, count: added.count)
      var oldSegments = removed.map { [DiffSegment.changed(text(a[$0]))] }
      var newSegments = added.map { [DiffSegment.changed(text(b[$0]))] }
      for (k, l) in pairs(removed.map { text(a[$0]) }, added.map { text(b[$0]) }, markup: markup) {
        let n = note(a[removed[k]], b[added[l]])
        oldNotes[k] = n
        newNotes[l] = n
        let pair = refine(old: text(a[removed[k]]), new: text(b[added[l]]), markup: markup)
        oldSegments[k] = pair.old
        newSegments[l] = pair.new
      }
      for (k, i) in removed.enumerated() {
        out.append(
          Line(
            kind: .removed, content: a[i], segments: oldSegments[k], oldNumber: i + 1, newNumber: nil,
            note: oldNotes[k]))
      }
      for (k, j) in added.enumerated() {
        out.append(
          Line(
            kind: .inserted, content: b[j], segments: newSegments[k], oldNumber: nil, newNumber: j + 1,
            note: newNotes[k]))
      }
      removed = []
      added = []
    }
    /// A change that re-broke its lines—one line now several, or the same
    /// text indented anew, its text alike but for white space—compared as
    /// one block, so only the white space and line breaks it put in or took
    /// out are marked. Nil for any other change, whose lines are paired one
    /// by one.
    func reflowed() -> [Line<C>]? {
      guard !removed.isEmpty, !added.isEmpty else { return nil }
      let before = join(removed.map { text(a[$0]) }, separator: "\n")
      let after = join(added.map { text(b[$0]) }, separator: "\n")
      // The same text, changed only in how it is set (its style, a
      // figure's region, the kind of break): the pairs say how.
      guard Array(before.utf8) != Array(after.utf8) else { return nil }
      guard withoutSpaces(before) == withoutSpaces(after) else { return nil }
      let pair = refine(old: before, new: after, markup: markup)
      let oldLines = Self.split(pair.old)
      let newLines = Self.split(pair.new)
      guard oldLines.count == removed.count, newLines.count == added.count else { return nil }
      var block: [Line<C>] = []
      for (k, i) in removed.enumerated() {
        var line = Line(
          kind: .removed, content: a[i], segments: oldLines[k].segments, oldNumber: i + 1, newNumber: nil,
          note: .spacing)
        line.breakChanged = oldLines[k].breakChanged
        block.append(line)
      }
      for (k, j) in added.enumerated() {
        var line = Line(
          kind: .inserted, content: b[j], segments: newLines[k].segments, oldNumber: nil, newNumber: j + 1,
          note: .spacing)
        line.breakChanged = newLines[k].breakChanged
        block.append(line)
      }
      return block
    }
    for edit in histogramEdits(old: keys.0, new: keys.1) {
      switch edit {
      case .keep(let i, let j):
        flush()
        out.append(
          Line(
            kind: .unchanged, content: a[i], segments: [.unchanged(text(a[i]))], oldNumber: i + 1,
            newNumber: j + 1, note: nil))
      case .delete(let i):
        if !added.isEmpty { flush() }
        removed.append(i)
      case .insert(let j):
        added.append(j)
      }
    }
    flush()
    return out
  }

  /// Which removed line of a change is paired with which added one, in
  /// order (user, 2026-10-14): each line with the one most like it, as
  /// GitHub's and Xcode's word diffs pair them, so a line put in before a
  /// changed one never takes its partner. The order-keeping alignment of
  /// the two runs that shares the most tokens (a line's likeness to another
  /// is the Dice coefficient of their tokens, white space aside); the lines
  /// it leaves between two pairs then paired k-th with k-th, as before, so
  /// two lines sharing no token—one dash for another—still pair. A change
  /// too large to align (over `alignable` pairs of lines) is paired k-th
  /// with k-th throughout.
  static func pairs(_ removed: [String], _ added: [String], markup: Bool) -> [(Int, Int)] {
    guard !removed.isEmpty, !added.isEmpty else { return [] }
    var anchors: [(Int, Int)] = []
    if removed.count <= alignable / added.count, removed.count > 1 || added.count > 1 {
      let oldBags = removed.map { bag($0, markup: markup) }
      let newBags = added.map { bag($0, markup: markup) }
      let width = added.count + 1
      var score = [Double](repeating: 0, count: (removed.count + 1) * width)
      var like = [Double](repeating: 0, count: removed.count * added.count)
      for i in 0..<removed.count {
        for j in 0..<added.count {
          like[i * added.count + j] = likeness(oldBags[i], newBags[j])
        }
      }
      for i in 1...removed.count {
        for j in 1...added.count {
          var best = max(score[(i - 1) * width + j], score[i * width + j - 1])
          let together = like[(i - 1) * added.count + j - 1]
          if together > 0 { best = max(best, score[(i - 1) * width + j - 1] + together) }
          score[i * width + j] = best
        }
      }
      var i = removed.count
      var j = added.count
      while i > 0 && j > 0 {
        let together = like[(i - 1) * added.count + j - 1]
        if together > 0 && score[i * width + j] == score[(i - 1) * width + j - 1] + together {
          anchors.append((i - 1, j - 1))
          i -= 1
          j -= 1
        } else if score[i * width + j] == score[(i - 1) * width + j] {
          i -= 1
        } else {
          j -= 1
        }
      }
      anchors.reverse()
    }
    // Between the anchors (and before the first, after the last), the
    // lines left paired in order.
    var out: [(Int, Int)] = []
    var from = (0, 0)
    for anchor in anchors + [(removed.count, added.count)] {
      let count = min(anchor.0 - from.0, anchor.1 - from.1)
      for k in 0..<max(0, count) { out.append((from.0 + k, from.1 + k)) }
      if anchor.0 < removed.count { out.append(anchor) }
      from = (anchor.0 + 1, anchor.1 + 1)
    }
    return out
  }

  /// The most pairs of lines a change is aligned over (`pairs`): a
  /// thousand lines out and a thousand in is a million likenesses.
  static let alignable = 250_000

  /// A line's tokens, white space aside, each as its bytes' FNV-1a hash,
  /// sorted: what `likeness` counts in common. When `markup` is true, tags,
  /// comments, CDATA, and PIs are tokenized via `markupTokens` (with
  /// attribute-level inner tokens scoped to each opening/self-closing element's
  /// tag form so same-element tags with edited attributes still pair cleanly
  /// while distinct tags do not share `<`/`>` punctuation).
  static func bag(_ text: String, markup: Bool) -> [UInt64] {
    var out: [UInt64] = []
    func appendHash(_ bytes: [UInt8]) {
      var hash: UInt64 = 0xcbf2_9ce4_8422_2325
      for byte in bytes {
        hash ^= UInt64(byte)
        hash = hash &* 0x0000_0100_0000_01B3
      }
      out.append(hash)
    }
    if markup {
      for token in markupTokens(text) where !isSpace(token) {
        appendHash([0] + Array(token.utf8))
        if let form = tagForm(token) {
          let tagPrefix: [UInt8]
          switch form {
          case .start(let name): tagPrefix = [1] + name + [0]
          case .selfClosing(let name): tagPrefix = [2] + name + [0]
          }
          for inner in tokens(token) where !isSpace(inner) {
            let innerBytes = Array(inner.utf8)
            if innerBytes.count == 1 {
              let b = innerBytes[0]
              if b == 0x3C || b == 0x3E || b == 0x2F || b == 0x3D || b == 0x22 || b == 0x27 {
                continue
              }
            }
            appendHash(tagPrefix + innerBytes)
          }
        }
      }
    } else {
      for token in tokens(text) where !isSpace(token) {
        appendHash(Array(token.utf8))
      }
    }
    out.sort()
    return out
  }

  /// The Dice coefficient of two lines' tokens: twice the tokens they
  /// share over how many both have, 0 to 1.
  static func likeness(_ a: [UInt64], _ b: [UInt64]) -> Double {
    guard !a.isEmpty || !b.isEmpty else { return 0 }
    var i = 0
    var j = 0
    var shared = 0
    while i < a.count && j < b.count {
      if a[i] == b[j] {
        shared += 1
        i += 1
        j += 1
      } else if a[i] < b[j] {
        i += 1
      } else {
        j += 1
      }
    }
    return Double(2 * shared) / Double(a.count + b.count)
  }

  /// A block's segments, split back into its lines at its line feeds: each
  /// line's own, and whether the break ending it changed.
  static func split(_ segments: [DiffSegment]) -> [(segments: [DiffSegment], breakChanged: Bool)] {
    var out: [(segments: [DiffSegment], breakChanged: Bool)] = []
    var current: [DiffSegment] = []
    for segment in segments {
      let changed: Bool
      switch segment {
      case .unchanged: changed = false
      case .changed: changed = true
      }
      let parts = splitLines(segment.text)
      for (index, part) in parts.enumerated() {
        if !part.utf8.isEmpty { append(changed ? .changed(part) : .unchanged(part), to: &current) }
        if index < parts.count - 1 {
          out.append((current, changed))
          current = []
        }
      }
    }
    out.append((current, false))
    return out
  }

  /// The note two differing lines of text earn, if any.
  static func note(_ a: String, _ b: String) -> Note? {
    if withoutSpaces(a) == withoutSpaces(b) { return .spacing }
    if looksAlike(a, b) { return .lookalike }
    return nil
  }

  /// The changed lines with `context` lines either side, in runs: a run ends
  /// where more than twice the context stands unchanged. Merges overlapping
  /// context intervals in a single O(N) pass.
  public static func hunks<C: Sendable>(_ lines: [Line<C>], context: Int) -> [[Line<C>]] {
    guard !lines.isEmpty else { return [] }
    let context = max(0, context)
    let lastIndex = lines.count - 1
    var intervals: [(start: Int, end: Int)] = []
    for index in 0..<lines.count where lines[index].isChange {
      let from = index > context ? index - context : 0
      let (sum, overflow) = index.addingReportingOverflow(context)
      let to = overflow ? lastIndex : min(lastIndex, sum)
      if let last = intervals.last, from <= last.end + 1 {
        if to > last.end {
          intervals[intervals.count - 1].end = to
        }
      } else {
        intervals.append((from, to))
      }
    }
    var out: [[Line<C>]] = []
    out.reserveCapacity(intervals.count)
    for interval in intervals {
      out.append(Array(lines[interval.start...interval.end]))
    }
    return out
  }

  static func splitLines(_ text: String) -> [String] {
    // No text is no lines, not one empty line: a page that had no markup
    // diffs as all added, never with a removed blank first (user, 2026-10-10).
    let bytes = Array(text.utf8)
    if bytes.isEmpty { return [] }
    var out: [String] = []
    var start = 0
    for i in 0..<bytes.count where bytes[i] == 0x0A {
      out.append(String(decoding: bytes[start..<i], as: UTF8.self))
      start = i + 1
    }
    out.append(String(decoding: bytes[start..<bytes.count], as: UTF8.self))
    return out
  }

  // MARK: - Within a line

  /// Two lines' texts, each split into what the other kept and what changed.
  ///
  /// Myers on tokens—words, runs of white space, and each punctuation mark
  /// on its own—each token that differs marked whole, as git's word diff and
  /// GitHub's word highlighting mark it: never part of a word (user,
  /// 2026-10-11), so a corrected letter marks its word. Then the semantic
  /// cleanup of Neil Fraser's diff-match-patch (`cleanupSemantic`): an
  /// equality no longer than the edits on both sides of it is folded into
  /// them, so the spaces and commas kept between changed words do not cut a
  /// changed run into pieces ("pink, red, orange" against "red, orange,
  /// pink" reads as one change, not a word here and a comma there).
  ///
  /// `markup` for XML (TEI): a tag is one token whole (`markupTokens`), and
  /// an insertion or a deletion that can slide among equivalent places is
  /// put at the earliest where what it marks is balanced XML, every tag it
  /// opens closed inside it and every tag it closes opened inside it
  /// (`balanced`); where no place is, it stays where it was (user,
  /// 2026-10-12). A rule, never a guess: inserting `<w>b</w> ` between
  /// `<w>a</w> ` and `<w>c</w>` marks ` <w>b</w>`, never `b</w> <w>`.
  public static func refine(old: String, new: String, markup: Bool = false) -> (
    old: [DiffSegment], new: [DiffSegment]
  ) {
    var before: [DiffSegment] = []
    var after: [DiffSegment] = []
    for (operation, text) in operations(old: old, new: new, markup: markup) {
      switch operation {
      case .equal:
        append(.unchanged(text), to: &before)
        append(.unchanged(text), to: &after)
      case .delete:
        append(.changed(text), to: &before)
      case .insert:
        append(.changed(text), to: &after)
      }
    }
    return (before, after)
  }

  /// A run of one text read against another, in reading order: kept,
  /// taken out, or put in.
  public enum Run: Sendable {
    case unchanged(String)
    case removed(String)
    case inserted(String)
  }

  /// Two texts as one continuous text (user, 2026-11-09: "continuous not 3
  /// units"): every run in reading order, what was taken out where it was
  /// and what was put in where it is, by the same tokens and cleanup as
  /// `refine`.
  public static func runs(old: String, new: String) -> [Run] {
    operations(old: old, new: new, markup: false).map { operation, text in
      switch operation {
      case .equal: return .unchanged(text)
      case .delete: return .removed(text)
      case .insert: return .inserted(text)
      }
    }
  }

  /// The cleaned steps from one text to another (`refine`, `runs`).
  static func operations(old: String, new: String, markup: Bool) -> [(Operation, String)] {
    let a = markup ? markupTokens(old) : tokens(old)
    let b = markup ? markupTokens(new) : tokens(new)
    var diffs: [(Operation, String)] = []
    for edit in histogramEdits(old: a.map { Array($0.utf8) }, new: b.map { Array($0.utf8) }) {
      switch edit {
      case .keep(let i, _): diffs.append((.equal, a[i]))
      case .delete(let i): diffs.append((.delete, a[i]))
      case .insert(let j): diffs.append((.insert, b[j]))
      }
    }
    // Markup: each edit put where it is balanced before the cleanup weighs
    // the equalities between edits, and again after it folds some in.
    return markup
      ? balancedSlides(cleanupSemantic(merged(refineTagPairs(balancedSlides(merged(diffs))))))
      : cleanupSemantic(merged(diffs))
  }

  /// One step of a diff as diff-match-patch writes it.
  enum Operation: Equatable {
    case equal, delete, insert
  }

  /// The length diff-match-patch measures a text by: its characters (here,
  /// its Unicode scalars).
  static func length(_ text: String) -> Int {
    var count = 0
    for _ in text.unicodeScalars { count += 1 }
    return count
  }

  /// diff-match-patch's `cleanupSemantic`, its first pass (Neil Fraser,
  /// https://github.com/google/diff-match-patch, `diff_cleanupSemantic`):
  /// walk the equalities; where one is no longer than the larger of the
  /// edits before it and no longer than the larger of the edits after it,
  /// split it into a deletion and an insertion of its text, step back to
  /// the equality before, and go on; then merge (`merged`). Its later
  /// passes shift and split edits by characters, which whole tokens never
  /// need.
  static func cleanupSemantic(_ input: [(Operation, String)]) -> [(Operation, String)] {
    struct Equality {
      let index: Int
      let length: Int
      let insBefore: Int
      let delBefore: Int
    }
    var stack: [Equality] = []
    var split = [Bool](repeating: false, count: input.count)
    var changes = false
    var curIns = 0
    var curDel = 0

    for i in 0..<input.count {
      let (op, text) = input[i]
      if op == .equal {
        stack.append(Equality(index: i, length: length(text), insBefore: curIns, delBefore: curDel))
        curIns = 0
        curDel = 0
      } else {
        if op == .insert { curIns += length(text) } else { curDel += length(text) }
        while let top = stack.last,
          top.length <= max(top.insBefore, top.delBefore),
          top.length <= max(curIns, curDel)
        {
          stack.removeLast()
          split[top.index] = true
          changes = true
          curIns += top.insBefore + top.length
          curDel += top.delBefore + top.length
        }
      }
    }

    guard changes else { return input }
    var out: [(Operation, String)] = []
    out.reserveCapacity(input.count * 2)
    for i in 0..<input.count {
      if split[i] {
        let text = input[i].1
        out.append((.delete, text))
        out.append((.insert, text))
      } else {
        out.append(input[i])
      }
    }
    return merged(out)
  }

  /// diff-match-patch's `cleanupMerge`, for whole tokens: between two
  /// equalities, everything taken out as one deletion and then everything
  /// put in as one insertion; neighboring equalities joined.
  static func merged(_ diffs: [(Operation, String)]) -> [(Operation, String)] {
    var out: [(Operation, String)] = []
    var deleted = ""
    var inserted = ""
    func flush() {
      if !deleted.utf8.isEmpty { out.append((.delete, deleted)) }
      if !inserted.utf8.isEmpty { out.append((.insert, inserted)) }
      deleted.removeAll(keepingCapacity: true)
      inserted.removeAll(keepingCapacity: true)
    }
    for (operation, text) in diffs {
      switch operation {
      case .delete: deleted.append(text)
      case .insert: inserted.append(text)
      case .equal:
        guard !text.utf8.isEmpty else { continue }
        flush()
        if !out.isEmpty, out[out.count - 1].0 == .equal {
          out[out.count - 1].1.append(text)
        } else {
          out.append((.equal, text))
        }
      }
    }
    flush()
    return out
  }

  /// Two outline numbers—1.2, 2.3.1—each split into the segments the
  /// other kept and the ones that changed. A number is read by position, not
  /// aligned: its first segment is the first level, whatever the other
  /// number's first segment is, so 1.2 → 2.3 changes both levels rather than
  /// keeping a "2" that moved from one level to the other. A segment is kept
  /// or changed whole, the point before it with it; segments one number has
  /// past the end of the other are changed.
  public static func outline(old: String, new: String) -> (old: [DiffSegment], new: [DiffSegment]) {
    let a = segments(old)
    let b = segments(new)
    func marked(_ own: [[UInt8]], against other: [[UInt8]]) -> [DiffSegment] {
      var out: [DiffSegment] = []
      for (index, segment) in own.enumerated() {
        let text = String(decoding: (index == 0 ? [] : [0x2E]) + segment, as: UTF8.self)
        let kept = index < other.count && other[index] == segment
        append(kept ? .unchanged(text) : .changed(text), to: &out)
      }
      return out
    }
    return (marked(a, against: b), marked(b, against: a))
  }

  /// A number's segments, between its points.
  static func segments(_ number: String) -> [[UInt8]] {
    guard !number.utf8.isEmpty else { return [] }
    return number.utf8.split(separator: 0x2E, omittingEmptySubsequences: false).map(Array.init)
  }

  /// Decodes one UTF-8 scalar starting at `i` in `bytes`, returning `nil` for
  /// an invalid lead or truncated sequence. Pure byte arithmetic, Embedded Swift safe.
  private static func decodeUTF8Scalar(_ bytes: [UInt8], at i: Int) -> (scalar: UInt32, next: Int)? {
    let count = bytes.count
    let b = bytes[i]
    if b < 0x80 {
      return (UInt32(b), i + 1)
    } else if b >= 0xC2 && b <= 0xDF && i + 1 < count && (bytes[i + 1] & 0xC0) == 0x80 {
      let scalar = ((UInt32(b) & 0x1F) << 6) | (UInt32(bytes[i + 1]) & 0x3F)
      return (scalar, i + 2)
    } else if b >= 0xE0 && b <= 0xEF && i + 2 < count
      && (bytes[i + 1] & 0xC0) == 0x80 && (bytes[i + 2] & 0xC0) == 0x80
    {
      let scalar =
        ((UInt32(b) & 0x0F) << 12) | ((UInt32(bytes[i + 1]) & 0x3F) << 6) | (UInt32(bytes[i + 2]) & 0x3F)
      return (scalar, i + 3)
    } else if b >= 0xF0 && b <= 0xF4 && i + 3 < count
      && (bytes[i + 1] & 0xC0) == 0x80 && (bytes[i + 2] & 0xC0) == 0x80 && (bytes[i + 3] & 0xC0) == 0x80
    {
      let scalar =
        ((UInt32(b) & 0x07) << 18) | ((UInt32(bytes[i + 1]) & 0x3F) << 12)
        | ((UInt32(bytes[i + 2]) & 0x3F) << 6) | (UInt32(bytes[i + 3]) & 0x3F)
      return (scalar, i + 4)
    }
    return nil
  }

  /// Pure-Swift UAX #29 extended grapheme cluster boundary scanner operating on
  /// UTF-8 bytes without stdlib Unicode tables (Embedded Swift / WASM safe).
  /// Covers CRLF, controls, Hangul Jamo, combining marks, variation selectors,
  /// keycap sequences, emoji modifiers & tags, ZWJ pictographic sequences,
  /// regional indicator flag pairs, and Indic conjunct clusters.
  static func nextGraphemeClusterEnd(in bytes: [UInt8], from start: Int) -> Int {
    let count = bytes.count
    guard start < count else { return start }
    guard let first = decodeUTF8Scalar(bytes, at: start) else { return start + 1 }
    let s0 = first.scalar
    var pos = first.next
    if s0 == 0x0D {
      if pos < count && bytes[pos] == 0x0A { return pos + 1 }
      return pos
    }
    if s0 == 0x0A || isGraphemeControl(s0) { return pos }

    var prevWasPrepend = isGraphemePrepend(s0)
    var riCount = isRegionalIndicator(s0) ? 1 : 0
    var extPictState = isExtendedPictographic(s0) ? 1 : 0  // 0: none, 1: base, 2: zwj
    var incbState = isIndicConjunctConsonant(s0) ? 1 : 0   // 0: none, 1: consonant, 2: linker
    var hangulPrev = hangulKind(s0)

    while pos < count {
      guard let decoded = decodeUTF8Scalar(bytes, at: pos) else { break }
      let s = decoded.scalar
      let nextPos = decoded.next
      if s == 0x0D || s == 0x0A || isGraphemeControl(s) { break }
      // GB9: × (Extend | ZWJ)
      if s == 0x200D {
        prevWasPrepend = false
        riCount = 0
        extPictState = (extPictState == 1) ? 2 : 0
        hangulPrev = 0
        pos = nextPos
        continue
      }
      if isGraphemeExtend(s) {
        prevWasPrepend = false
        riCount = 0
        if extPictState == 2 { extPictState = 0 }
        if incbState != 0 && isIndicConjunctLinker(s) { incbState = 2 }
        hangulPrev = 0
        pos = nextPos
        continue
      }
      // GB9a: × SpacingMark
      if isGraphemeSpacingMark(s) {
        prevWasPrepend = false
        riCount = 0
        extPictState = 0
        incbState = 0
        hangulPrev = 0
        pos = nextPos
        continue
      }
      // GB9b: Prepend ×
      if prevWasPrepend {
        prevWasPrepend = isGraphemePrepend(s)
        riCount = isRegionalIndicator(s) ? 1 : 0
        extPictState = isExtendedPictographic(s) ? 1 : 0
        incbState = isIndicConjunctConsonant(s) ? 1 : 0
        hangulPrev = hangulKind(s)
        pos = nextPos
        continue
      }
      // GB9c: Indic Conjunct Break (Consonant [Extend|Linker]* Linker [Extend|Linker]* × Consonant)
      if incbState == 2 && isIndicConjunctConsonant(s) {
        prevWasPrepend = false
        riCount = 0
        extPictState = 0
        incbState = 1
        hangulPrev = 0
        pos = nextPos
        continue
      }
      // GB11: Extended_Pictographic Extend* ZWJ × Extended_Pictographic
      if extPictState == 2 && isExtendedPictographic(s) {
        prevWasPrepend = false
        riCount = 0
        extPictState = 1
        incbState = 0
        hangulPrev = 0
        pos = nextPos
        continue
      }
      // GB6/GB7/GB8: Hangul syllable sequences (1: L, 2: V, 3: T, 4: LV, 5: LVT)
      let hk = hangulKind(s)
      if hk != 0 && hangulPrev != 0 {
        let joins =
          (hangulPrev == 1 && (hk == 1 || hk == 2 || hk == 4 || hk == 5))
          || ((hangulPrev == 4 || hangulPrev == 2) && (hk == 2 || hk == 3))
          || ((hangulPrev == 5 || hangulPrev == 3) && hk == 3)
        if joins {
          hangulPrev = hk
          pos = nextPos
          continue
        }
      }
      // GB12/GB13: Regional Indicator pairs
      if riCount == 1 && isRegionalIndicator(s) {
        riCount = 2
        pos = nextPos
        continue
      }
      break
    }
    return pos
  }

  private static func isGraphemeControl(_ v: UInt32) -> Bool {
    switch v {
    case 0x0000...0x001F, 0x007F...0x009F, 0x00AD, 0x061C, 0x180E, 0x200B, 0x200E...0x200F,
      0x2028...0x202E, 0x2060...0x206F, 0xFEFF, 0xFFF9...0xFFFB:
      return true
    default:
      return false
    }
  }

  private static func isGraphemePrepend(_ v: UInt32) -> Bool {
    switch v {
    case 0x0600...0x0605, 0x06DD, 0x070F, 0x0890...0x0891, 0x08E2, 0x0D4E, 0x110BD, 0x110CD,
      0x111C2...0x111C3, 0x1193F, 0x11941, 0x11A3A, 0x11A84...0x11A89, 0x11D46, 0x11F02:
      return true
    default:
      return false
    }
  }

  private static func isRegionalIndicator(_ v: UInt32) -> Bool {
    v >= 0x1F1E6 && v <= 0x1F1FF
  }

  private static func hangulKind(_ v: UInt32) -> Int {
    if (v >= 0x1100 && v <= 0x115F) || (v >= 0xA960 && v <= 0xA97C) { return 1 }  // L
    if (v >= 0x1160 && v <= 0x11A7) || (v >= 0xD7B0 && v <= 0xD7C6) { return 2 }  // V
    if (v >= 0x11A8 && v <= 0x11FF) || (v >= 0xD7CB && v <= 0xD7FB) { return 3 }  // T
    if v >= 0xAC00 && v <= 0xD7A3 { return (v - 0xAC00) % 28 == 0 ? 4 : 5 }       // LV / LVT
    return 0
  }

  private static func isGraphemeExtend(_ v: UInt32) -> Bool {
    switch v {
    // Combining diacritical marks & symbol combining marks (incl. U+20E3 keycap)
    case 0x0300...0x036F, 0x0483...0x0489, 0x0591...0x05BD, 0x05BF, 0x05C1...0x05C2,
      0x05C4...0x05C5, 0x05C7, 0x0610...0x061A, 0x064B...0x065F, 0x0670, 0x06D6...0x06DC,
      0x06DF...0x06E4, 0x06E7...0x06E8, 0x06EA...0x06ED, 0x0711, 0x0730...0x074A,
      0x07A6...0x07B0, 0x07EB...0x07F3, 0x07FD, 0x0816...0x0819, 0x081B...0x0823,
      0x0825...0x0827, 0x0829...0x082D, 0x0859...0x085B, 0x0898...0x089F, 0x08CA...0x08E1,
      0x08E3...0x0902:
      return true
    // Indic non-spacing marks, nuktas, viramas (Devanagari..Sinhala, Thai, Lao, Tibetan, Myanmar, Khmer)
    case 0x093A, 0x093C, 0x0941...0x0948, 0x094D, 0x0951...0x0957, 0x0962...0x0963,
      0x0981, 0x09BC, 0x09BE, 0x09C1...0x09C4, 0x09CD, 0x09D7, 0x09E2...0x09E3, 0x09FE,
      0x0A01...0x0A02, 0x0A3C, 0x0A41...0x0A42, 0x0A47...0x0A48, 0x0A4B...0x0A4D, 0x0A51,
      0x0A70...0x0A71, 0x0A75,
      0x0A81...0x0A82, 0x0ABC, 0x0AC1...0x0AC5, 0x0AC7...0x0AC8, 0x0ACD, 0x0AE2...0x0AE3,
      0x0AFA...0x0AFF,
      0x0B01, 0x0B3C, 0x0B3E...0x0B3F, 0x0B41...0x0B44, 0x0B4D, 0x0B55...0x0B57, 0x0B62...0x0B63,
      0x0B82, 0x0BBE, 0x0BC0, 0x0BCD, 0x0BD7,
      0x0C00, 0x0C04, 0x0C3C, 0x0C3E...0x0C40, 0x0C46...0x0C48, 0x0C4A...0x0C4D,
      0x0C55...0x0C56, 0x0C62...0x0C63,
      0x0C81, 0x0CBC, 0x0CBF, 0x0CC2, 0x0CC6, 0x0CCC...0x0CCD, 0x0CD5...0x0CD6, 0x0CE2...0x0CE3,
      0x0D00...0x0D01, 0x0D3B...0x0D3C, 0x0D3E, 0x0D41...0x0D44, 0x0D4D, 0x0D57, 0x0D62...0x0D63,
      0x0D81, 0x0DCA, 0x0DCF, 0x0DD2...0x0DD4, 0x0DD6, 0x0DDF,
      0x0E31, 0x0E34...0x0E3A, 0x0E47...0x0E4E,
      0x0EB1, 0x0EB4...0x0EBC, 0x0EC8...0x0ECE,
      0x0F18...0x0F19, 0x0F35, 0x0F37, 0x0F39, 0x0F71...0x0F7E, 0x0F80...0x0F84,
      0x0F86...0x0F87, 0x0F8D...0x0F97, 0x0F99...0x0FBC, 0x0FC6,
      0x102D...0x1030, 0x1032...0x1037, 0x1039...0x103A, 0x103D...0x103E,
      0x1712...0x1714, 0x1732...0x1733, 0x1752...0x1753, 0x1772...0x1773,
      0x17B4...0x17B5, 0x17B7...0x17BD, 0x17C6, 0x17C9...0x17D3, 0x17DD:
      return true
    // Additional combining blocks, ZWNJ, variation selectors, emoji skin tones, tags
    case 0x180B...0x180D, 0x180F, 0x1AB0...0x1AFF, 0x1DC0...0x1DFF, 0x200C, 0x20D0...0x20FF,
      0x302A...0x302F, 0x3099...0x309A, 0xFE00...0xFE0F, 0xFE20...0xFE2F, 0xFF9E...0xFF9F,
      0x1F3FB...0x1F3FF, 0xE0020...0xE007F, 0xE0100...0xE01EF:
      return true
    default:
      return false
    }
  }

  private static func isGraphemeSpacingMark(_ v: UInt32) -> Bool {
    switch v {
    case 0x0903, 0x093B, 0x093E...0x0940, 0x0949...0x094C, 0x094E...0x094F,
      0x0982...0x0983, 0x09BF...0x09C0, 0x09C7...0x09C8, 0x09CB...0x09CC,
      0x0A03, 0x0A3E...0x0A40,
      0x0A83, 0x0ABE...0x0AC0, 0x0AC9, 0x0ACB...0x0ACC,
      0x0B02...0x0B03, 0x0B40, 0x0B47...0x0B48, 0x0B4B...0x0B4C,
      0x0BBF, 0x0BC1...0x0BC2, 0x0BC6...0x0BC8, 0x0BCA...0x0BCC,
      0x0C01...0x0C03, 0x0C41...0x0C44,
      0x0C82...0x0C83, 0x0CBE, 0x0CC0...0x0CC1, 0x0CC3...0x0CC4, 0x0CC7...0x0CC8, 0x0CCA...0x0CCB,
      0x0D02...0x0D03, 0x0D3F...0x0D40, 0x0D46...0x0D48, 0x0D4A...0x0D4C,
      0x0D82...0x0D83, 0x0DD0...0x0DD1, 0x0DD8...0x0DDE, 0x0DF2...0x0DF3,
      0x0E33, 0x0EB3, 0x0F3E...0x0F3F, 0x0F7F,
      0x102B...0x102C, 0x1031, 0x1038, 0x103B...0x103C,
      0x17B6, 0x17BE...0x17C5, 0x17C7...0x17C8:
      return true
    default:
      return false
    }
  }

  private static func isIndicConjunctLinker(_ v: UInt32) -> Bool {
    switch v {
    case 0x094D, 0x09CD, 0x0A4D, 0x0ACD, 0x0B4D, 0x0BCD, 0x0C4D, 0x0CCD, 0x0D4D, 0x0DCA,
      0x1039, 0x17D2:
      return true
    default:
      return false
    }
  }

  private static func isIndicConjunctConsonant(_ v: UInt32) -> Bool {
    switch v {
    case 0x0915...0x0939, 0x0958...0x095F,
      0x0995...0x09B9, 0x09DC...0x09DF,
      0x0A15...0x0A39, 0x0A59...0x0A5E,
      0x0A95...0x0AB9,
      0x0B15...0x0B39, 0x0B5C...0x0B5F,
      0x0B95...0x0BB9,
      0x0C15...0x0C39,
      0x0C95...0x0CB9,
      0x0D15...0x0D3A,
      0x0D9A...0x0DC6:
      return true
    default:
      return false
    }
  }

  private static func isExtendedPictographic(_ v: UInt32) -> Bool {
    switch v {
    case 0x00A9, 0x00AE, 0x203C, 0x2049, 0x2122, 0x2139, 0x2194...0x2199, 0x21A9...0x21AA,
      0x231A...0x231B, 0x2328, 0x2388, 0x23CF, 0x23E9...0x23F3, 0x23F8...0x23FA, 0x24C2,
      0x25AA...0x25AB, 0x25B6, 0x25C0, 0x25FB...0x25FE, 0x2600...0x27BF, 0x2934...0x2935,
      0x2B05...0x2B07, 0x2B1B...0x2B1C, 0x2B50, 0x2B55, 0x3030, 0x303D, 0x3297, 0x3299,
      0x1F000...0x1FAFF:
      return true
    default:
      return false
    }
  }

  private static func clusterClass(in bytes: [UInt8], from start: Int, to end: Int) -> CharacterClass {
    guard let first = decodeUTF8Scalar(bytes, at: start) else { return .word }
    let firstKind = CharacterClass(first.scalar)
    switch firstKind {
    case .space:
      var pos = first.next
      while pos < end {
        guard let decoded = decodeUTF8Scalar(bytes, at: pos) else { return .punctuation }
        guard case .space = CharacterClass(decoded.scalar) else { return .punctuation }
        pos = decoded.next
      }
      return .space
    case .punctuation:
      return .punctuation
    case .word:
      return .word
    }
  }

  /// Pure-byte grapheme-cluster tokenizer shared by Embedded Swift WASM and
  /// directly testable on server platforms.
  static func tokenizeBytes(_ bytes: [UInt8]) -> [String] {
    let count = bytes.count
    guard count > 0 else { return [] }
    var out: [String] = []
    var runStart = -1
    var currentClass = CharacterClass.word
    var i = 0
    while i < count {
      let next = nextGraphemeClusterEnd(in: bytes, from: i)
      let kind = clusterClass(in: bytes, from: i, to: next)
      if case .punctuation = kind {
        if runStart >= 0 {
          out.append(String(decoding: bytes[runStart..<i], as: UTF8.self))
          runStart = -1
        }
        out.append(String(decoding: bytes[i..<next], as: UTF8.self))
      } else if runStart >= 0 && !kind.continues(currentClass) {
        out.append(String(decoding: bytes[runStart..<i], as: UTF8.self))
        runStart = i
        currentClass = kind
      } else if runStart < 0 {
        runStart = i
        currentClass = kind
      }
      i = next
    }
    if runStart >= 0 {
      out.append(String(decoding: bytes[runStart..<count], as: UTF8.self))
    }
    return out
  }

  /// Words, runs of white space, and each punctuation mark on its own—so
  /// a change of one tag's attribute is a change of that value, not of the
  /// whole tag, and a dash closed up ("a — b" → "a—b") is a change of the
  /// spaces around it. Always segments on extended grapheme cluster boundaries
  /// so keycap emoji, combining marks, variation selectors, ZWJ sequences, and
  /// Indic clusters are never split across tokens or diff segments.
  public static func tokens(_ text: String) -> [String] {
    #if SERVER
      guard !text.utf8.isEmpty else { return [] }
      var out: [String] = []
      var runStart: String.Index? = nil
      var currentClass = CharacterClass.word
      var i = text.startIndex
      while i < text.endIndex {
        let next = text.index(after: i)
        let cluster = text[i..<next]
        var scalars = cluster.unicodeScalars.makeIterator()
        let kind: CharacterClass
        if let first = scalars.next() {
          let firstKind = CharacterClass(first.value)
          switch firstKind {
          case .space:
            var allSpace = true
            while let s = scalars.next() {
              guard case .space = CharacterClass(s.value) else {
                allSpace = false
                break
              }
            }
            kind = allSpace ? .space : .punctuation
          case .punctuation:
            kind = .punctuation
          case .word:
            kind = .word
          }
        } else {
          kind = .word
        }
        if case .punctuation = kind {
          if let start = runStart {
            out.append(String(text[start..<i]))
            runStart = nil
          }
          out.append(String(cluster))
        } else if let start = runStart, !kind.continues(currentClass) {
          out.append(String(text[start..<i]))
          runStart = i
          currentClass = kind
        } else if runStart == nil {
          runStart = i
          currentClass = kind
        }
        i = next
      }
      if let start = runStart {
        out.append(String(text[start..<text.endIndex]))
      }
      return out
    #else
      return tokenizeBytes(Array(text.utf8))
    #endif
  }

  /// XML's tokens: each tag, comment, CDATA section, or processing instruction
  /// whole, from its `<` to its matching terminator (ignoring `>` inside
  /// quoted attributes, comments, and CDATA); between them, the text's own tokens.
  public static func markupTokens(_ text: String) -> [String] {
    let bytes = Array(text.utf8)
    let n = bytes.count
    var out: [String] = []
    var runStart = 0
    var i = 0

    func flushRun(upTo end: Int) {
      if end > runStart {
        let run = String(decoding: bytes[runStart..<end], as: UTF8.self)
        out += tokens(run)
      }
    }

    while i < n {
      guard bytes[i] == 0x3C else {  // '<'
        i += 1
        continue
      }
      flushRun(upTo: i)
      let tagStart = i

      // XML comment: <!-- ... -->
      if i + 3 < n && bytes[i + 1] == 0x21 && bytes[i + 2] == 0x2D && bytes[i + 3] == 0x2D {
        var j = i + 4
        var closed = false
        while j + 2 < n {
          if bytes[j] == 0x2D && bytes[j + 1] == 0x2D && bytes[j + 2] == 0x3E {
            j += 3
            closed = true
            break
          }
          j += 1
        }
        if closed {
          out.append(String(decoding: bytes[tagStart..<j], as: UTF8.self))
          i = j
          runStart = j
          continue
        }
        // Unterminated comment: emit as text.
        out += tokens(String(decoding: bytes[tagStart..<n], as: UTF8.self))
        return out
      }

      // CDATA section: <![CDATA[ ... ]]>
      if i + 8 < n && bytes[i + 1] == 0x21 && bytes[i + 2] == 0x5B && bytes[i + 3] == 0x43
        && bytes[i + 4] == 0x44 && bytes[i + 5] == 0x41 && bytes[i + 6] == 0x54
        && bytes[i + 7] == 0x41 && bytes[i + 8] == 0x5B
      {
        var j = i + 9
        var closed = false
        while j + 2 < n {
          if bytes[j] == 0x5D && bytes[j + 1] == 0x5D && bytes[j + 2] == 0x3E {
            j += 3
            closed = true
            break
          }
          j += 1
        }
        if closed {
          out.append(String(decoding: bytes[tagStart..<j], as: UTF8.self))
          i = j
          runStart = j
          continue
        }
        out += tokens(String(decoding: bytes[tagStart..<n], as: UTF8.self))
        return out
      }

      // XML processing instruction `<?...?>`: ends strictly at `?>`, never at a bare `>`.
      if i + 1 < n && bytes[i + 1] == 0x3F {
        var j = i + 2
        var closed = false
        while j + 1 < n {
          if bytes[j] == 0x3F && bytes[j + 1] == 0x3E {
            j += 2
            closed = true
            break
          }
          j += 1
        }
        if closed {
          out.append(String(decoding: bytes[tagStart..<j], as: UTF8.self))
          i = j
          runStart = j
          continue
        }
        out += tokens(String(decoding: bytes[tagStart..<n], as: UTF8.self))
        return out
      }

      // Standard tag: respect single/double-quoted attributes.
      var j = i + 1
      var quote: UInt8 = 0
      var closed = false
      while j < n {
        let b = bytes[j]
        if quote != 0 {
          if b == quote { quote = 0 }
        } else if b == 0x22 || b == 0x27 {
          quote = b
        } else if b == 0x3E {  // '>'
          j += 1
          closed = true
          break
        }
        j += 1
      }
      if closed {
        out.append(String(decoding: bytes[tagStart..<j], as: UTF8.self))
        i = j
        runStart = j
      } else {
        // A `<` never closed is text.
        out += tokens(String(decoding: bytes[tagStart..<n], as: UTF8.self))
        return out
      }
    }

    flushRun(upTo: n)
    return out
  }

  /// A tag token's kind and name: a start tag, an end tag, or neither (a
  /// self-closing tag, a comment, a processing instruction, text).
  enum TagKind {
    case start([UInt8]), end([UInt8]), other
  }

  /// An opening or self-closing tag's element name, used to pair two tags of
  /// the same element for granular intra-tag attribute diffing.
  enum TagForm: Equatable {
    case start([UInt8]), selfClosing([UInt8])
  }

  static func tagForm(_ token: String) -> TagForm? {
    let bytes = Array(token.utf8)
    guard bytes.count >= 3, bytes[0] == 0x3C, bytes[bytes.count - 1] == 0x3E else { return nil }
    // `<!…>`, `<?…>`, `</…>`.
    if bytes[1] == 0x21 || bytes[1] == 0x3F || bytes[1] == 0x2F { return nil }
    let selfClosing = bytes[bytes.count - 2] == 0x2F
    let end = selfClosing ? bytes.count - 2 : bytes.count - 1
    var name: [UInt8] = []
    for byte in bytes[1..<end] {
      if byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D || byte == 0x2F { break }
      name.append(byte)
    }
    guard !name.isEmpty else { return nil }
    return selfClosing ? .selfClosing(name) : .start(name)
  }

  /// Whether `text` ends inside an unclosed `<…` tag (e.g., an intra-tag edit
  /// produced by `refineTagPairs`), which `balancedSlides` must never slide.
  static func hasUnclosedTag(_ text: String) -> Bool {
    for byte in text.utf8.reversed() {
      if byte == 0x3C { return true }
      if byte == 0x3E { return false }
    }
    return false
  }

  /// Iterative linear-space Myers divide-and-conquer (Myers 1986, Section 4b)
  /// over dense interned token IDs: computes a true shortest edit script in
  /// O((N + M) * D) time and O(N + M) space with O(1) call-stack depth (WASM
  /// safe). Falls back to bounded `histogramDiff` only if a pathological input
  /// exceeds `myersWorkBudget`.
  private static let myersWorkBudget = 8_000_000

  private static func myersDiff(
    _ oldIDs: [Int],
    _ newIDs: [Int],
    idCount: Int,
    removed: inout [Bool],
    inserted: inout [Bool]
  ) {
    let totalLen = oldIDs.count + newIDs.count
    let maxHalf = (totalLen + 1) / 2 + 2
    let offset = maxHalf
    var vf = [Int](repeating: -1, count: maxHalf * 2 + 2)
    var vb = [Int](repeating: 0, count: maxHalf * 2 + 2)
    var stack: [(a0: Int, a1: Int, b0: Int, b1: Int)] = [(0, oldIDs.count, 0, newIDs.count)]
    var budget = myersWorkBudget

    while let range = stack.popLast() {
      var aStart = range.a0
      var aEnd = range.a1
      var bStart = range.b0
      var bEnd = range.b1
      while aStart < aEnd && bStart < bEnd && oldIDs[aStart] == newIDs[bStart] {
        aStart += 1
        bStart += 1
      }
      while aStart < aEnd && bStart < bEnd && oldIDs[aEnd - 1] == newIDs[bEnd - 1] {
        aEnd -= 1
        bEnd -= 1
      }
      if aStart >= aEnd {
        for j in bStart..<bEnd { inserted[j] = true }
        continue
      }
      if bStart >= bEnd {
        for i in aStart..<aEnd { removed[i] = true }
        continue
      }

      let n = aEnd - aStart
      let m = bEnd - bStart
      let delta = n - m
      let odd = (delta & 1) != 0
      let maxD = (n + m + 1) / 2
      let invalidB = n + 1

      // Prefix and suffix are trimmed so `d = 0` cannot match at either corner.
      vf[offset] = 0
      vb[offset] = n

      var found = false
      var budgetExhausted = false
      var midStartX = 0
      var midStartY = 0
      var midEndX = 0
      var midEndY = 0

      for d in 1...maxD {
        budget -= (2 * d + 1)
        if budget < 0 {
          budgetExhausted = true
          break
        }

        // Forward search on diagonals k in [-d, d] step 2.
        var k = -d
        while k <= d {
          var bestX = -1
          if k < d {
            let xDown = vf[offset + k + 1]
            if xDown >= 0 && xDown - k <= m {
              bestX = xDown
            }
          }
          if k > -d {
            let xPrev = vf[offset + k - 1]
            if xPrev >= 0 && xPrev + 1 <= n && xPrev + 1 > bestX {
              bestX = xPrev + 1
            }
          }
          if bestX < 0 {
            vf[offset + k] = -1
            k += 2
            continue
          }
          var x = bestX
          var y = x - k
          let snakeStartX = x
          let snakeStartY = y
          while x < n && y < m && oldIDs[aStart + x] == newIDs[bStart + y] {
            x += 1
            y += 1
          }
          vf[offset + k] = x
          if odd {
            let c = delta - k
            if c >= -(d - 1) && c <= d - 1 {
              let bx = vb[offset + c]
              if bx <= n && x >= bx {
                midStartX = snakeStartX
                midStartY = snakeStartY
                midEndX = x
                midEndY = y
                found = true
                break
              }
            }
          }
          k += 2
        }
        if found { break }

        // Backward search on diagonals c in [-d, d] step 2 (forward diagonal k = delta - c).
        var c = -d
        while c <= d {
          let fk = delta - c
          var bestX = invalidB
          if c < d {
            let xUp = vb[offset + c + 1]
            if xUp <= n && xUp - fk >= 0 {
              bestX = xUp
            }
          }
          if c > -d {
            let xPrev = vb[offset + c - 1]
            if xPrev <= n && xPrev - 1 >= 0 && xPrev - 1 < bestX {
              bestX = xPrev - 1
            }
          }
          if bestX > n {
            vb[offset + c] = invalidB
            c += 2
            continue
          }
          var x = bestX
          var y = x - fk
          let snakeEndX = x
          let snakeEndY = y
          while x > 0 && y > 0 && oldIDs[aStart + x - 1] == newIDs[bStart + y - 1] {
            x -= 1
            y -= 1
          }
          vb[offset + c] = x
          if !odd && fk >= -d && fk <= d {
            let fx = vf[offset + fk]
            if fx >= 0 && fx >= x {
              midStartX = x
              midStartY = y
              midEndX = snakeEndX
              midEndY = snakeEndY
              found = true
              break
            }
          }
          c += 2
        }
        if found { break }
      }

      if budgetExhausted {
        histogramDiff(
          oldIDs, aStart, aEnd, newIDs, bStart, bEnd, idCount: idCount,
          removed: &removed, inserted: &inserted)
        continue
      }

      if found {
        let leftA0 = aStart
        let leftA1 = aStart + midStartX
        let leftB0 = bStart
        let leftB1 = bStart + midStartY
        let rightA0 = aStart + midEndX
        let rightA1 = aEnd
        let rightB0 = bStart + midEndY
        let rightB1 = bEnd
        let leftSize = (leftA1 - leftA0) + (leftB1 - leftB0)
        let rightSize = (rightA1 - rightA0) + (rightB1 - rightB0)
        if leftSize >= rightSize {
          if leftSize > 0 { stack.append((leftA0, leftA1, leftB0, leftB1)) }
          if rightSize > 0 { stack.append((rightA0, rightA1, rightB0, rightB1)) }
        } else {
          if rightSize > 0 { stack.append((rightA0, rightA1, rightB0, rightB1)) }
          if leftSize > 0 { stack.append((leftA0, leftA1, leftB0, leftB1)) }
        }
      } else {
        for i in aStart..<aEnd { removed[i] = true }
        for j in bStart..<bEnd { inserted[j] = true }
      }
    }
  }

  /// Histogram diff (JGit / Git `xdiff/xhistogram.c`) over dense interned
  /// token IDs, hardened against quadratic partitioning:
  /// 1. Aligns all mutually-unique anchors in a single O(U log U) patience/LIS
  ///    pass so alternating unique anchors `x1 A1 x2 A2 ... xN AN` resolve
  ///    linearithmically instead of O(N^2).
  /// 2. Breaks frequency/length ties toward the partition midpoint so repeated
  ///    low-frequency anchors split symmetrically in O(log N) depth.
  /// 3. Enforces a measurable work budget and uses an explicit worklist (O(1)
  ///    call-stack depth, pure flat arrays, Embedded Swift safe).
  private static let histogramMaxOccurrences = 64

  private static func histogramDiff(
    _ oldIDs: [Int], _ initialA0: Int, _ initialA1: Int,
    _ newIDs: [Int], _ initialB0: Int, _ initialB1: Int,
    idCount: Int,
    removed: inout [Bool],
    inserted: inout [Bool]
  ) {
    var counts = [Int](repeating: 0, count: idCount)
    var newCounts = [Int](repeating: 0, count: idCount)
    var head = [Int](repeating: -1, count: idCount)
    var nextPos = [Int](repeating: -1, count: oldIDs.count)
    var stack: [(a0: Int, a1: Int, b0: Int, b1: Int)] = [(initialA0, initialA1, initialB0, initialB1)]
    let initialSpan = (initialA1 - initialA0) + (initialB1 - initialB0)
    var workBudget = max(8_192, initialSpan * 64)

    while let range = stack.popLast() {
      var aStart = range.a0
      var aEnd = range.a1
      var bStart = range.b0
      var bEnd = range.b1
      while aStart < aEnd && bStart < bEnd && oldIDs[aStart] == newIDs[bStart] {
        aStart += 1
        bStart += 1
      }
      while aStart < aEnd && bStart < bEnd && oldIDs[aEnd - 1] == newIDs[bEnd - 1] {
        aEnd -= 1
        bEnd -= 1
      }
      if aStart >= aEnd {
        for j in bStart..<bEnd { inserted[j] = true }
        continue
      }
      if bStart >= bEnd {
        for i in aStart..<aEnd { removed[i] = true }
        continue
      }
      let span = (aEnd - aStart) + (bEnd - bStart)
      workBudget -= span
      if workBudget < 0 {
        for i in aStart..<aEnd { removed[i] = true }
        for j in bStart..<bEnd { inserted[j] = true }
        continue
      }

      // Record per-ID occurrence counts and singly-linked position list in `oldIDs[aStart..<aEnd]`.
      for i in stride(from: aEnd - 1, through: aStart, by: -1) {
        let id = oldIDs[i]
        counts[id] += 1
        nextPos[i] = head[id]
        head[id] = i
      }
      var hasCommon = false
      var uniqueAnchorCount = 0
      for j in bStart..<bEnd {
        let id = newIDs[j]
        let oldF = counts[id]
        if oldF > 0 {
          hasCommon = true
          newCounts[id] += 1
          if oldF == 1 {
            if newCounts[id] == 1 {
              uniqueAnchorCount += 1
            } else if newCounts[id] == 2 {
              uniqueAnchorCount -= 1
            }
          }
        }
      }

      if !hasCommon {
        for i in aStart..<aEnd {
          let id = oldIDs[i]
          counts[id] = 0
          head[id] = -1
        }
        for i in aStart..<aEnd { removed[i] = true }
        for j in bStart..<bEnd { inserted[j] = true }
        continue
      }

      // Fast path: align all mutually-unique anchors in one O(U log U) patience/LIS pass.
      if uniqueAnchorCount > 0 {
        var anchorOld: [Int] = []
        var anchorNew: [Int] = []
        anchorOld.reserveCapacity(uniqueAnchorCount)
        anchorNew.reserveCapacity(uniqueAnchorCount)
        for j in bStart..<bEnd {
          let id = newIDs[j]
          if counts[id] == 1 && newCounts[id] == 1 {
            anchorOld.append(head[id])
            anchorNew.append(j)
          }
        }
        // Reset touched buffers before pushing subproblems.
        for j in bStart..<bEnd { newCounts[newIDs[j]] = 0 }
        for i in aStart..<aEnd {
          let id = oldIDs[i]
          counts[id] = 0
          head[id] = -1
        }

        // Patience LIS on `anchorOld` (indices in `anchorNew` are already strictly increasing).
        let uCount = anchorOld.count
        var tailIndices: [Int] = []
        tailIndices.reserveCapacity(uCount)
        var prevAnchor = [Int](repeating: -1, count: uCount)
        for idx in 0..<uCount {
          let value = anchorOld[idx]
          var lo = 0
          var hi = tailIndices.count
          while lo < hi {
            let mid = lo + (hi - lo) / 2
            if anchorOld[tailIndices[mid]] < value {
              lo = mid + 1
            } else {
              hi = mid
            }
          }
          if lo > 0 { prevAnchor[idx] = tailIndices[lo - 1] }
          if lo == tailIndices.count {
            tailIndices.append(idx)
          } else {
            tailIndices[lo] = idx
          }
        }
        var chain: [(Int, Int)] = []
        chain.reserveCapacity(tailIndices.count)
        var cur = tailIndices[tailIndices.count - 1]
        while cur >= 0 {
          chain.append((anchorOld[cur], anchorNew[cur]))
          cur = prevAnchor[cur]
        }
        chain.reverse()

        // Emit sub-gaps between aligned unique anchors (resolving trivial 0/1-side gaps inline).
        var gaps: [(a0: Int, a1: Int, b0: Int, b1: Int)] = []
        var prevA = aStart
        var prevB = bStart
        for (ancA, ancB) in chain {
          if prevA == ancA {
            for j in prevB..<ancB { inserted[j] = true }
          } else if prevB == ancB {
            for i in prevA..<ancA { removed[i] = true }
          } else if ancA - prevA == 1 && ancB - prevB == 1 {
            if oldIDs[prevA] != newIDs[prevB] {
              removed[prevA] = true
              inserted[prevB] = true
            }
          } else {
            gaps.append((prevA, ancA, prevB, ancB))
          }
          prevA = ancA + 1
          prevB = ancB + 1
        }
        if prevA == aEnd {
          for j in prevB..<bEnd { inserted[j] = true }
        } else if prevB == bEnd {
          for i in prevA..<aEnd { removed[i] = true }
        } else if aEnd - prevA == 1 && bEnd - prevB == 1 {
          if oldIDs[prevA] != newIDs[prevB] {
            removed[prevA] = true
            inserted[prevB] = true
          }
        } else {
          gaps.append((prevA, aEnd, prevB, bEnd))
        }
        // Push the largest gap first so stack depth stays bounded.
        if !gaps.isEmpty {
          var maxIdx = 0
          var maxSize = (gaps[0].a1 - gaps[0].a0) + (gaps[0].b1 - gaps[0].b0)
          for g in 1..<gaps.count {
            let sz = (gaps[g].a1 - gaps[g].a0) + (gaps[g].b1 - gaps[g].b0)
            if sz > maxSize {
              maxSize = sz
              maxIdx = g
            }
          }
          stack.append(gaps[maxIdx])
          for g in 0..<gaps.count where g != maxIdx {
            stack.append(gaps[g])
          }
        }
        continue
      }

      // No mutually-unique anchors: select lowest-frequency common run, breaking
      // ties by longest run and then closest to the partition midpoint.
      let midA = aStart + (aEnd - aStart) / 2
      let midB = bStart + (bEnd - bStart) / 2
      var bestFreq = histogramMaxOccurrences + 1
      var bestLen = 0
      var bestDist = Int.max
      var bestA = -1
      var bestB = -1
      var j = bStart
      while j < bEnd {
        let id = newIDs[j]
        let freq = counts[id]
        if freq > 0 && freq <= histogramMaxOccurrences && freq <= bestFreq {
          var pos = head[id]
          var nextJ = j + 1
          while pos >= 0 {
            workBudget -= 1
            var la = pos
            var lb = j
            var minFreq = freq
            while la > aStart && lb > bStart && oldIDs[la - 1] == newIDs[lb - 1] {
              la -= 1
              lb -= 1
              let f = counts[oldIDs[la]]
              if f < minFreq { minFreq = f }
            }
            var ra = pos + 1
            var rb = j + 1
            while ra < aEnd && rb < bEnd && oldIDs[ra] == newIDs[rb] {
              let f = counts[oldIDs[ra]]
              if f < minFreq { minFreq = f }
              ra += 1
              rb += 1
            }
            let runLen = ra - la
            let centerA = la + runLen / 2
            let centerB = lb + runLen / 2
            let dA = centerA >= midA ? centerA - midA : midA - centerA
            let dB = centerB >= midB ? centerB - midB : midB - centerB
            let dist = dA + dB
            if minFreq < bestFreq
              || (minFreq == bestFreq && runLen > bestLen)
              || (minFreq == bestFreq && runLen == bestLen && dist < bestDist)
            {
              bestFreq = minFreq
              bestLen = runLen
              bestDist = dist
              bestA = la
              bestB = lb
            }
            if rb > nextJ { nextJ = rb }
            pos = nextPos[pos]
          }
          j = nextJ
        } else {
          j += 1
        }
      }
      // Reset only touched IDs so buffer clearing stays O(aEnd - aStart + bEnd - bStart).
      for j in bStart..<bEnd { newCounts[newIDs[j]] = 0 }
      for i in aStart..<aEnd {
        let id = oldIDs[i]
        counts[id] = 0
        head[id] = -1
      }
      if bestLen > 0 {
        let leftA0 = aStart
        let leftA1 = bestA
        let leftB0 = bStart
        let leftB1 = bestB
        let rightA0 = bestA + bestLen
        let rightA1 = aEnd
        let rightB0 = bestB + bestLen
        let rightB1 = bEnd
        let leftSize = (leftA1 - leftA0) + (leftB1 - leftB0)
        let rightSize = (rightA1 - rightA0) + (rightB1 - rightB0)
        // Push the larger subproblem first so stack depth stays O(log N).
        if leftSize >= rightSize {
          if leftSize > 0 { stack.append((leftA0, leftA1, leftB0, leftB1)) }
          if rightSize > 0 { stack.append((rightA0, rightA1, rightB0, rightB1)) }
        } else {
          if rightSize > 0 { stack.append((rightA0, rightA1, rightB0, rightB1)) }
          if leftSize > 0 { stack.append((leftA0, leftA1, leftB0, leftB1)) }
        }
      } else {
        // Every common element exceeded `histogramMaxOccurrences`; finish cleanly.
        for i in aStart..<aEnd { removed[i] = true }
        for j in bStart..<bEnd { inserted[j] = true }
      }
    }
  }

  /// Within adjacent delete+insert markup runs, aligns tokens using `edits`
  /// over tag-form keys (so identical tokens and same-element opening or
  /// self-closing tags pair in order even when another tag is inserted or
  /// removed between them), refining matched tag pairs by their inner tokens
  /// so attribute-only changes (such as `xml:id`, `facs`, or `points`)
  /// highlight only what changed rather than the entire tag.
  static func refineTagPairs(_ input: [(Operation, String)]) -> [(Operation, String)] {
    var out: [(Operation, String)] = []
    var i = 0
    func key(of token: String) -> [UInt8] {
      if let form = tagForm(token) {
        switch form {
        case .start(let name): return [1] + name
        case .selfClosing(let name): return [2] + name
        }
      }
      return [0] + Array(token.utf8)
    }
    func appendRefined(_ old: String, _ new: String) {
      if same(old, new) {
        out.append((.equal, old))
      } else {
        out += operations(old: old, new: new, markup: false)
      }
    }
    while i < input.count {
      if input[i].0 == .delete, i + 1 < input.count, input[i + 1].0 == .insert {
        let delTokens = markupTokens(input[i].1)
        let insTokens = markupTokens(input[i + 1].1)
        let delKeys = delTokens.map(key(of:))
        let insKeys = insTokens.map(key(of:))
        let script = edits(old: delKeys, new: insKeys)
        var matchedAny = false
        for step in script {
          if case .keep = step {
            matchedAny = true
            break
          }
        }
        if matchedAny {
          var pendingDel: [String] = []
          var pendingIns: [String] = []
          func flushPending() {
            if !pendingDel.isEmpty {
              out.append((.delete, join(pendingDel)))
              pendingDel = []
            }
            if !pendingIns.isEmpty {
              out.append((.insert, join(pendingIns)))
              pendingIns = []
            }
          }
          for step in script {
            switch step {
            case .keep(let oldIdx, let newIdx):
              flushPending()
              appendRefined(delTokens[oldIdx], insTokens[newIdx])
            case .delete(let oldIdx):
              pendingDel.append(delTokens[oldIdx])
            case .insert(let newIdx):
              pendingIns.append(insTokens[newIdx])
            }
          }
          flushPending()
          i += 2
          continue
        }
      }
      out.append(input[i])
      i += 1
    }
    return out
  }

  static func tagKind(_ token: String) -> TagKind {
    let bytes = Array(token.utf8)
    guard bytes.count >= 3, bytes[0] == 0x3C, bytes[bytes.count - 1] == 0x3E else { return .other }
    // `<!…>`, `<?…>`, `<…/>`.
    if bytes[1] == 0x21 || bytes[1] == 0x3F || bytes[bytes.count - 2] == 0x2F { return .other }
    let closing = bytes[1] == 0x2F
    var name: [UInt8] = []
    for byte in bytes[(closing ? 2 : 1)..<(bytes.count - 1)] {
      if byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D || byte == 0x2F { break }
      name.append(byte)
    }
    guard !name.isEmpty else { return .other }
    return closing ? .end(name) : .start(name)
  }

  /// Whether a run of tokens is balanced XML: every start tag in it closed
  /// in it, in order, and every end tag in it opened in it.
  static func balanced(_ run: [String]) -> Bool {
    balanced(run.map(tagKind)[...])
  }

  static func balanced(_ kinds: ArraySlice<TagKind>) -> Bool {
    var open: [[UInt8]] = []
    for kind in kinds {
      switch kind {
      case .start(let name): open.append(name)
      case .end(let name):
        guard let last = open.last, last == name else { return false }
        open.removeLast()
      case .other: break
      }
    }
    return open.isEmpty
  }

  static func same(_ x: String, _ y: String) -> Bool {
    Array(x.utf8) == Array(y.utf8)
  }

  /// Each insertion or deletion standing alone between two equalities,
  /// slid by whole tokens to the earliest place where it is balanced XML;
  /// left where it was if none is.
  static func balancedSlides(_ input: [(Operation, String)]) -> [(Operation, String)] {
    var diffs = input
    var index = 0
    while index < diffs.count {
      let operation = diffs[index].0
      let before = index > 0 ? diffs[index - 1] : nil
      let after = index + 1 < diffs.count ? diffs[index + 1] : nil
      let alone =
        operation != .equal && (before == nil || before!.0 == .equal) && (after == nil || after!.0 == .equal)
      guard alone else {
        index += 1
        continue
      }
      if let before, hasUnclosedTag(before.1) {
        index += 1
        continue
      }
      let editUTF8 = diffs[index].1.utf8
      guard !editUTF8.isEmpty else {
        index += 1
        continue
      }
      let canLeft = before.map { $0.1.utf8.last == editUTF8.last } ?? false
      let canRight = after.map { $0.1.utf8.first == editUTF8.first } ?? false
      guard canLeft || canRight else {
        index += 1
        continue
      }
      let left = before.map { markupTokens($0.1) } ?? []
      let edit = markupTokens(diffs[index].1)
      let right = after.map { markupTokens($0.1) } ?? []
      // The whole stretch the edit can move in: its left equality, itself,
      // its right one; each place an offset into it.
      let stretch = left + edit + right
      let length = edit.count
      var lowest = left.count
      while lowest > 0 && same(stretch[lowest - 1], stretch[lowest - 1 + length]) { lowest -= 1 }
      var highest = left.count
      while highest + length < stretch.count && same(stretch[highest], stretch[highest + length]) { highest += 1 }
      var chosen: Int? = nil
      if highest > lowest || (highest == lowest && lowest != left.count) {
        let sliceStart = lowest
        let sliceEnd = highest + length
        let kinds = stretch[sliceStart..<sliceEnd].map(tagKind)
        var start = lowest
        while start <= highest && chosen == nil {
          if balanced(kinds[(start - sliceStart)..<(start - sliceStart + length)]) { chosen = start }
          start += 1
        }
      }
      guard let place = chosen, place != left.count else {
        index += 1
        continue
      }
      let newLeft = join(Array(stretch[0..<place]))
      let newEdit = join(Array(stretch[place..<(place + length)]))
      let newRight = join(Array(stretch[(place + length)...]))
      var replacement: [(Operation, String)] = []
      if !newLeft.utf8.isEmpty { replacement.append((.equal, newLeft)) }
      replacement.append((operation, newEdit))
      if !newRight.utf8.isEmpty { replacement.append((.equal, newRight)) }
      let from = before == nil ? index : index - 1
      let to = after == nil ? index : index + 1
      diffs.replaceSubrange(from...to, with: replacement)
      index = from + replacement.count - (!newRight.utf8.isEmpty ? 1 : 0)
    }
    return merged(diffs)
  }

  /// What a character is to the tokenizer, by the Unicode blocks that hold
  /// it—no Unicode tables, which Embedded Swift does not carry: white space
  /// (ASCII's, NBSP/NEL, Ogham space, General Punctuation and CJK spaces);
  /// punctuation (ASCII's, Latin-1's, the General Punctuation, Supplemental
  /// Punctuation, CJK Symbols and Punctuation, minus/small/fullwidth dashes,
  /// and the mathematical white brackets ⟦⟧ blocks); every other character a word's.
  enum CharacterClass {
    case space, word, punctuation

    init(_ value: UInt32) {
      switch value {
      case 0x20, 0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x85, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029,
        0x202F, 0x205F, 0x3000:
        self = .space
      // Letters, digits, the underscore.
      case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x5F: self = .word
      case 0x21...0x7E: self = .punctuation
      // Latin-1: ¡ « » ¿ § ¶ · and the rest of its punctuation and signs.
      case 0xA1, 0xA7, 0xAB, 0xB6, 0xB7, 0xBB, 0xBF, 0xD7, 0xF7: self = .punctuation
      // General Punctuation (dashes, quotes, ellipsis, primes…), its
      // format characters (zero-width joiners) aside, plus minus & dash variants.
      case 0x2010...0x2027, 0x2030...0x205E, 0x2212, 0xFE58, 0xFE63, 0xFF0D: self = .punctuation
      case 0x2E00...0x2E7F, 0x3001...0x3003, 0x3008...0x3011, 0x3014...0x301F, 0x27E6...0x27EF: self = .punctuation
      default: self = .word
      }
    }

    func continues(_ other: CharacterClass) -> Bool {
      switch (self, other) {
      case (.space, .space), (.word, .word): return true
      default: return false
      }
    }
  }

  /// Whether a text is white space alone.
  public static func isSpace(_ text: String) -> Bool {
    for scalar in text.unicodeScalars {
      guard case .space = CharacterClass(scalar.value) else { return false }
    }
    return true
  }

  /// A run of the edit script: something kept, or one change—what it took
  /// out and what it put in, by index.
  enum Group {
    case keep(old: Int, new: Int)
    case change(removed: [Int], added: [Int])
  }

  static func groups(_ script: [Edit]) -> [Group] {
    var out: [Group] = []
    var removed: [Int] = []
    var added: [Int] = []
    func flushChange() {
      if !removed.isEmpty || !added.isEmpty {
        out.append(.change(removed: removed, added: added))
        removed.removeAll(keepingCapacity: true)
        added.removeAll(keepingCapacity: true)
      }
    }
    for edit in script {
      switch edit {
      case .keep(let i, let j):
        flushChange()
        out.append(.keep(old: i, new: j))
      case .delete(let i):
        removed.append(i)
      case .insert(let j):
        added.append(j)
      }
    }
    flushChange()
    return out
  }

  static func join(_ parts: [String], separator: String = "") -> String {
    guard !parts.isEmpty else { return "" }
    var total = separator.utf8.count * (parts.count - 1)
    for part in parts { total += part.utf8.count }
    var out = ""
    out.reserveCapacity(total)
    for (index, part) in parts.enumerated() {
      if index > 0 { out += separator }
      out += part
    }
    return out
  }

  /// Appends a segment, joining it to the last one when they share a fate.
  /// An empty segment is dropped.
  static func append(_ segment: DiffSegment, to segments: inout [DiffSegment]) {
    let text = segment.text
    guard !text.utf8.isEmpty else { return }
    if !segments.isEmpty {
      let last = segments.removeLast()
      switch (last, segment) {
      case (.unchanged(var a), .unchanged):
        a.append(text)
        segments.append(.unchanged(a))
        return
      case (.changed(var a), .changed):
        a.append(text)
        segments.append(.changed(a))
        return
      default:
        segments.append(last)
      }
    }
    segments.append(segment)
  }

  /// Appends a non-negative integer as an unambiguous self-delimiting unsigned
  /// LEB128 varint (Embedded Swift safe).
  private static func appendVarint(_ value: Int, to bytes: inout [UInt8]) {
    var n = UInt64(value)
    while n >= 0x80 {
      bytes.append(UInt8(n & 0x7F) | 0x80)
      n >>= 7
    }
    bytes.append(UInt8(n))
  }

  /// Appends a UTF-8 string prefixed by its exact byte length so arbitrary
  /// control characters or delimiters inside strings can never collide.
  private static func appendLengthPrefixed(_ string: String, to bytes: inout [UInt8]) {
    let utf8 = string.utf8
    appendVarint(utf8.count, to: &bytes)
    bytes.append(contentsOf: utf8)
  }

  // MARK: - Rendered text

  /// A stretch of one rendered line set one way, or something that stands
  /// whole in it.
  public struct Token: Sendable {
    public enum Kind: Sendable {
      /// Words and the spaces between them, set as `style` says.
      case text
      /// Atomic: a formula is compared and shown whole.
      case formula
      /// A drawn region; its text is its caption, its style its region.
      case figure
    }

    public let kind: Kind
    public let text: String
    /// How it is set—"italic", "sub"—in a stable order.
    public let style: [String]

    public init(kind: Kind = .text, text: String, style: [String] = []) {
      self.kind = kind
      self.text = text
      self.style = style
    }

    func appendKey(to bytes: inout [UInt8]) {
      switch kind {
      case .text: bytes.append(1)
      case .formula: bytes.append(2)
      case .figure: bytes.append(3)
      }
      DiffEngine.appendVarint(style.count, to: &bytes)
      for name in style {
        DiffEngine.appendLengthPrefixed(name, to: &bytes)
      }
      DiffEngine.appendLengthPrefixed(text, to: &bytes)
    }

    var key: [UInt8] {
      var bytes: [UInt8] = []
      appendKey(to: &bytes)
      return bytes
    }
  }

  /// One line of rendered text: its runs, whether it opens a block—a
  /// paragraph, a verse line, a heading—rather than following a line break,
  /// and the part it plays: "heading", "stage", "forme-header", "page".
  public struct RenderedLine: Sendable {
    public let tokens: [Token]
    public let opensBlock: Bool
    public let role: String

    public init(tokens: [Token], opensBlock: Bool = true, role: String = "") {
      self.tokens = tokens
      self.opensBlock = opensBlock
      self.role = role
    }

    /// What it reads, without its formatting.
    public var text: String {
      var out = ""
      for token in tokens { out.append(token.text) }
      return out
    }

    var hasFigure: Bool {
      tokens.contains { token in
        if case .figure = token.kind { return true }
        return false
      }
    }

    /// Byte-exact length-prefixed encoding of every `.figure` token's geometry
    /// (`style`), compared to verify whether figure regions actually changed.
    var figureGeometryKey: [UInt8] {
      var figureCount = 0
      for token in tokens {
        if case .figure = token.kind { figureCount += 1 }
      }
      var bytes: [UInt8] = []
      DiffEngine.appendVarint(figureCount, to: &bytes)
      for token in tokens {
        guard case .figure = token.kind else { continue }
        DiffEngine.appendVarint(token.style.count, to: &bytes)
        for name in token.style {
          DiffEngine.appendLengthPrefixed(name, to: &bytes)
        }
      }
      return bytes
    }

    var bodyKey: [UInt8] {
      var bytes: [UInt8] = []
      DiffEngine.appendLengthPrefixed(role, to: &bytes)
      DiffEngine.appendVarint(tokens.count, to: &bytes)
      for token in tokens { token.appendKey(to: &bytes) }
      return bytes
    }

    var key: [UInt8] { [opensBlock ? 1 : 0] + bodyKey }
  }

  // MARK: - Characters

  /// Whether two different texts would be read as the same: canonically
  /// equivalent spellings, or dashes, quotes and spaces of one family.
  public static func looksAlike(_ a: String, _ b: String) -> Bool {
    guard Array(a.utf8) != Array(b.utf8) else { return false }
    #if SERVER
      // Swift compares strings by canonical equivalence: a precomposed letter
      // equals its decomposed spelling here and nowhere else in this file.
      if a == b { return true }
    #endif
    return skeleton(a) == skeleton(b)
  }

  static func skeleton(_ text: String) -> [UInt32] {
    text.unicodeScalars.map { scalar in
      switch scalar.value {
      case 0x2D, 0x2010...0x2015, 0x2212, 0xFE58, 0xFE63, 0xFF0D: return 0x2D
      case 0x27, 0x2018, 0x2019, 0x201B, 0x02BC, 0x2032: return 0x27
      case 0x22, 0x201C, 0x201D, 0x201F, 0x2033: return 0x22
      case 0x20, 0xA0, 0x1680, 0x2000...0x200A, 0x202F, 0x205F, 0x3000: return 0x20
      default: return scalar.value
      }
    }
  }

  static func withoutSpaces(_ text: String) -> [UInt8] {
    let bytes = Array(text.utf8)
    let count = bytes.count
    var out: [UInt8] = []
    out.reserveCapacity(count)
    var i = 0
    while i < count {
      let next = nextGraphemeClusterEnd(in: bytes, from: i)
      if case .space = clusterClass(in: bytes, from: i, to: next) {
        i = next
        continue
      }
      out.append(contentsOf: bytes[i..<next])
      i = next
    }
    return out
  }
}
