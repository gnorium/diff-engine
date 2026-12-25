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
  public static func edits(old: [[UInt8]], new: [[UInt8]]) -> [Edit] {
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
      // hash table so Myers compares integers instead of byte arrays.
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
      histogramDiff(
        oldIDs, 0, oldMidCount, newIDs, 0, newMidCount, idCount: unique.count,
        removed: &removed, inserted: &inserted)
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
    for edit in edits(old: keys.0, new: keys.1) {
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
  /// sorted: what `likeness` counts in common.
  static func bag(_ text: String, markup: Bool) -> [UInt64] {
    var out: [UInt64] = []
    for token in tokens(text) where !isSpace(token) {
      var hash: UInt64 = 0xcbf2_9ce4_8422_2325
      for byte in token.utf8 {
        hash ^= UInt64(byte)
        hash = hash &* 0x0000_0100_0000_01B3
      }
      out.append(hash)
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
  /// where more than twice the context stands unchanged.
  public static func hunks<C: Sendable>(_ lines: [Line<C>], context: Int) -> [[Line<C>]] {
    let context = max(0, context)
    var shown = [Bool](repeating: false, count: lines.count)
    for (index, line) in lines.enumerated() where line.isChange {
      let from = index > context ? index - context : 0
      let (sum, overflow) = index.addingReportingOverflow(context)
      let to = overflow ? lines.count - 1 : min(lines.count - 1, sum)
      for k in from...to { shown[k] = true }
    }
    var out: [[Line<C>]] = []
    var current: [Line<C>] = []
    for (index, line) in lines.enumerated() {
      if shown[index] {
        current.append(line)
      } else if !current.isEmpty {
        out.append(current)
        current = []
      }
    }
    if !current.isEmpty { out.append(current) }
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
    for edit in edits(old: a.map { Array($0.utf8) }, new: b.map { Array($0.utf8) }) {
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
    guard !number.isEmpty else { return [] }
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

  /// Words, runs of white space, and each punctuation mark on its own—so
  /// a change of one tag's attribute is a change of that value, not of the
  /// whole tag, and a dash closed up ("a — b" → "a—b") is a change of the
  /// spaces around it. Read by Unicode scalar (`CharacterClass`).
  public static func tokens(_ text: String) -> [String] {
    let bytes = Array(text.utf8)
    let count = bytes.count
    guard count > 0 else { return [] }
    var out: [String] = []
    var runStart = -1
    var currentClass = CharacterClass.word
    var i = 0
    while i < count {
      let kind: CharacterClass
      let next: Int
      if let decoded = decodeUTF8Scalar(bytes, at: i) {
        kind = CharacterClass(decoded.scalar)
        next = decoded.next
      } else {
        kind = .word
        next = i + 1
      }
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

  /// Histogram diff (JGit / Git `xdiff/xhistogram.c`) over dense interned
  /// token IDs: trims common prefix/suffix, anchors on the lowest-frequency
  /// common element (up to `histogramMaxOccurrences`, breaking ties by the
  /// longest contiguous matching run), and subdivides iteratively using an
  /// explicit worklist (pushing the larger partition first so stack depth is
  /// O(log N) and call-stack depth is O(1) for WASM safety). Reuses occurrence
  /// buffers across partitions, resetting only touched IDs in O(oldLen).
  /// Falls back to Myers (`CollectionDifference`) when every common line
  /// exceeds the frequency cap. Pure flat arrays—no hashing, Embedded Swift safe.
  private static let histogramMaxOccurrences = 64

  private static func histogramDiff(
    _ oldIDs: [Int], _ initialA0: Int, _ initialA1: Int,
    _ newIDs: [Int], _ initialB0: Int, _ initialB1: Int,
    idCount: Int,
    removed: inout [Bool],
    inserted: inout [Bool]
  ) {
    var counts = [Int](repeating: 0, count: idCount)
    var head = [Int](repeating: -1, count: idCount)
    var nextPos = [Int](repeating: -1, count: oldIDs.count)
    var stack: [(a0: Int, a1: Int, b0: Int, b1: Int)] = [(initialA0, initialA1, initialB0, initialB1)]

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
      // Record per-ID occurrence count and singly-linked position list in `oldIDs[aStart..<aEnd]`.
      for i in stride(from: aEnd - 1, through: aStart, by: -1) {
        let id = oldIDs[i]
        counts[id] += 1
        nextPos[i] = head[id]
        head[id] = i
      }
      var bestFreq = histogramMaxOccurrences + 1
      var bestLen = 0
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
            if minFreq < bestFreq || (minFreq == bestFreq && runLen > bestLen) {
              bestFreq = minFreq
              bestLen = runLen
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
      // Reset only touched IDs so buffer clearing stays O(aEnd - aStart).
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
        let oldSlice = Array(oldIDs[aStart..<aEnd])
        let newSlice = Array(newIDs[bStart..<bEnd])
        for change in newSlice.difference(from: oldSlice) {
          switch change {
          case .remove(let offset, _, _): removed[aStart + offset] = true
          case .insert(let offset, _, _): inserted[bStart + offset] = true
          }
        }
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

    var key: [UInt8] {
      var bytes: [UInt8]
      switch kind {
      case .text: bytes = [1]
      case .formula: bytes = [2]
      case .figure: bytes = [3]
      }
      for (index, name) in style.enumerated() {
        if index > 0 { bytes.append(0x1E) }
        bytes.append(contentsOf: Array(name.utf8))
      }
      bytes.append(0x1F)
      bytes.append(contentsOf: Array(text.utf8))
      bytes.append(0x1D)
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
      for token in tokens { out += token.text }
      return out
    }

    var hasFigure: Bool {
      tokens.contains { token in
        if case .figure = token.kind { return true }
        return false
      }
    }

    /// Byte-exact encoding of every `.figure` token's geometry (`style`),
    /// compared to verify whether figure regions actually changed.
    var figureGeometryKey: [UInt8] {
      var bytes: [UInt8] = []
      for token in tokens {
        guard case .figure = token.kind else { continue }
        for (index, name) in token.style.enumerated() {
          if index > 0 { bytes.append(0x1E) }
          bytes.append(contentsOf: name.utf8)
        }
        bytes.append(0x1D)
      }
      return bytes
    }

    var bodyKey: [UInt8] {
      var bytes = Array(role.utf8)
      bytes.append(0x1C)
      for token in tokens { bytes.append(contentsOf: token.key) }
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
      if let decoded = decodeUTF8Scalar(bytes, at: i) {
        if case .space = CharacterClass(decoded.scalar) {
          i = decoded.next
          continue
        }
        out.append(contentsOf: bytes[i..<decoded.next])
        i = decoded.next
      } else {
        out.append(bytes[i])
        i += 1
      }
    }
    return out
  }
}
