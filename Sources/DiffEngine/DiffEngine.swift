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
/// would hide exactly the change a reader came to see. Pinned Unicode 16.0.0
/// integer tables in `UnicodeTables` keep the engine free of the stdlib
/// Unicode normalization tables Embedded Swift does not carry, so the same
/// code runs on the server and in the browser.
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
  /// Computes an exact minimal edit script with symmetric edit distance in
  /// linear space via exact run-length LCS (when run-compressible) and
  /// iterative Myers / Hirschberg divide-and-conquer.
  public static func edits(old: [[UInt8]], new: [[UInt8]]) -> [Edit] {
    computeEdits(old: old, new: new, useHistogram: false, bytes: { $0 })
  }

  /// Maximum combined UTF-8 byte length of a paired `(old, new)` line refined
  /// at token granularity (`refine`, `runs`). Larger pairs fall back directly
  /// to coarse whole-line removed/inserted segments before any tokenization or
  /// intern-table allocation.
  public static let maxRefinementLineBytes = 16_384

  /// Maximum combined token count across a paired `(old, new)` line refined at
  /// token granularity. Streaming tokenization aborts to coarse
  /// whole-line segments as soon as the cap is exceeded, before interning or
  /// diff tables are allocated.
  public static let maxRefinementTokensPerPair = 4_096

  /// Compact source-backed token descriptor referencing a single line's UTF-8
  /// byte buffer alongside its precomputed FNV-1a hash (zero per-token `[UInt8]`
  /// or `String` allocation during tokenization and interning).
  struct TokenSlice {
    let start: Int
    let end: Int
    let hash: UInt64
  }

  @inline(__always)
  private static func fnv1aSlice(_ bytes: [UInt8], from start: Int, to end: Int) -> UInt64 {
    var hash: UInt64 = 0xcbf2_9ce4_8422_2325
    var i = start
    while i < end {
      hash ^= UInt64(bytes[i])
      hash = hash &* 0x0000_0100_0000_01B3
      i += 1
    }
    return hash
  }

  @inline(__always)
  private static func sliceEquals(
    _ a: [UInt8], _ aStart: Int, _ aEnd: Int,
    _ b: [UInt8], _ bStart: Int, _ bEnd: Int
  ) -> Bool {
    let len = aEnd - aStart
    guard len == bEnd - bStart else { return false }
    var i = 0
    while i < len {
      if a[aStart + i] != b[bStart + i] { return false }
      i += 1
    }
    return true
  }

  /// Exact shortest edit script over source-backed `TokenSlice` descriptors
  /// referencing `oldBytes` and `newBytes` directly (zero per-token `[UInt8]`
  /// allocation during interning).
  private static func editsSlices(
    oldBytes: [UInt8],
    oldSlices: [TokenSlice],
    newBytes: [UInt8],
    newSlices: [TokenSlice]
  ) -> [Edit] {
    var prefix = 0
    let minCount = min(oldSlices.count, newSlices.count)
    while prefix < minCount {
      let a = oldSlices[prefix]
      let b = newSlices[prefix]
      guard a.hash == b.hash && sliceEquals(oldBytes, a.start, a.end, newBytes, b.start, b.end) else {
        break
      }
      prefix += 1
    }
    var suffix = 0
    let maxSuffix = min(oldSlices.count - prefix, newSlices.count - prefix)
    while suffix < maxSuffix {
      let a = oldSlices[oldSlices.count - 1 - suffix]
      let b = newSlices[newSlices.count - 1 - suffix]
      guard a.hash == b.hash && sliceEquals(oldBytes, a.start, a.end, newBytes, b.start, b.end) else {
        break
      }
      suffix += 1
    }
    let oldMidCount = oldSlices.count - prefix - suffix
    let newMidCount = newSlices.count - prefix - suffix
    if oldMidCount == 0 || newMidCount == 0 {
      return solveEdits(
        oldIDs: [], newIDs: [], idCount: 0,
        prefix: prefix, oldCount: oldSlices.count, newCount: newSlices.count, suffix: suffix,
        useHistogram: false)
    }
    struct InternEntry {
      let fromNew: Bool
      let start: Int
      let end: Int
      let hash: UInt64
    }
    let total = oldMidCount + newMidCount
    var capacity = 8
    while capacity < total * 2 { capacity *= 2 }
    let mask = capacity - 1
    var slots = [Int](repeating: -1, count: capacity)
    var unique: [InternEntry] = []
    unique.reserveCapacity(total)
    func intern(_ slice: TokenSlice, fromNew: Bool) -> Int {
      let targetBytes = fromNew ? newBytes : oldBytes
      var slot = Int(truncatingIfNeeded: slice.hash) & mask
      while true {
        let existing = slots[slot]
        if existing < 0 {
          let id = unique.count
          unique.append(
            InternEntry(fromNew: fromNew, start: slice.start, end: slice.end, hash: slice.hash))
          slots[slot] = id
          return id
        }
        let entry = unique[existing]
        if entry.hash == slice.hash {
          let entryBytes = entry.fromNew ? newBytes : oldBytes
          if sliceEquals(entryBytes, entry.start, entry.end, targetBytes, slice.start, slice.end) {
            return existing
          }
        }
        slot = (slot + 1) & mask
      }
    }
    var oldIDs: [Int] = []
    oldIDs.reserveCapacity(oldMidCount)
    for i in 0..<oldMidCount { oldIDs.append(intern(oldSlices[prefix + i], fromNew: false)) }
    var newIDs: [Int] = []
    newIDs.reserveCapacity(newMidCount)
    for j in 0..<newMidCount { newIDs.append(intern(newSlices[prefix + j], fromNew: true)) }

    return solveEdits(
      oldIDs: oldIDs, newIDs: newIDs, idCount: unique.count,
      prefix: prefix, oldCount: oldSlices.count, newCount: newSlices.count, suffix: suffix,
      useHistogram: false)
  }

  /// Heuristic histogram edit script favoring rare shared anchors, using
  /// O(N log N) patience LIS alignment of unique anchors, balanced midpoint
  /// tie-breaking, and a measurable work budget.
  static func histogramEdits(old: [[UInt8]], new: [[UInt8]]) -> [Edit] {
    computeEdits(old: old, new: new, useHistogram: true, bytes: { $0 })
  }

  private static func solveEdits(
    oldIDs: [Int],
    newIDs: [Int],
    idCount: Int,
    prefix: Int,
    oldCount: Int,
    newCount: Int,
    suffix: Int,
    useHistogram: Bool
  ) -> [Edit] {
    // One-sided changes skip interning entirely, so both ID buffers are empty.
    let oldMidCount = oldCount - prefix - suffix
    let newMidCount = newCount - prefix - suffix
    var script: [Edit] = []
    script.reserveCapacity(oldCount + newCount - prefix - suffix)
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
      var removed = [Bool](repeating: false, count: oldMidCount)
      var inserted = [Bool](repeating: false, count: newMidCount)
      if useHistogram {
        histogramDiff(
          oldIDs, 0, oldMidCount, newIDs, 0, newMidCount, idCount: idCount,
          removed: &removed, inserted: &inserted)
      } else {
        // Elements absent from the opposite sequence cannot be kept in any edit
        // script; eliminating them preserves exact shortest-edit optimality while
        // collapsing disjoint-token runs before Myers runs.
        var oldFreq = [Int](repeating: 0, count: idCount)
        var newFreq = [Int](repeating: 0, count: idCount)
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
        } else if oldMidCount + newMidCount <= 512 {
          // Preserve true token adjacency on line-sized inputs so Myers never
          // trims separators across unrelated deleted/inserted words.
          for i in 0..<oldMidCount { removed[i] = false }
          for j in 0..<newMidCount { inserted[j] = false }
          myersDiff(
            oldIDs, newIDs, idCount: idCount,
            removed: &removed, inserted: &inserted)
        } else {
          var filteredRemoved = [Bool](repeating: false, count: filteredOldIDs.count)
          var filteredInserted = [Bool](repeating: false, count: filteredNewIDs.count)
          myersDiff(
            filteredOldIDs, filteredNewIDs, idCount: idCount,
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
    let oldSuffixStart = oldCount - suffix
    let newSuffixStart = newCount - suffix
    for k in 0..<suffix {
      script.append(.keep(old: oldSuffixStart + k, new: newSuffixStart + k))
    }
    return script
  }

  /// Intern the unbounded line inputs by sorting positions. Unlike a linear
  /// probe table, a set of colliding hashes cannot force quadratic probing.
  /// The ordering is over raw bytes, including for source String.UTF8View.
  private static func computeEdits<Element, Bytes: Collection>(
    old: [Element], new: [Element], useHistogram: Bool, bytes: (Element) -> Bytes
  ) -> [Edit] where Bytes.Element == UInt8 {
    var prefix = 0
    let minCount = min(old.count, new.count)
    while prefix < minCount && bytes(old[prefix]).elementsEqual(bytes(new[prefix])) {
      prefix += 1
    }
    var suffix = 0
    while suffix < minCount - prefix
      && bytes(old[old.count - 1 - suffix]).elementsEqual(bytes(new[new.count - 1 - suffix]))
    {
      suffix += 1
    }
    let n = old.count - prefix - suffix
    let m = new.count - prefix - suffix
    if n == 0 || m == 0 {
      return solveEdits(
        oldIDs: [], newIDs: [], idCount: 0,
        prefix: prefix, oldCount: old.count, newCount: new.count, suffix: suffix,
        useHistogram: useHistogram)
    }

    func key(_ i: Int) -> Bytes {
      i < n ? bytes(old[prefix + i]) : bytes(new[prefix + (i - n)])
    }
    var oldIDs = [Int](repeating: 0, count: n)
    var newIDs = [Int](repeating: 0, count: m)
    var idCount = 0
    do {
      var order = Array(0..<(n + m))
      order.sort { key($0).lexicographicallyPrecedes(key($1)) }
      var previous = order[0]
      for i in order {
        if idCount == 0 || !key(i).elementsEqual(key(previous)) { idCount += 1 }
        if i < n {
          oldIDs[i] = idCount - 1
        } else {
          newIDs[i - n] = idCount - 1
        }
        previous = i
      }
    }
    return solveEdits(
      oldIDs: oldIDs, newIDs: newIDs, idCount: idCount,
      prefix: prefix, oldCount: old.count, newCount: new.count, suffix: suffix,
      useHistogram: useHistogram)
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
    /// All simultaneous classification notes for this line (e.g. `[.region, .spacing]`).
    public var notes: [Note]
    /// Primary note (first element of `notes`), preserving concise single-note access.
    public var note: Note? { notes.first }
    /// Whether the line break ending it changed: put in (an inserted line)
    /// or taken out (a removed one), where a change re-broke its lines.
    public var breakChanged = false

    public init(
      kind: Kind,
      content: Content,
      segments: [DiffSegment],
      oldNumber: Int?,
      newNumber: Int?,
      notes: [Note] = [],
      breakChanged: Bool = false
    ) {
      self.kind = kind
      self.content = content
      self.segments = segments
      self.oldNumber = oldNumber
      self.newNumber = newNumber
      self.notes = notes
      self.breakChanged = breakChanged
    }

    public init(
      kind: Kind,
      content: Content,
      segments: [DiffSegment],
      oldNumber: Int?,
      newNumber: Int?,
      note: Note?,
      breakChanged: Bool = false
    ) {
      self.init(
        kind: kind,
        content: content,
        segments: segments,
        oldNumber: oldNumber,
        newNumber: newNumber,
        notes: note.map { [$0] } ?? [],
        breakChanged: breakChanged)
    }

    public func hasNote(_ target: Note) -> Bool {
      for n in notes {
        switch (n, target) {
        case (.spacing, .spacing),
          (.lookalike, .lookalike),
          (.region, .region),
          (.breakKind, .breakKind):
          return true
        default:
          break
        }
      }
      return false
    }

    public var isChange: Bool {
      switch kind {
      case .unchanged: return false
      case .removed, .inserted: return true
      }
    }
  }

  /// What parts a changed line from the line it replaced, when it is nothing
  /// a reader could see.
  public enum Note: Sendable, Equatable {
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

  private static func hasPairedChange(_ script: [Edit]) -> Bool {
    var sawDelete = false
    var sawInsert = false
    for edit in script {
      switch edit {
      case .keep:
        sawDelete = false
        sawInsert = false
      case .delete:
        if sawInsert { sawInsert = false }
        sawDelete = true
      case .insert:
        if sawDelete { return true }
        sawInsert = true
      }
    }
    return false
  }

  /// Two source texts, line by line. `markup` for XML (TEI): within a
  /// line its tags are tokens whole, and a change that can slide is put
  /// where it is balanced XML (`refine`). XML lexical spans are identified
  /// across each complete source before line comparison so multiline quoted
  /// attributes, comments, and CDATA sections preserve state across lines.
  public static func lines(old: String, new: String, markup: Bool = false) -> [Line<String>] {
    let oldBytes = Array(old.utf8)
    let newBytes = Array(new.utf8)
    let (a, oldRanges) = splitLinesWithRanges(oldBytes)
    let (b, newRanges) = splitLinesWithRanges(newBytes)
    let script = computeEdits(old: a, new: b, useHistogram: false, bytes: { $0.utf8 })
    let oldLex: MarkupLexicon?
    let newLex: MarkupLexicon?
    if markup && hasPairedChange(script) {
      oldLex = MarkupLexicon(oldBytes)
      newLex = MarkupLexicon(newBytes)
    } else {
      oldLex = nil
      newLex = nil
    }
    return unified(
      a, b, script: script,
      text: { $0 }, pairText: { $0 }, markup: markup,
      reflowSpacingEqual: { oldFirst, oldLast, newFirst, newLast, before, after in
        guard withoutSpacesEqual(before, after) else { return false }
        if !markup { return true }
        guard let oldLex, let newLex else { return false }
        let oldRange = oldRanges[oldFirst].lowerBound..<oldRanges[oldLast].upperBound
        let newRange = newRanges[newFirst].lowerBound..<newRanges[newLast].upperBound
        return MarkupLexicon.spacingEqual(oldLex, oldRange, newLex, newRange)
      },
      canReflow: { _, _ in true }, refinePair: nil
    ) { oldIdx, newIdx in
      let x = a[oldIdx]
      let y = b[newIdx]
      if markup {
        if withoutSpacesEqual(x, y), let oldLex, let newLex,
          MarkupLexicon.spacingEqual(oldLex, oldRanges[oldIdx], newLex, newRanges[newIdx])
        {
          return [.spacing]
        }
        if looksAlike(x, y) { return [.lookalike] }
        return []
      }
      if let n = note(x, y, markup: false) { return [n] }
      return []
    }
  }

  /// Two rendered texts, line by line. Classifies structural changes (figure
  /// regions, block boundaries, roles, styles, formulas) independently from
  /// textual whitespace reflow and retains all simultaneous change reasons.
  public static func lines(old: [RenderedLine], new: [RenderedLine]) -> [Line<RenderedLine>] {
    unified(
      old, new,
      script: edits(old: old.map { $0.key }, new: new.map { $0.key }),
      text: { $0.text },
      pairText: { line in
        if line.hasFigure && line.text.utf8.isEmpty { return "\u{FFFC}" }
        return line.text
      },
      reflowSpacingEqual: { _, _, _, _, before, after in withoutSpacesEqual(before, after) },
      canReflow: RenderedLine.canReflow,
      formulaRanges: RenderedLine.formulaRanges,
      refinePair: refineRendered
    ) { oldIdx, newIdx in
      let x = old[oldIdx]
      let y = new[newIdx]
      var out: [Note] = []
      if x.hasFigure && y.hasFigure && x.figureGeometryKey != y.figureGeometryKey {
        out.append(.region)
      }
      let sameRole = same(x.role, y.role)
      let before = x.text
      let after = y.text
      let sameText = same(before, after)
      let textNote = sameText ? nil : note(before, after)
      if x.opensBlock != y.opensBlock {
        let breakKindMatches: Bool
        if x.bodyKey == y.bodyKey {
          breakKindMatches = true
        } else if sameRole {
          if sameText {
            breakKindMatches =
              x.nonFigureTokenStructureKey(foldLookalikes: false)
              == y.nonFigureTokenStructureKey(foldLookalikes: false)
          } else if let textNote {
            switch textNote {
            case .spacing:
              breakKindMatches =
                x.nonFigureTokenStructureKey(foldLookalikes: false)
                == y.nonFigureTokenStructureKey(foldLookalikes: false)
            case .lookalike:
              breakKindMatches =
                x.nonFigureTokenStructureKey(foldLookalikes: true)
                == y.nonFigureTokenStructureKey(foldLookalikes: true)
            case .region, .breakKind:
              breakKindMatches = false
            }
          } else {
            breakKindMatches = false
          }
        } else {
          breakKindMatches = false
        }
        if breakKindMatches {
          out.append(.breakKind)
        }
      }
      // Text-only spacing and look-alike notes apply only when role, atomic
      // formulas, and non-figure token/style structure also match, so a role
      // or formatting edit is never mislabeled as spacing or look-alike alone.
      if let textNote, sameRole, x.sameFormulas(as: y) {
        let structureMatches: Bool
        switch textNote {
        case .spacing:
          structureMatches =
            x.nonFigureTokenStructureKey(foldLookalikes: false)
            == y.nonFigureTokenStructureKey(foldLookalikes: false)
        case .lookalike:
          structureMatches =
            x.nonFigureTokenStructureKey(foldLookalikes: true)
            == y.nonFigureTokenStructureKey(foldLookalikes: true)
        case .region, .breakKind:
          structureMatches = false
        }
        if structureMatches {
          out.append(textNote)
        }
      }
      return out
    }
  }

  /// The lines of both texts in unified order, pairing each change's
  /// removed lines with its inserted ones (`pairs`), for the notes and the
  /// tokens that changed; a line past the other side's count stands whole.
  static func unified<C: Sendable>(
    _ a: [C], _ b: [C], keys: ([[UInt8]], [[UInt8]]), text: (C) -> String,
    pairText: ((C) -> String)? = nil,
    markup: Bool = false,
    canReflow: ([C], [C]) -> Bool = { _, _ in true },
    notes: (C, C) -> [Note]
  ) -> [Line<C>] {
    let script = edits(old: keys.0, new: keys.1)
    let spacingCheck: (Int, Int, Int, Int, String, String) -> Bool = { _, _, _, _, before, after in
      markup ? markupSpacingEqual(before, after) : withoutSpacesEqual(before, after)
    }
    if let pairText {
      return unified(
        a, b, script: script, text: text,
        pairText: pairText, markup: markup, reflowSpacingEqual: spacingCheck,
        canReflow: canReflow, refinePair: nil
      ) { i, j in notes(a[i], b[j]) }
    }
    return unified(
      a, b, script: script, text: text,
      pairText: text, markup: markup, reflowSpacingEqual: spacingCheck,
      canReflow: canReflow, refinePair: nil
    ) { i, j in notes(a[i], b[j]) }
  }

  private static func unified<C: Sendable>(
    _ a: [C], _ b: [C], script: [Edit], text: (C) -> String,
    pairText: (C) -> String,
    markup: Bool = false,
    reflowSpacingEqual: (Int, Int, Int, Int, String, String) -> Bool,
    canReflow: ([C], [C]) -> Bool,
    formulaRanges: ([C]) -> [Range<Int>] = { _ in [] },
    refinePair: ((C, C) -> (old: [DiffSegment], new: [DiffSegment]))?,
    notes: (Int, Int) -> [Note]
  ) -> [Line<C>] {
    var out: [Line<C>] = []
    var removed: [Int] = []
    var added: [Int] = []
    func flush() {
      guard !removed.isEmpty || !added.isEmpty else { return }
      if removed.isEmpty || added.isEmpty {
        for i in removed {
          out.append(Line(
            kind: .removed, content: a[i], segments: [.changed(text(a[i]))],
            oldNumber: i + 1, newNumber: nil))
        }
        for j in added {
          out.append(Line(
            kind: .inserted, content: b[j], segments: [.changed(text(b[j]))],
            oldNumber: nil, newNumber: j + 1))
        }
        removed = []
        added = []
        return
      }
      if let block = reflowed() {
        out += block
        removed = []
        added = []
        return
      }
      var oldNotes = [[Note]](repeating: [], count: removed.count)
      var newNotes = [[Note]](repeating: [], count: added.count)
      var oldSegments = removed.map { [DiffSegment.changed(text(a[$0]))] }
      var newSegments = added.map { [DiffSegment.changed(text(b[$0]))] }
      for (k, l) in pairs(removed.map { pairText(a[$0]) }, added.map { pairText(b[$0]) }, markup: markup) {
        let n = notes(removed[k], added[l])
        oldNotes[k] = n
        newNotes[l] = n
        let pair: (old: [DiffSegment], new: [DiffSegment])
        if let refinePair {
          pair = refinePair(a[removed[k]], b[added[l]])
        } else {
          pair = refine(old: text(a[removed[k]]), new: text(b[added[l]]), markup: markup)
        }
        oldSegments[k] = pair.old
        newSegments[l] = pair.new
      }
      for (k, i) in removed.enumerated() {
        out.append(
          Line(
            kind: .removed, content: a[i], segments: oldSegments[k], oldNumber: i + 1, newNumber: nil,
            notes: oldNotes[k]))
      }
      for (k, j) in added.enumerated() {
        out.append(
          Line(
            kind: .inserted, content: b[j], segments: newSegments[k], oldNumber: nil, newNumber: j + 1,
            notes: newNotes[k]))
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
      // Include inserted LF separators before materializing large blank blocks.
      guard removed.count - 1 <= maxRefinementLineBytes,
        added.count - 1 <= maxRefinementLineBytes - (removed.count - 1)
      else { return nil }
      var combinedBytes = (removed.count - 1) + (added.count - 1)
      for idx in removed {
        let (sum, ov) = combinedBytes.addingReportingOverflow(text(a[idx]).utf8.count)
        if ov || sum > maxRefinementLineBytes { return nil }
        combinedBytes = sum
      }
      for idx in added {
        let (sum, ov) = combinedBytes.addingReportingOverflow(text(b[idx]).utf8.count)
        if ov || sum > maxRefinementLineBytes { return nil }
        combinedBytes = sum
      }
      let before = join(removed.map { text(a[$0]) }, separator: "\n")
      let after = join(added.map { text(b[$0]) }, separator: "\n")
      // The same text, changed only in how it is set (its style, a
      // figure's region, the kind of break): the pairs say how.
      guard !same(before, after) else { return nil }
      guard
        reflowSpacingEqual(
          removed[0], removed[removed.count - 1], added[0], added[added.count - 1], before, after)
      else {
        return nil
      }
      let removedItems = removed.map { a[$0] }
      let addedItems = added.map { b[$0] }
      guard canReflow(removedItems, addedItems) else { return nil }
      let pair: (old: [DiffSegment], new: [DiffSegment])
      if markup {
        // Comments, CDATA and declarations remain atomic even when only
        // their internal whitespace changed.
        pair = refine(old: before, new: after, markup: true)
      } else {
        let oldBytes = Array(before.utf8)
        let newBytes = Array(after.utf8)
        let oldSpaces = spacingRuns(oldBytes, formulas: formulaRanges(removedItems))
        let newSpaces = spacingRuns(newBytes, formulas: formulaRanges(addedItems))
        pair = (markSpacing(oldBytes, oldSpaces, against: newBytes, newSpaces),
                markSpacing(newBytes, newSpaces, against: oldBytes, oldSpaces))
      }
      let oldLines = Self.split(pair.old)
      let newLines = Self.split(pair.new)
      guard oldLines.count == removed.count, newLines.count == added.count else { return nil }
      var block: [Line<C>] = []
      for (k, i) in removed.enumerated() {
        var line = Line(
          kind: .removed, content: a[i], segments: oldLines[k].segments, oldNumber: i + 1, newNumber: nil,
          notes: [.spacing])
        line.breakChanged = oldLines[k].breakChanged
        block.append(line)
      }
      for (k, j) in added.enumerated() {
        var line = Line(
          kind: .inserted, content: b[j], segments: newLines[k].segments, oldNumber: nil, newNumber: j + 1,
          notes: [.spacing])
        line.breakChanged = newLines[k].breakChanged
        block.append(line)
      }
      return block
    }
    for edit in script {
      switch edit {
      case .keep(let i, let j):
        flush()
        out.append(
          Line(
            kind: .unchanged, content: a[i], segments: [.unchanged(text(a[i]))], oldNumber: i + 1,
            newNumber: j + 1, notes: []))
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
  /// too large to align (over `alignable` pairs of lines or over
  /// `alignableTokenWork` worst-case token comparisons) is paired k-th
  /// with k-th throughout.
  static func pairs(_ removed: [String], _ added: [String], markup: Bool) -> [(Int, Int)] {
    guard !removed.isEmpty, !added.isEmpty else { return [] }
    var anchors: [(Int, Int)] = []
    if removed.count <= alignable / added.count, removed.count > 1 || added.count > 1 {
      let maxOldTokens = min(alignableBagTokens, alignableTokenWork / added.count)
      let maxNewTokens = min(alignableBagTokens, alignableTokenWork / removed.count)
      var oldBags: [[UInt64]] = []
      var newBags: [[UInt64]] = []
      var withinBudget = true
      var oldTokenTotal = 0
      oldBags.reserveCapacity(removed.count)
      for line in removed {
        let remaining = maxOldTokens - oldTokenTotal
        guard remaining >= 0,
          let lineBag = bagSlices(line, markup: markup, maxTokens: remaining)
        else {
          withinBudget = false
          break
        }
        oldTokenTotal += lineBag.count
        oldBags.append(lineBag)
      }
      var newTokenTotal = 0
      if withinBudget {
        newBags.reserveCapacity(added.count)
        for line in added {
          let remaining = maxNewTokens - newTokenTotal
          guard remaining >= 0,
            let lineBag = bagSlices(line, markup: markup, maxTokens: remaining)
          else {
            withinBudget = false
            break
          }
          newTokenTotal += lineBag.count
          newBags.append(lineBag)
        }
      }
      if withinBudget {
        let (w1, ov1) = oldTokenTotal.multipliedReportingOverflow(by: added.count)
        let (w2, ov2) = newTokenTotal.multipliedReportingOverflow(by: removed.count)
        let (totalWork, ov3) = w1.addingReportingOverflow(w2)
        if !ov1 && !ov2 && !ov3 && totalWork <= alignableTokenWork {
          let (oldSkeletonID, newSkeletonID) = canonicalSkeletonIDs(removed, added)
          let width = added.count + 1
          var exactScore = [Double](repeating: 0, count: (removed.count + 1) * width)
          var skeletonScore = [Int](repeating: 0, count: (removed.count + 1) * width)
          var like = [Double](repeating: 0, count: removed.count * added.count)
          for i in 0..<removed.count {
            for j in 0..<added.count {
              like[i * added.count + j] = likeness(oldBags[i], newBags[j])
            }
          }
          for i in 1...removed.count {
            for j in 1...added.count {
              let upIdx = (i - 1) * width + j
              let leftIdx = i * width + j - 1
              var bestExact = exactScore[upIdx]
              var bestSkeleton = skeletonScore[upIdx]
              if exactScore[leftIdx] > bestExact
                || (exactScore[leftIdx] == bestExact && skeletonScore[leftIdx] > bestSkeleton)
              {
                bestExact = exactScore[leftIdx]
                bestSkeleton = skeletonScore[leftIdx]
              }
              let together = like[(i - 1) * added.count + j - 1]
              let skelBonus =
                (oldSkeletonID[i - 1] >= 0 && oldSkeletonID[i - 1] == newSkeletonID[j - 1]) ? 1 : 0
              if together > 0 || skelBonus > 0 {
                let diagIdx = (i - 1) * width + j - 1
                let candExact = exactScore[diagIdx] + together
                let candSkeleton = skeletonScore[diagIdx] + skelBonus
                if candExact > bestExact
                  || (candExact == bestExact && candSkeleton > bestSkeleton)
                {
                  bestExact = candExact
                  bestSkeleton = candSkeleton
                }
              }
              exactScore[i * width + j] = bestExact
              skeletonScore[i * width + j] = bestSkeleton
            }
          }
          var i = removed.count
          var j = added.count
          while i > 0 && j > 0 {
            let curIdx = i * width + j
            let diagIdx = (i - 1) * width + j - 1
            let upIdx = (i - 1) * width + j
            let together = like[(i - 1) * added.count + j - 1]
            let skelBonus =
              (oldSkeletonID[i - 1] >= 0 && oldSkeletonID[i - 1] == newSkeletonID[j - 1]) ? 1 : 0
            if (together > 0 || skelBonus > 0)
              && exactScore[curIdx] == exactScore[diagIdx] + together
              && skeletonScore[curIdx] == skeletonScore[diagIdx] + skelBonus
            {
              anchors.append((i - 1, j - 1))
              i -= 1
              j -= 1
            } else if exactScore[curIdx] == exactScore[upIdx]
              && skeletonScore[curIdx] == skeletonScore[upIdx]
            {
              i -= 1
            } else {
              j -= 1
            }
          }
          anchors.reverse()
        }
      }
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

  /// The most worst-case token comparisons (`likeness` steps) across all
  /// removed × added line pairs aligned by `pairs`; larger changes fall back
  /// to positional k-th with k-th pairing.
  static let alignableTokenWork = 4_000_000

  /// Maximum aggregate bag tokens retained per side in `pairs` before falling
  /// back to positional pairing, preventing multi-line oversized inputs
  /// from allocating millions of hashes before DP budget checks.
  private static let alignableBagTokens = 200_000

  /// A line's tokens, white space aside, each as its bytes' FNV-1a hash,
  /// sorted: what `likeness` counts in common. When `markup` is true, tags,
  /// comments, CDATA, and PIs are tokenized via `markupTokens` (with
  /// attribute-level inner tokens scoped to each opening/self-closing element's
  /// tag form so same-element tags with edited attributes still pair cleanly
  /// while distinct tags do not share `<`/`>` punctuation).
  static func bag(_ text: String, markup: Bool) -> [UInt64] {
    bagSlices(text, markup: markup, maxTokens: Int.max) ?? []
  }

  private static func isSpaceSlice(in bytes: [UInt8], from start: Int, to end: Int) -> Bool {
    var pos = start
    while pos < end {
      guard let decoded = decodeUTF8Scalar(bytes, at: pos) else { return false }
      guard case .space = CharacterClass(decoded.scalar) else { return false }
      pos = decoded.next
    }
    return true
  }

  private static func tagFormSlice(
    in bytes: [UInt8], from start: Int, to end: Int
  ) -> (selfClosing: Bool, nameStart: Int, nameEnd: Int)? {
    guard end - start >= 3, bytes[start] == 0x3C, bytes[end - 1] == 0x3E else { return nil }
    let second = bytes[start + 1]
    if second == 0x21 || second == 0x3F || second == 0x2F { return nil }
    let selfClosing = bytes[end - 2] == 0x2F
    let limit = selfClosing ? end - 2 : end - 1
    var nameEnd = start + 1
    while nameEnd < limit {
      let b = bytes[nameEnd]
      if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D || b == 0x2F { break }
      nameEnd += 1
    }
    guard nameEnd > start + 1 else { return nil }
    return (selfClosing, start + 1, nameEnd)
  }

  /// Zero-String-allocation streaming bag builder bounded by `maxTokens`.
  /// Produces bit-identical FNV-1a token hashes to naive byte concatenation.
  private static func bagSlices(_ text: String, markup: Bool, maxTokens: Int) -> [UInt64]? {
    let fnvOffset: UInt64 = 0xcbf2_9ce4_8422_2325
    let fnvPrime: UInt64 = 0x0000_0100_0000_01B3
    @inline(__always)
    func step(_ state: UInt64, _ byte: UInt8) -> UInt64 {
      (state ^ UInt64(byte)) &* fnvPrime
    }
    @inline(__always)
    func feedSlice(_ state: UInt64, _ bytes: [UInt8], _ start: Int, _ end: Int) -> UInt64 {
      var h = state
      var i = start
      while i < end {
        h = (h ^ UInt64(bytes[i])) &* fnvPrime
        i += 1
      }
      return h
    }

    let bytes = Array(text.utf8)
    guard !bytes.isEmpty else { return [] }
    var out: [UInt64] = []

    func emitPlainTokens(from start: Int, to end: Int, prefixState: UInt64, skipTagPunct: Bool) -> Bool {
      var runStart = -1
      var currentClass = CharacterClass.word
      var i = start

      func emitToken(_ tokStart: Int, _ tokEnd: Int, _ kind: CharacterClass) -> Bool {
        if case .space = kind { return true }
        if skipTagPunct && tokEnd - tokStart == 1 {
          let b = bytes[tokStart]
          if b == 0x3C || b == 0x3E || b == 0x2F || b == 0x3D || b == 0x22 || b == 0x27 {
            return true
          }
        }
        if out.count >= maxTokens { return false }
        out.append(feedSlice(prefixState, bytes, tokStart, tokEnd))
        return true
      }

      while i < end {
        let next = nextGraphemeClusterEnd(in: bytes, from: i)
        let clampedNext = next <= end ? next : end
        let kind = clusterClass(in: bytes, from: i, to: clampedNext)
        if case .punctuation = kind {
          if runStart >= 0 {
            if !emitToken(runStart, i, currentClass) { return false }
            runStart = -1
          }
          if !emitToken(i, clampedNext, .punctuation) { return false }
        } else if runStart >= 0 && !kind.continues(currentClass) {
          if !emitToken(runStart, i, currentClass) { return false }
          runStart = i
          currentClass = kind
        } else if runStart < 0 {
          runStart = i
          currentClass = kind
        }
        i = clampedNext
      }
      if runStart >= 0 {
        if !emitToken(runStart, end, currentClass) { return false }
      }
      return true
    }

    if markup {
      let basePrefix = step(fnvOffset, 0)

      func emitMarkupToken(_ tokStart: Int, _ tokEnd: Int) -> Bool {
        guard !isSpaceSlice(in: bytes, from: tokStart, to: tokEnd) else { return true }
        if out.count >= maxTokens { return false }
        out.append(feedSlice(basePrefix, bytes, tokStart, tokEnd))
        if let form = tagFormSlice(in: bytes, from: tokStart, to: tokEnd) {
          let tagMarker: UInt8 = form.selfClosing ? 2 : 1
          let prefixState = step(
            feedSlice(step(fnvOffset, tagMarker), bytes, form.nameStart, form.nameEnd), 0)
          if !emitPlainTokens(from: tokStart, to: tokEnd, prefixState: prefixState, skipTagPunct: true) {
            return false
          }
        }
        return true
      }

      guard scanMarkup(in: bytes, tags: true, emit: { start, end, atomic in
        if atomic { return emitMarkupToken(start, end) }
        return emitPlainTokens(from: start, to: end, prefixState: basePrefix, skipTagPunct: false)
      }) else { return nil }
    } else {
      if !emitPlainTokens(from: 0, to: bytes.count, prefixState: fnvOffset, skipTagPunct: false) {
        return nil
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

  /// In a reflow the non-space bytes already match. Identify each gap by the
  /// number of those bytes preceding it. Separate breaks from indentation so
  /// changing one cannot highlight the other or a short intervening word.
  private struct SpacingRun {
    let position: Int
    let lineInGap: Int
    let isBreak: Bool
    var range: Range<Int>

    func precedes(_ other: SpacingRun) -> Bool {
      if position != other.position { return position < other.position }
      if lineInGap != other.lineInGap { return lineInGap < other.lineInGap }
      return !isBreak && other.isBreak
    }
  }

  private static func spacingRuns(_ bytes: [UInt8], formulas: [Range<Int>]) -> [SpacingRun] {
    var runs: [SpacingRun] = []
    var position = 0
    var lineInGap = 0
    var formula = 0
    var i = 0
    while i < bytes.count {
      let end = nextGraphemeClusterEnd(in: bytes, from: i)
      while formula < formulas.count && formulas[formula].upperBound <= i { formula += 1 }
      let insideFormula = formula < formulas.count && formulas[formula].lowerBound < end
      if !insideFormula, case .space = clusterClass(in: bytes, from: i, to: end) {
        let isBreak = bytes[end - 1] == 0x0A
        if !isBreak, let last = runs.last, !last.isBreak, last.range.upperBound == i {
          runs[runs.count - 1].range = last.range.lowerBound..<end
        } else {
          runs.append(SpacingRun(
            position: position, lineInGap: lineInGap, isBreak: isBreak, range: i..<end))
        }
        if isBreak { lineInGap += 1 }
      } else {
        position += end - i
        lineInGap = 0
      }
      i = end
    }
    return runs
  }

  private static func markSpacing(
    _ bytes: [UInt8], _ runs: [SpacingRun], against other: [UInt8], _ counterparts: [SpacingRun]
  ) -> [DiffSegment] {
    var j = 0
    var changes: [Range<Int>] = []
    for run in runs {
      while j < counterparts.count && counterparts[j].precedes(run) { j += 1 }
      if j < counterparts.count, !run.precedes(counterparts[j]),
        bytes[run.range].elementsEqual(other[counterparts[j].range])
      {
        continue
      }
      recordChange(run.range, in: &changes)
    }
    return markedRanges(changes, in: bytes)
  }

  private static func recordChange(_ range: Range<Int>, in changes: inout [Range<Int>]) {
    guard !range.isEmpty else { return }
    if let last = changes.last, last.upperBound == range.lowerBound {
      changes[changes.count - 1] = last.lowerBound..<range.upperBound
    } else {
      changes.append(range)
    }
  }

  /// Decode each contiguous stretch once, even for thousands of adjacent changes.
  private static func markedRanges(_ changes: [Range<Int>], in bytes: [UInt8]) -> [DiffSegment] {
    var segments: [DiffSegment] = []
    var start = 0
    for change in changes {
      if start < change.lowerBound {
        segments.append(.unchanged(String(decoding: bytes[start..<change.lowerBound], as: UTF8.self)))
      }
      segments.append(.changed(String(decoding: bytes[change], as: UTF8.self)))
      start = change.upperBound
    }
    if start < bytes.count { segments.append(.unchanged(String(decoding: bytes[start...], as: UTF8.self))) }
    return segments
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
  static func note(_ a: String, _ b: String, markup: Bool = false) -> Note? {
    if markup {
      if markupSpacingEqual(a, b) { return .spacing }
    } else if withoutSpacesEqual(a, b) {
      return .spacing
    }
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

  private static func splitLinesWithRanges(_ bytes: [UInt8]) -> (lines: [String], ranges: [Range<Int>]) {
    if bytes.isEmpty { return ([], []) }
    var lines: [String] = []
    var ranges: [Range<Int>] = []
    var start = 0
    for i in 0..<bytes.count where bytes[i] == 0x0A {
      lines.append(String(decoding: bytes[start..<i], as: UTF8.self))
      ranges.append(start..<i)
      start = i + 1
    }
    lines.append(String(decoding: bytes[start..<bytes.count], as: UTF8.self))
    ranges.append(start..<bytes.count)
    return (lines, ranges)
  }

  static func splitLines(_ text: String) -> [String] {
    // No text is no lines, not one empty line: a page that had no markup
    // diffs as all added, never with a removed blank first (user, 2026-10-10).
    splitLinesWithRanges(Array(text.utf8)).lines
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
    return (
      coalescingSplitGraphemeBoundaries(before, in: old, markup: markup),
      coalescingSplitGraphemeBoundaries(after, in: new, markup: markup)
    )
  }

  /// Ensures no `DiffSegment` boundary bisects an extended grapheme cluster of
  /// `original` (for example, a combining mark immediately following `>` in raw
  /// XML markup such as `<w>\u{0301}</w>`). Any cluster crossed by a boundary
  /// is upgraded whole to `.changed` while preserving exact UTF-8 byte
  /// reconstruction. Pure UTF-8 byte arithmetic (Embedded Swift / WASM safe).
  private static func coalescingSplitGraphemeBoundaries(
    _ segments: [DiffSegment],
    in original: String,
    atomicRanges: [Range<Int>] = [],
    markup: Bool = false
  ) -> [DiffSegment] {
    guard segments.count > 1 else { return segments }
    let bytes = Array(original.utf8)
    let n = bytes.count
    guard n > 0 else { return segments }

    var segEnds: [Int] = []
    var segChanged: [Bool] = []
    segEnds.reserveCapacity(segments.count)
    segChanged.reserveCapacity(segments.count)
    var total = 0
    for segment in segments {
      total += segment.text.utf8.count
      segEnds.append(total)
      switch segment {
      case .unchanged: segChanged.append(false)
      case .changed: segChanged.append(true)
      }
    }
    guard total == n else { return segments }

    // Pure-ASCII fast path: only CRLF (`\r\n`) can couple two ASCII bytes in UAX #29.
    var needsCoalesce = false
    var k = 0
    while k < segments.count - 1 {
      let boundary = segEnds[k]
      if boundary > 0 && boundary < n {
        let prev = bytes[boundary - 1]
        let next = bytes[boundary]
        if prev >= 0x80 || next >= 0x80 || (prev == 0x0D && next == 0x0A) {
          needsCoalesce = true
          break
        }
      }
      k += 1
    }
    if !needsCoalesce { return segments }

    var out: [DiffSegment] = []
    out.reserveCapacity(segments.count)
    var segIdx = 0
    var protected = atomicRanges
    if markup {
      scanMarkup(in: bytes, tags: false) { start, end, reference in
        if reference { protected.append(start..<end) }
        return true
      }
    }
    var atomicIndex = 0
    var cStart = 0
    var runStart = 0
    var runChanged = false
    var hasRun = false
    var changedAnyBoundary = false

    while cStart < n {
      // A cluster straddling a formula or entity boundary couples the two.
      // Extend through the entire connected span before deciding its fate.
      var cEnd = nextGraphemeClusterEnd(in: bytes, from: cStart)
      while atomicIndex < protected.count && protected[atomicIndex].lowerBound < cEnd {
        let end = protected[atomicIndex].upperBound
        while cEnd < end { cEnd = nextGraphemeClusterEnd(in: bytes, from: cEnd) }
        atomicIndex += 1
      }
      while segIdx < segEnds.count && segEnds[segIdx] <= cStart {
        segIdx += 1
      }
      let clusterChanged: Bool
      if segEnds[segIdx] >= cEnd {
        clusterChanged = segChanged[segIdx]
      } else {
        var anyChanged = segChanged[segIdx]
        var scan = segIdx + 1
        while scan < segEnds.count && segEnds[scan - 1] < cEnd {
          if segChanged[scan] { anyChanged = true }
          scan += 1
        }
        clusterChanged = anyChanged
        changedAnyBoundary = true
      }

      if !hasRun {
        runStart = cStart
        runChanged = clusterChanged
        hasRun = true
      } else if clusterChanged != runChanged {
        let slice = String(decoding: bytes[runStart..<cStart], as: UTF8.self)
        out.append(runChanged ? .changed(slice) : .unchanged(slice))
        runStart = cStart
        runChanged = clusterChanged
      }
      cStart = cEnd
    }

    if !changedAnyBoundary { return segments }
    if hasRun && runStart < n {
      let slice = String(decoding: bytes[runStart..<n], as: UTF8.self)
      out.append(runChanged ? .changed(slice) : .unchanged(slice))
    }
    return out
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
    let raw = operations(old: old, new: new, markup: false)
    var out: [Run] = []
    out.reserveCapacity(raw.count)
    for (operation, text) in raw {
      switch operation {
      case .equal: out.append(.unchanged(text))
      case .delete: out.append(.removed(text))
      case .insert: out.append(.inserted(text))
      }
    }
    return out
  }

  private static func coarseOperations(old: String, new: String) -> [(Operation, String)] {
    var out: [(Operation, String)] = []
    if !old.utf8.isEmpty { out.append((.delete, old)) }
    if !new.utf8.isEmpty { out.append((.insert, new)) }
    return out
  }

  /// The cleaned steps from one text to another (`refine`, `runs`).
  /// Enforces `maxRefinementLineBytes` BEFORE tokenization and
  /// `maxRefinementTokensPerPair` during streaming source-backed tokenization,
  /// returning coarse whole-line removed/inserted segments before any intern
  /// table or diff array allocation when either budget is exceeded.
  static func operations(
    old: String, new: String, markup: Bool, insideTag: Bool = false
  ) -> [(Operation, String)] {
    let oldByteCount = old.utf8.count
    let newByteCount = new.utf8.count
    if oldByteCount == 0 && newByteCount == 0 { return [] }
    if oldByteCount == 0 { return [(.insert, new)] }
    if newByteCount == 0 { return [(.delete, old)] }
    if same(old, new) { return [(.equal, old)] }

    let (combinedBytes, byteOverflow) = oldByteCount.addingReportingOverflow(newByteCount)
    if byteOverflow || combinedBytes > maxRefinementLineBytes {
      return coarseOperations(old: old, new: new)
    }

    func slices(in bytes: [UInt8], limit: Int) -> [TokenSlice]? {
      if markup || insideTag {
        return markupTokenSlices(in: bytes, maxTokens: limit, tags: markup)
      }
      var out: [TokenSlice] = []
      guard tokenizeSlices(in: bytes, from: 0, to: bytes.count, maxTokens: limit, into: &out)
      else { return nil }
      return out
    }
    let oldBytes = Array(old.utf8)
    let newBytes = Array(new.utf8)
    guard let oldSlices = slices(in: oldBytes, limit: maxRefinementTokensPerPair),
      let newSlices = slices(in: newBytes, limit: maxRefinementTokensPerPair - oldSlices.count)
    else { return coarseOperations(old: old, new: new) }

    let script = editsSlices(
      oldBytes: oldBytes, oldSlices: oldSlices, newBytes: newBytes, newSlices: newSlices)
    var diffs: [(Operation, String)] = []
    var activeOp: Operation? = nil
    var runStart = 0
    var runEnd = 0
    func flushRun() {
      guard let op = activeOp else { return }
      let source = (op == .insert) ? newBytes : oldBytes
      if runEnd > runStart {
        diffs.append((op, String(decoding: source[runStart..<runEnd], as: UTF8.self)))
      }
      activeOp = nil
    }
    for edit in script {
      let op: Operation
      let slice: TokenSlice
      switch edit {
      case .keep(let i, _):
        op = .equal
        slice = oldSlices[i]
      case .delete(let i):
        op = .delete
        slice = oldSlices[i]
      case .insert(let j):
        op = .insert
        slice = newSlices[j]
      }
      if activeOp == op && runEnd == slice.start {
        runEnd = slice.end
      } else {
        flushRun()
        activeOp = op
        runStart = slice.start
        runEnd = slice.end
      }
    }
    flushRun()

    // Markup: each edit put where it is balanced before the cleanup weighs
    // the equalities between edits, and again after it folds some in.
    // Plain text: slide standalone edits past leading separator tokens that
    // match the following equality so punctuation stays with its clause.
    return markup
      ? balancedSlides(cleanupSemantic(merged(refineTagPairs(balancedSlides(merged(diffs))))))
      : cleanupSemantic(slideSeparatorBoundaries(merged(diffs)))
  }

  private struct RenderedUnit {
    let start: Int
    let end: Int
    let hash: UInt64
    let formulaKey: [UInt8]?
  }

  private static func editsRenderedUnits(
    oldBytes: [UInt8],
    oldUnits: [RenderedUnit],
    newBytes: [UInt8],
    newUnits: [RenderedUnit]
  ) -> [Edit] {
    func sameUnit(_ a: RenderedUnit, _ b: RenderedUnit, _ aBytes: [UInt8], _ bBytes: [UInt8]) -> Bool {
      guard a.hash == b.hash else { return false }
      switch (a.formulaKey, b.formulaKey) {
      case (let aKey?, let bKey?): return aKey == bKey
      case (nil, nil): return sliceEquals(aBytes, a.start, a.end, bBytes, b.start, b.end)
      default: return false
      }
    }
    var prefix = 0
    let minCount = min(oldUnits.count, newUnits.count)
    while prefix < minCount
      && sameUnit(oldUnits[prefix], newUnits[prefix], oldBytes, newBytes)
    {
      prefix += 1
    }
    var suffix = 0
    let maxSuffix = min(oldUnits.count - prefix, newUnits.count - prefix)
    while suffix < maxSuffix
      && sameUnit(
        oldUnits[oldUnits.count - 1 - suffix], newUnits[newUnits.count - 1 - suffix],
        oldBytes, newBytes)
    {
      suffix += 1
    }
    let oldMidCount = oldUnits.count - prefix - suffix
    let newMidCount = newUnits.count - prefix - suffix
    if oldMidCount == 0 || newMidCount == 0 {
      return solveEdits(
        oldIDs: [], newIDs: [], idCount: 0,
        prefix: prefix, oldCount: oldUnits.count, newCount: newUnits.count, suffix: suffix,
        useHistogram: false)
    }
    struct InternEntry {
      let fromNew: Bool
      let unit: RenderedUnit
    }
    let total = oldMidCount + newMidCount
    var capacity = 8
    while capacity < total * 2 { capacity *= 2 }
    let mask = capacity - 1
    var slots = [Int](repeating: -1, count: capacity)
    var unique: [InternEntry] = []
    unique.reserveCapacity(total)
    func intern(_ unit: RenderedUnit, fromNew: Bool) -> Int {
      let targetBytes = fromNew ? newBytes : oldBytes
      var slot = Int(truncatingIfNeeded: unit.hash) & mask
      while true {
        let existing = slots[slot]
        if existing < 0 {
          let id = unique.count
          unique.append(InternEntry(fromNew: fromNew, unit: unit))
          slots[slot] = id
          return id
        }
        let entry = unique[existing]
        let entryBytes = entry.fromNew ? newBytes : oldBytes
        if sameUnit(entry.unit, unit, entryBytes, targetBytes) {
          return existing
        }
        slot = (slot + 1) & mask
      }
    }
    var oldIDs: [Int] = []
    oldIDs.reserveCapacity(oldMidCount)
    for i in 0..<oldMidCount { oldIDs.append(intern(oldUnits[prefix + i], fromNew: false)) }
    var newIDs: [Int] = []
    newIDs.reserveCapacity(newMidCount)
    for j in 0..<newMidCount { newIDs.append(intern(newUnits[prefix + j], fromNew: true)) }

    return solveEdits(
      oldIDs: oldIDs, newIDs: newIDs, idCount: unique.count,
      prefix: prefix, oldCount: oldUnits.count, newCount: newUnits.count, suffix: suffix,
      useHistogram: false)
  }

  /// Refines a paired `(old, new)` rendered line while keeping every `.formula`
  /// token atomic. Whenever old and new formula tokens differ (in text
  /// or style), the complete old formula span and complete new formula span are
  /// marked `.changed` rather than partially matched as ordinary text.
  static func refineRendered(old oldLine: RenderedLine, new newLine: RenderedLine) -> (
    old: [DiffSegment], new: [DiffSegment]
  ) {
    if !oldLine.hasFormula && !newLine.hasFormula {
      return refine(old: oldLine.text, new: newLine.text, markup: false)
    }
    var oldByteCount = 0
    var oldOverflow = false
    for token in oldLine.tokens {
      let (sum, ov) = oldByteCount.addingReportingOverflow(token.text.utf8.count)
      if ov { oldOverflow = true; break }
      oldByteCount = sum
    }
    var newByteCount = 0
    var newOverflow = false
    for token in newLine.tokens {
      let (sum, ov) = newByteCount.addingReportingOverflow(token.text.utf8.count)
      if ov { newOverflow = true; break }
      newByteCount = sum
    }
    let oldText = oldLine.text
    let newText = newLine.text
    if oldByteCount == 0 && newByteCount == 0 && !oldOverflow && !newOverflow {
      return ([], [])
    }
    if oldByteCount == 0 && !oldOverflow {
      return ([], [.changed(newText)])
    }
    if newByteCount == 0 && !newOverflow {
      return ([.changed(oldText)], [])
    }
    let (combinedBytes, byteOverflow) = oldByteCount.addingReportingOverflow(newByteCount)
    if oldOverflow || newOverflow || byteOverflow || combinedBytes > maxRefinementLineBytes {
      return ([.changed(oldText)], [.changed(newText)])
    }

    func buildUnits(
      _ line: RenderedLine, byteCount: Int, maxTokens: Int
    ) -> (bytes: [UInt8], units: [RenderedUnit])? {
      var bytes: [UInt8] = []
      bytes.reserveCapacity(byteCount)
      var units: [RenderedUnit] = []
      var runBytes: [UInt8] = []
      var runBase = 0

      func flushRun() -> Bool {
        guard !runBytes.isEmpty else { return true }
        let remaining = maxTokens - units.count
        guard remaining > 0 else { return false }
        var slices: [TokenSlice] = []
        guard
          tokenizeSlices(
            in: runBytes, from: 0, to: runBytes.count, maxTokens: remaining, into: &slices)
        else {
          return false
        }
        for slice in slices {
          units.append(
            RenderedUnit(
              start: runBase + slice.start,
              end: runBase + slice.end,
              hash: slice.hash,
              formulaKey: nil))
        }
        runBytes.removeAll(keepingCapacity: true)
        return true
      }

      for token in line.tokens {
        switch token.kind {
        case .formula:
          if !flushRun() { return nil }
          let start = bytes.count
          bytes.append(contentsOf: token.text.utf8)
          let end = bytes.count
          if end > start {
            if units.count >= maxTokens { return nil }
            let key = token.key
            units.append(
              RenderedUnit(
                start: start,
                end: end,
                hash: fnv1aSlice(key, from: 0, to: key.count),
                formulaKey: key))
          }
        case .text, .figure:
          if runBytes.isEmpty { runBase = bytes.count }
          let utf8 = token.text.utf8
          bytes.append(contentsOf: utf8)
          runBytes.append(contentsOf: utf8)
        }
      }
      if !flushRun() { return nil }
      return (bytes, units)
    }

    guard let oldBuilt = buildUnits(
      oldLine, byteCount: oldByteCount, maxTokens: maxRefinementTokensPerPair)
    else {
      return ([.changed(oldText)], [.changed(newText)])
    }
    let remainingTokens = maxRefinementTokensPerPair - oldBuilt.units.count
    guard let newBuilt = buildUnits(newLine, byteCount: newByteCount, maxTokens: remainingTokens)
    else {
      return ([.changed(oldText)], [.changed(newText)])
    }

    let script = editsRenderedUnits(
      oldBytes: oldBuilt.bytes, oldUnits: oldBuilt.units,
      newBytes: newBuilt.bytes, newUnits: newBuilt.units)
    var diffs: [(Operation, String)] = []
    var activeOp: Operation? = nil
    var runStart = 0
    var runEnd = 0
    func flushRun() {
      guard let op = activeOp else { return }
      let source = (op == .insert) ? newBuilt.bytes : oldBuilt.bytes
      if runEnd > runStart {
        diffs.append((op, String(decoding: source[runStart..<runEnd], as: UTF8.self)))
      }
      activeOp = nil
    }
    for edit in script {
      let op: Operation
      let unit: RenderedUnit
      switch edit {
      case .keep(let i, _):
        op = .equal
        unit = oldBuilt.units[i]
      case .delete(let i):
        op = .delete
        unit = oldBuilt.units[i]
      case .insert(let j):
        op = .insert
        unit = newBuilt.units[j]
      }
      if activeOp == op && runEnd == unit.start {
        runEnd = unit.end
      } else {
        flushRun()
        activeOp = op
        runStart = unit.start
        runEnd = unit.end
      }
    }
    flushRun()

    var before: [DiffSegment] = []
    var after: [DiffSegment] = []
    for (operation, text) in cleanupSemantic(merged(diffs)) {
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
    return (
      coalescingSplitGraphemeBoundaries(
        before, in: oldText, atomicRanges: RenderedLine.formulaRanges([oldLine])),
      coalescingSplitGraphemeBoundaries(
        after, in: newText, atomicRanges: RenderedLine.formulaRanges([newLine]))
    )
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

  /// Lossless boundary shift for standalone plain-text edits between two
  /// equalities: if an insertion or deletion starts with leading punctuation
  /// and/or whitespace followed by a word, and that exact separator prefix
  /// begins the following equality, shift the edit right across the separator
  /// prefix so delimiters stay attached to the preceding unchanged phrase
  /// (`", red, orange" + ins(", brown") + ", yellow"` ->
  /// `", red, orange, " + ins("brown, ") + "yellow"`).
  private static func slideSeparatorBoundaries(
    _ input: [(Operation, String)]
  ) -> [(Operation, String)] {
    guard input.count >= 4 else { return input }
    var diffs = input
    var i = 1
    while i + 1 < diffs.count {
      let limit = diffs[diffs.count - 1].0 == .equal ? diffs.count - 2 : diffs.count - 1
      guard i < limit else { break }
      let op = diffs[i].0
      if op != .equal && diffs[i - 1].0 == .equal && diffs[i + 1].0 == .equal {
        let editBytes = Array(diffs[i].1.utf8)
        let rightBytes = Array(diffs[i + 1].1.utf8)
        var sepEnd = 0
        while sepEnd < editBytes.count {
          let next = nextGraphemeClusterEnd(in: editBytes, from: sepEnd)
          if case .word = clusterClass(in: editBytes, from: sepEnd, to: next) {
            break
          }
          sepEnd = next
        }
        if sepEnd > 0 && sepEnd < editBytes.count && sepEnd <= rightBytes.count
          && sliceEquals(editBytes, 0, sepEnd, rightBytes, 0, sepEnd)
        {
          let sep = String(decoding: editBytes[0..<sepEnd], as: UTF8.self)
          var newLeft = diffs[i - 1].1
          newLeft.append(sep)
          var newEdit = String(decoding: editBytes[sepEnd..<editBytes.count], as: UTF8.self)
          newEdit.append(sep)
          let newRight = String(decoding: rightBytes[sepEnd..<rightBytes.count], as: UTF8.self)
          diffs[i - 1] = (.equal, newLeft)
          diffs[i] = (op, newEdit)
          if newRight.utf8.isEmpty {
            diffs.remove(at: i + 1)
            continue
          } else {
            diffs[i + 1] = (.equal, newRight)
          }
        }
      }
      i += 1
    }
    return diffs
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
    let a = Array(old.utf8)
    let b = Array(new.utf8)
    func levelEnd(_ bytes: [UInt8], from start: Int, first: Bool) -> Int {
      var end = start
      if !first && end < bytes.count { end += 1 }  // include the preceding point
      while end < bytes.count && bytes[end] != 0x2E { end += 1 }
      return end
    }
    var oldChanges: [Range<Int>] = []
    var newChanges: [Range<Int>] = []
    var i = 0
    var j = 0
    var first = true
    while i < a.count || j < b.count {
      let oldEnd = levelEnd(a, from: i, first: first)
      let newEnd = levelEnd(b, from: j, first: first)
      if !sliceEquals(a, i, oldEnd, b, j, newEnd) {
        recordChange(i..<oldEnd, in: &oldChanges)
        recordChange(j..<newEnd, in: &newChanges)
      }
      i = oldEnd
      j = newEnd
      first = false
    }
    return (
      coalescingSplitGraphemeBoundaries(markedRanges(oldChanges, in: a), in: old),
      coalescingSplitGraphemeBoundaries(markedRanges(newChanges, in: b), in: new)
    )
  }

  /// Decodes one UTF-8 scalar starting at `i` in `bytes`, returning `nil` for
  /// an invalid lead or truncated sequence. Pure byte arithmetic, Embedded Swift safe.
  private static func decodeUTF8Scalar(_ bytes: [UInt8], at i: Int) -> (scalar: UInt32, next: Int)? {
    let count = bytes.count
    guard i >= 0 && i < count else { return nil }
    let b = bytes[i]
    if b < 0x80 {
      return (UInt32(b), i + 1)
    } else if b >= 0xC2 && b <= 0xDF && i + 1 < count && (bytes[i + 1] & 0xC0) == 0x80 {
      let scalar = ((UInt32(b) & 0x1F) << 6) | (UInt32(bytes[i + 1]) & 0x3F)
      return (scalar, i + 2)
    } else if b >= 0xE0 && b <= 0xEF && count - i >= 3
      && (b != 0xE0 || bytes[i + 1] >= 0xA0) && (b != 0xED || bytes[i + 1] < 0xA0)
      && (bytes[i + 1] & 0xC0) == 0x80 && (bytes[i + 2] & 0xC0) == 0x80
    {
      let scalar =
        ((UInt32(b) & 0x0F) << 12) | ((UInt32(bytes[i + 1]) & 0x3F) << 6) | (UInt32(bytes[i + 2]) & 0x3F)
      return (scalar, i + 3)
    } else if b >= 0xF0 && b <= 0xF4 && count - i >= 4
      && (b != 0xF0 || bytes[i + 1] >= 0x90) && (b != 0xF4 || bytes[i + 1] < 0x90)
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
    guard start >= 0 && start < count else { return start }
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
        if incbState != 0 {
          if isIndicConjunctLinker(s) {
            incbState = 2
          } else if !isIndicConjunctExtend(s) {
            incbState = 0
          }
        }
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
    UnicodeTables.isGraphemeControl(v)
  }

  private static func isGraphemePrepend(_ v: UInt32) -> Bool {
    UnicodeTables.isGraphemePrepend(v)
  }

  private static func isRegionalIndicator(_ v: UInt32) -> Bool {
    v >= 0x1F1E6 && v <= 0x1F1FF
  }

  private static func hangulKind(_ v: UInt32) -> Int {
    if (v >= 0x1100 && v <= 0x115F) || (v >= 0xA960 && v <= 0xA97C) { return 1 }  // L
    if (v >= 0x1160 && v <= 0x11A7) || (v >= 0xD7B0 && v <= 0xD7C6)
      || v == 0x16D63 || (v >= 0x16D67 && v <= 0x16D6A)
    {
      return 2  // V
    }
    if (v >= 0x11A8 && v <= 0x11FF) || (v >= 0xD7CB && v <= 0xD7FB) { return 3 }  // T
    if v >= 0xAC00 && v <= 0xD7A3 { return (v - 0xAC00) % 28 == 0 ? 4 : 5 }       // LV / LVT
    return 0
  }

  private static func isGraphemeExtend(_ v: UInt32) -> Bool {
    UnicodeTables.isGraphemeExtend(v)
  }

  private static func isGraphemeSpacingMark(_ v: UInt32) -> Bool {
    UnicodeTables.isGraphemeSpacingMark(v)
  }

  private static func isIndicConjunctLinker(_ v: UInt32) -> Bool {
    UnicodeTables.isIndicConjunctLinker(v)
  }

  private static func isIndicConjunctConsonant(_ v: UInt32) -> Bool {
    UnicodeTables.isIndicConjunctConsonant(v)
  }

  private static func isIndicConjunctExtend(_ v: UInt32) -> Bool {
    UnicodeTables.isIndicConjunctExtend(v)
  }

  private static func isExtendedPictographic(_ v: UInt32) -> Bool {
    UnicodeTables.isExtendedPictographic(v)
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
      if isGraphemePrepend(first.scalar) {
        var pos = first.next
        while pos < end {
          guard let decoded = decodeUTF8Scalar(bytes, at: pos) else { break }
          if !isGraphemePrepend(decoded.scalar) {
            if case .punctuation = CharacterClass(decoded.scalar) {
              return .punctuation
            }
            break
          }
          pos = decoded.next
        }
      }
      return .word
    }
  }

  /// Streaming zero-copy tokenizer emitting source-backed `TokenSlice`
  /// descriptors into `out` and aborting cleanly (`false`) if `out.count`
  /// would exceed `maxTokens`.
  static func tokenizeSlices(
    in bytes: [UInt8],
    from start: Int,
    to end: Int,
    maxTokens: Int,
    into out: inout [TokenSlice]
  ) -> Bool {
    guard start >= 0, start <= end, end <= bytes.count else { return false }
    guard start < end else { return true }
    guard bytes[start] & 0xC0 != 0x80,
      end == bytes.count || bytes[end] & 0xC0 != 0x80
    else { return false }
    var runStart = -1
    var currentClass = CharacterClass.word
    var i = start
    while i < end {
      if bytes[i] >= 0x80 && decodeUTF8Scalar(bytes, at: i) == nil { return false }
      let rawNext = nextGraphemeClusterEnd(in: bytes, from: i)
      let next = rawNext <= end ? rawNext : end
      let kind = clusterClass(in: bytes, from: i, to: next)
      if case .punctuation = kind {
        if runStart >= 0 {
          if out.count >= maxTokens { return false }
          out.append(TokenSlice(start: runStart, end: i, hash: fnv1aSlice(bytes, from: runStart, to: i)))
          runStart = -1
        }
        if out.count >= maxTokens { return false }
        out.append(TokenSlice(start: i, end: next, hash: fnv1aSlice(bytes, from: i, to: next)))
      } else if runStart >= 0 && !kind.continues(currentClass) {
        if out.count >= maxTokens { return false }
        out.append(TokenSlice(start: runStart, end: i, hash: fnv1aSlice(bytes, from: runStart, to: i)))
        runStart = i
        currentClass = kind
      } else if runStart < 0 {
        runStart = i
        currentClass = kind
      }
      i = next
    }
    if runStart >= 0 {
      if out.count >= maxTokens { return false }
      out.append(TokenSlice(start: runStart, end: end, hash: fnv1aSlice(bytes, from: runStart, to: end)))
    }
    return true
  }

  // MARK: - XML token boundaries

  private static func isNameStart(_ value: UInt32) -> Bool {
    switch value {
    case 0x3A, 0x41...0x5A, 0x5F, 0x61...0x7A, 0xC0...0xD6, 0xD8...0xF6,
      0xF8...0x2FF, 0x370...0x37D, 0x37F...0x1FFF, 0x200C...0x200D,
      0x2070...0x218F, 0x2C00...0x2FEF, 0x3001...0xD7FF, 0xF900...0xFDCF,
      0xFDF0...0xFFFD, 0x10000...0xEFFFF:
      return true
    default: return false
    }
  }

  /// Recognize the spelling of a reference without resolving names or
  /// converting arbitrarily long digit strings to integers.
  private static func referenceEnd(_ bytes: [UInt8], at start: Int) -> Int? {
    var i = start + 1
    guard i < bytes.count else { return nil }
    if bytes[i] == 0x23 {
      i += 1
      let hex = i < bytes.count && bytes[i] == 0x78
      if hex { i += 1 }
      let digits = i
      while i < bytes.count {
        let b = bytes[i]
        let decimal = b >= 0x30 && b <= 0x39
        let letter = (b >= 0x41 && b <= 0x46) || (b >= 0x61 && b <= 0x66)
        if !decimal && !(hex && letter) { break }
        i += 1
      }
      if digits == i { return nil }
    } else {
      guard let first = decodeUTF8Scalar(bytes, at: i), isNameStart(first.scalar) else { return nil }
      i = first.next
      while i < bytes.count, bytes[i] != 0x3B, let next = decodeUTF8Scalar(bytes, at: i) {
        switch next.scalar {
        case 0x2D, 0x2E, 0x30...0x39, 0xB7, 0x300...0x36F, 0x203F...0x2040: break
        default: if !isNameStart(next.scalar) { return nil }
        }
        i = next.next
      }
    }
    return i < bytes.count && bytes[i] == 0x3B ? i + 1 : nil
  }

  private static func terminatorEnd(
    _ bytes: [UInt8], from start: Int, matching terminator: [UInt8]
  ) -> Int? {
    var i = start
    while bytes.count - i >= terminator.count {
      if bytes[i] == terminator[0], bytes[i...].starts(with: terminator) {
        return i + terminator.count
      }
      i += 1
    }
    return nil
  }

  /// Validates whether `<` at `start` can legally open XML markup:
  /// `!` (declaration/comment/CDATA), `?` (processing instruction),
  /// `/` followed by `isNameStart` (end tag), or `isNameStart` (start tag).
  private static func isValidTagStart(_ bytes: [UInt8], at start: Int) -> Bool {
    guard start + 1 < bytes.count else { return false }
    switch bytes[start + 1] {
    case 0x21, 0x3F:
      return true
    case 0x2F:
      guard let first = decodeUTF8Scalar(bytes, at: start + 2) else { return false }
      return isNameStart(first.scalar)
    default:
      guard let first = decodeUTF8Scalar(bytes, at: start + 1) else { return false }
      return isNameStart(first.scalar)
    }
  }

  /// A failed scan resumes at the next unquoted '<' or the end, so malformed
  /// input never causes repeated scans of the same suffix.
  private static func tagEnd(_ bytes: [UInt8], at start: Int) -> (end: Int, complete: Bool) {
    let n = bytes.count
    guard start + 1 < n else { return (n, false) }
    guard isValidTagStart(bytes, at: start) else { return (start + 1, false) }
    let declaration = bytes[start + 1] == 0x21
    if declaration && bytes[start...].starts(with: Array("<![CDATA[".utf8)) {
      let end = terminatorEnd(bytes, from: start + 9, matching: [0x5D, 0x5D, 0x3E])
      return (end ?? n, end != nil)
    }
    var depth = 0
    var quote: UInt8 = 0
    var i = start
    while i < n {
      let b = bytes[i]
      if quote != 0 {
        if b == quote { quote = 0 }
      } else if b == 0x22 || b == 0x27 {
        quote = b
      } else if b == 0x3C {
        if i != start && depth == 0 { return (i, false) }
        // Comments and processing instructions can also occur in a DTD.
        if bytes[i...].starts(with: [0x3C, 0x21, 0x2D, 0x2D]) {
          guard let end = terminatorEnd(bytes, from: i + 4, matching: [0x2D, 0x2D, 0x3E])
          else { return (n, false) }
          if i == start { return (end, true) }
          i = end
          continue
        }
        if bytes[i...].starts(with: [0x3C, 0x3F]) {
          guard let end = terminatorEnd(bytes, from: i + 2, matching: [0x3F, 0x3E])
          else { return (n, false) }
          if i == start { return (end, true) }
          i = end
          continue
        }
      } else if declaration && b == 0x5B {
        depth += 1
      } else if declaration && b == 0x5D && depth > 0 {
        depth -= 1
      } else if b == 0x3E && depth == 0 {
        return (i + 1, true)
      }
      i += 1
    }
    return (n, false)
  }

  /// Stream plain spans and atomic XML tokens. Inside an opening tag only
  /// references are atomic so attribute values can be compared word by word.
  @discardableResult
  private static func scanMarkup(
    in bytes: [UInt8], tags: Bool, emit: (Int, Int, Bool) -> Bool
  ) -> Bool {
    var start = 0
    var i = 0
    while i < bytes.count {
      let end: Int
      if bytes[i] == 0x26, let ref = referenceEnd(bytes, at: i) {
        end = ref
      } else if tags && bytes[i] == 0x3C {
        let tag = tagEnd(bytes, at: i)
        if !tag.complete {
          // A failed tag scan can span past `&...;` references before reaching
          // the next `<` or end of line. Scan the skipped span once for entity
          // references so entities stay atomic while keeping overall O(N) time.
          var j = i + 1
          while j < tag.end {
            if bytes[j] == 0x26, let ref = referenceEnd(bytes, at: j) {
              if j > start && !emit(start, j, false) { return false }
              if !emit(j, ref, true) { return false }
              start = ref
              j = ref
              continue
            }
            j += 1
          }
          i = tag.end > j ? tag.end : j
          continue
        }
        end = tag.end
      } else {
        i += 1
        continue
      }
      if i > start && !emit(start, i, false) { return false }
      if !emit(i, end, true) { return false }
      start = end
      i = end
    }
    return start == bytes.count || emit(start, bytes.count, false)
  }

  static func markupTokenSlices(
    in bytes: [UInt8], maxTokens: Int, tags: Bool = true
  ) -> [TokenSlice]? {
    var out: [TokenSlice] = []
    let complete = scanMarkup(in: bytes, tags: tags) { start, end, atomic in
      if !atomic {
        return tokenizeSlices(in: bytes, from: start, to: end, maxTokens: maxTokens, into: &out)
      }
      guard out.count < maxTokens else { return false }
      out.append(TokenSlice(start: start, end: end, hash: fnv1aSlice(bytes, from: start, to: end)))
      return true
    }
    return complete ? out : nil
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
    tokenizeBytes(Array(text.utf8))
  }

  /// XML tags, declarations, comments, CDATA sections, processing instructions
  /// and entity references retain their original spelling as whole tokens.
  public static func markupTokens(_ text: String) -> [String] {
    let bytes = Array(text.utf8)
    var out: [String] = []
    scanMarkup(in: bytes, tags: true) { start, end, atomic in
      if atomic {
        out.append(String(decoding: bytes[start..<end], as: UTF8.self))
      } else {
        out.append(contentsOf: tokenizeBytes(Array(bytes[start..<end])))
      }
      return true
    }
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
    guard let form = tagFormSlice(in: bytes, from: 0, to: bytes.count) else { return nil }
    let name = Array(bytes[form.nameStart..<form.nameEnd])
    return form.selfClosing ? .selfClosing(name) : .start(name)
  }

  /// Whether `text` ends inside an unclosed `<…` tag (e.g., an intra-tag edit
  /// produced by `refineTagPairs`), which `balancedSlides` must never slide.
  static func hasUnclosedTag(_ text: String) -> Bool {
    let bytes = Array(text.utf8)
    var i = 0
    while i < bytes.count {
      if bytes[i] == 0x3C {
        let tag = tagEnd(bytes, at: i)
        if !tag.complete && tag.end == bytes.count { return true }
        i = tag.end
      } else {
        i += 1
      }
    }
    return false
  }

  /// A pure subsequence has a known minimum distance. Commit the greedy
  /// alignment only after proving containment.
  private static func markExtras(
    in longer: [Int], longerStart: Int, longerEnd: Int,
    keeping shorter: [Int], shorterStart: Int, shorterEnd: Int,
    changes: inout [Bool]
  ) -> Bool {
    var i = longerStart
    var j = shorterStart
    while i < longerEnd && j < shorterEnd {
      if longer[i] == shorter[j] { j += 1 }
      i += 1
    }
    guard j == shorterEnd else { return false }
    i = longerStart
    j = shorterStart
    while i < longerEnd {
      if j < shorterEnd && longer[i] == shorter[j] {
        j += 1
      } else {
        changes[i] = true
      }
      i += 1
    }
    return true
  }

  /// Exact run-length encoded LCS dynamic programming (Bunke-Csirik forced-
  /// diagonal recurrence) over dense token IDs. Preserves exact shortest-edit
  /// optimality—including when a run splits across intervening mismatches—while
  /// solving highly repetitive sequences in O(R_A * R_B) space and time.
  /// Returns `false` without mutating `removed`/`inserted` when the input is
  /// not sufficiently run-compressible or exceeds compact table/work limits.
  static func rleExactDiff(
    _ oldIDs: [Int], _ aStart: Int, _ aEnd: Int,
    _ newIDs: [Int], _ bStart: Int, _ bEnd: Int,
    idCount: Int,
    removed: inout [Bool],
    inserted: inout [Bool],
    requireCompression: Bool = true
  ) -> Bool {
    let n = aEnd - aStart
    let m = bEnd - bStart
    if n == 0 {
      for j in bStart..<bEnd { inserted[j] = true }
      return true
    }
    if m == 0 {
      for i in aStart..<aEnd { removed[i] = true }
      return true
    }
    if requireCompression && n + m < 32 { return false }

    struct Run {
      let id: Int
      let start: Int
      let count: Int
    }

    var runsA: [Run] = []
    var i = aStart
    while i < aEnd {
      let sym = oldIDs[i]
      let runStart = i
      i += 1
      while i < aEnd && oldIDs[i] == sym { i += 1 }
      runsA.append(Run(id: sym, start: runStart, count: i - runStart))
    }

    var runsB: [Run] = []
    var j = bStart
    while j < bEnd {
      let sym = newIDs[j]
      let runStart = j
      j += 1
      while j < bEnd && newIDs[j] == sym { j += 1 }
      runsB.append(Run(id: sym, start: runStart, count: j - runStart))
    }

    let rA = runsA.count
    let rB = runsB.count
    if requireCompression {
      let (runSum, sumOv) = rA.addingReportingOverflow(rB)
      let (doubled, mulOv) = runSum.multipliedReportingOverflow(by: 2)
      if sumOv || mulOv || doubled > n + m { return false }
    }
    guard rA <= 2_048, rB <= 2_048 else { return false }
    let (cells, cellOv) = Int64(rA).multipliedReportingOverflow(by: Int64(rB))
    if cellOv || cells > 131_072 { return false }

    var freqA = [Int](repeating: 0, count: idCount)
    var freqB = [Int](repeating: 0, count: idCount)
    for run in runsA { freqA[run.id] += 1 }
    for run in runsB { freqB[run.id] += 1 }
    var workBound: Int64 = 0
    let maxRLEWork: Int64 = 2_000_000
    for sym in 0..<idCount {
      let fa = Int64(freqA[sym])
      let fb = Int64(freqB[sym])
      if fa > 0 && fb > 0 {
        let (prod, ov1) = fa.multipliedReportingOverflow(by: fb)
        let (steps, ov2) = prod.multipliedReportingOverflow(by: fa + fb)
        let (sum, ov3) = workBound.addingReportingOverflow(steps)
        if ov1 || ov2 || ov3 || sum > maxRLEWork { return false }
        workBound = sum
      }
    }

    var prevA = [Int](repeating: 0, count: rA + 1)
    var last = [Int](repeating: 0, count: idCount)
    for idx in 1...rA {
      let sym = runsA[idx - 1].id
      prevA[idx] = last[sym]
      last[sym] = idx
    }

    var prevB = [Int](repeating: 0, count: rB + 1)
    for idx in 0..<idCount { last[idx] = 0 }
    for idx in 1...rB {
      let sym = runsB[idx - 1].id
      prevB[idx] = last[sym]
      last[sym] = idx
    }

    let w = rB + 1
    var dp = [Int](repeating: 0, count: (rA + 1) * w)
    for ii in 1...rA {
      let runA = runsA[ii - 1]
      let rowOff = ii * w
      let prevRowOff = (ii - 1) * w
      for jj in 1...rB {
        var best = dp[prevRowOff + jj]
        let left = dp[rowOff + jj - 1]
        if left > best { best = left }
        let runB = runsB[jj - 1]
        if runA.id == runB.id {
          var p = ii
          var q = jj
          var sumA = runA.count
          var sumB = runB.count
          while true {
            let kept = sumA < sumB ? sumA : sumB
            let cand = dp[(p - 1) * w + (q - 1)] + kept
            if cand > best { best = cand }
            if sumA == sumB {
              break
            } else if sumA > sumB {
              q = prevB[q]
              if q == 0 { break }
              sumB += runsB[q - 1].count
            } else {
              p = prevA[p]
              if p == 0 { break }
              sumA += runsA[p - 1].count
            }
          }
        }
        dp[rowOff + jj] = best
      }
    }

    var ii = rA
    var jj = rB
    while ii > 0 && jj > 0 {
      let cur = dp[ii * w + jj]
      if cur == dp[(ii - 1) * w + jj] {
        let run = runsA[ii - 1]
        var idx = run.start
        let limit = run.start + run.count
        while idx < limit {
          removed[idx] = true
          idx += 1
        }
        ii -= 1
      } else if cur == dp[ii * w + (jj - 1)] {
        let run = runsB[jj - 1]
        var idx = run.start
        let limit = run.start + run.count
        while idx < limit {
          inserted[idx] = true
          idx += 1
        }
        jj -= 1
      } else {
        let sym = runsA[ii - 1].id
        var p = ii
        var q = jj
        var sumA = runsA[ii - 1].count
        var sumB = runsB[jj - 1].count
        while true {
          let kept = sumA < sumB ? sumA : sumB
          if dp[(p - 1) * w + (q - 1)] + kept == cur {
            var remA = kept
            var rIdx = p - 1
            while rIdx < ii {
              let run = runsA[rIdx]
              if run.id != sym {
                var idx = run.start
                let limit = run.start + run.count
                while idx < limit {
                  removed[idx] = true
                  idx += 1
                }
              } else {
                let keepHere = run.count < remA ? run.count : remA
                remA -= keepHere
                var idx = run.start + keepHere
                let limit = run.start + run.count
                while idx < limit {
                  removed[idx] = true
                  idx += 1
                }
              }
              rIdx += 1
            }
            var remB = kept
            var sIdx = q - 1
            while sIdx < jj {
              let run = runsB[sIdx]
              if run.id != sym {
                var idx = run.start
                let limit = run.start + run.count
                while idx < limit {
                  inserted[idx] = true
                  idx += 1
                }
              } else {
                let keepHere = run.count < remB ? run.count : remB
                remB -= keepHere
                var idx = run.start + keepHere
                let limit = run.start + run.count
                while idx < limit {
                  inserted[idx] = true
                  idx += 1
                }
              }
              sIdx += 1
            }
            ii = p - 1
            jj = q - 1
            break
          }
          if sumA == sumB {
            break
          } else if sumA > sumB {
            q = prevB[q]
            if q == 0 { break }
            sumB += runsB[q - 1].count
          } else {
            p = prevA[p]
            if p == 0 { break }
            sumA += runsA[p - 1].count
          }
        }
      }
    }
    while ii > 0 {
      let run = runsA[ii - 1]
      var idx = run.start
      let limit = run.start + run.count
      while idx < limit {
        removed[idx] = true
        idx += 1
      }
      ii -= 1
    }
    while jj > 0 {
      let run = runsB[jj - 1]
      var idx = run.start
      let limit = run.start + run.count
      while idx < limit {
        inserted[idx] = true
        idx += 1
      }
      jj -= 1
    }
    return true
  }

  /// Exact iterative linear-space shortest edit script over dense interned
  /// token IDs: trims common ends, solves pure subsequences in O(N + M), uses
  /// exact run-length LCS for run-compressible inputs, and runs iterative
  /// bidirectional Myers divide-and-conquer (Myers 1986, Section 4b) with
  /// exact linear-space Hirschberg midpoint switchover whenever Myers's work
  /// on a subproblem would exceed O(n * m). Always preserves minimal edit
  /// distance, distance symmetry, O(N + M) memory, and O(1) call-stack depth.
  private static func myersDiff(
    _ oldIDs: [Int],
    _ newIDs: [Int],
    idCount: Int,
    removed: inout [Bool],
    inserted: inout [Bool]
  ) {
    var topA0 = 0
    var topA1 = oldIDs.count
    var topB0 = 0
    var topB1 = newIDs.count
    while topA0 < topA1 && topB0 < topB1 && oldIDs[topA0] == newIDs[topB0] {
      topA0 += 1
      topB0 += 1
    }
    while topA0 < topA1 && topB0 < topB1 && oldIDs[topA1 - 1] == newIDs[topB1 - 1] {
      topA1 -= 1
      topB1 -= 1
    }
    if topA0 >= topA1 {
      for j in topB0..<topB1 { inserted[j] = true }
      return
    }
    if topB0 >= topB1 {
      for i in topA0..<topA1 { removed[i] = true }
      return
    }

    let topN = topA1 - topA0
    let topM = topB1 - topB0
    if topN > topM,
      markExtras(
        in: oldIDs, longerStart: topA0, longerEnd: topA1,
        keeping: newIDs, shorterStart: topB0, shorterEnd: topB1, changes: &removed)
    {
      return
    }
    if topM > topN,
      markExtras(
        in: newIDs, longerStart: topB0, longerEnd: topB1,
        keeping: oldIDs, shorterStart: topA0, shorterEnd: topA1, changes: &inserted)
    {
      return
    }
    if rleExactDiff(
      oldIDs, topA0, topA1, newIDs, topB0, topB1,
      idCount: idCount, removed: &removed, inserted: &inserted)
    {
      return
    }

    let totalLen = topN + topM
    let maxHalf = (totalLen + 1) / 2 + 2
    let offset = maxHalf
    var vf = [Int](repeating: -1, count: maxHalf * 2 + 2)
    var vb = [Int](repeating: 0, count: maxHalf * 2 + 2)
    var hFwd: [Int] = []
    var hBwd: [Int] = []
    var stack: [(a0: Int, a1: Int, b0: Int, b1: Int)] = [(topA0, topA1, topB0, topB1)]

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
      let (nmProduct, nmOverflow) = Int64(n).multipliedReportingOverflow(by: Int64(m))
      let (quadLimit, quadOverflow) = nmProduct.multipliedReportingOverflow(by: 4)
      let myersStepLimit: Int64 =
        (nmOverflow || quadOverflow) ? Int64.max : max(Int64(4_096), quadLimit)
      var stepsUsed: Int64 = 0
      var useHirschberg = false

      // Prefix and suffix are trimmed so `d = 0` cannot match at either corner.
      vf[offset] = 0
      vb[offset] = n

      var found = false
      var midStartX = 0
      var midStartY = 0
      var midEndX = 0
      var midEndY = 0

      search: for d in 1...maxD {
        let (nextSteps, stepOv) = stepsUsed.addingReportingOverflow(Int64(d) * 4 + 2)
        if stepOv || nextSteps > myersStepLimit {
          useHirschberg = true
          break
        }
        stepsUsed = nextSteps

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
          let snakeSteps = Int64(x - snakeStartX)
          let (afterSnake, snakeOv) = stepsUsed.addingReportingOverflow(snakeSteps)
          stepsUsed = snakeOv ? Int64.max : afterSnake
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
          if stepsUsed > myersStepLimit {
            useHirschberg = true
            break search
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
          let snakeSteps = Int64(snakeEndX - x)
          let (afterSnake, snakeOv) = stepsUsed.addingReportingOverflow(snakeSteps)
          stepsUsed = snakeOv ? Int64.max : afterSnake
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
          if stepsUsed > myersStepLimit {
            useHirschberg = true
            break search
          }
          c += 2
        }
        if found { break }
      }

      if useHirschberg {
        if n == 1 {
          let target = oldIDs[aStart]
          var matchJ = -1
          for j in bStart..<bEnd where newIDs[j] == target {
            matchJ = j
            break
          }
          if matchJ < 0 {
            removed[aStart] = true
            for j in bStart..<bEnd { inserted[j] = true }
          } else {
            for j in bStart..<bEnd where j != matchJ { inserted[j] = true }
          }
          continue
        }
        if m == 1 {
          let target = newIDs[bStart]
          var matchI = -1
          for i in aStart..<aEnd where oldIDs[i] == target {
            matchI = i
            break
          }
          if matchI < 0 {
            inserted[bStart] = true
            for i in aStart..<aEnd { removed[i] = true }
          } else {
            for i in aStart..<aEnd where i != matchI { removed[i] = true }
          }
          continue
        }
        let leftA0: Int
        let leftA1: Int
        let leftB0: Int
        let leftB1: Int
        let rightA0: Int
        let rightA1: Int
        let rightB0: Int
        let rightB1: Int
        // Split along the longer axis so the DP rows stay bounded by min(n, m) + 1.
        if n >= m {
          let mid = aStart + (n >> 1)
          let cols = m + 1
          if hFwd.count < cols {
            hFwd = [Int](repeating: 0, count: cols)
            hBwd = [Int](repeating: 0, count: cols)
          }
          for idx in 0..<cols { hFwd[idx] = 0 }
          for i in aStart..<mid {
            let ai = oldIDs[i]
            var prevDiag = 0
            for j in 0..<m {
              let above = hFwd[j + 1]
              if ai == newIDs[bStart + j] {
                hFwd[j + 1] = prevDiag + 1
              } else if above < hFwd[j] {
                hFwd[j + 1] = hFwd[j]
              }
              prevDiag = above
            }
          }
          for idx in 0..<cols { hBwd[idx] = 0 }
          for i in stride(from: aEnd - 1, through: mid, by: -1) {
            let ai = oldIDs[i]
            var prevDiag = 0
            for r in 0..<m {
              let above = hBwd[r + 1]
              if ai == newIDs[bEnd - 1 - r] {
                hBwd[r + 1] = prevDiag + 1
              } else if above < hBwd[r] {
                hBwd[r + 1] = hBwd[r]
              }
              prevDiag = above
            }
          }
          var bestJ = 0
          var bestScore = -1
          for j in 0...m {
            let score = hFwd[j] + hBwd[m - j]
            if score > bestScore {
              bestScore = score
              bestJ = j
            }
          }
          leftA0 = aStart
          leftA1 = mid
          leftB0 = bStart
          leftB1 = bStart + bestJ
          rightA0 = mid
          rightA1 = aEnd
          rightB0 = bStart + bestJ
          rightB1 = bEnd
        } else {
          let mid = bStart + (m >> 1)
          let cols = n + 1
          if hFwd.count < cols {
            hFwd = [Int](repeating: 0, count: cols)
            hBwd = [Int](repeating: 0, count: cols)
          }
          for idx in 0..<cols { hFwd[idx] = 0 }
          for j in bStart..<mid {
            let bj = newIDs[j]
            var prevDiag = 0
            for i in 0..<n {
              let above = hFwd[i + 1]
              if oldIDs[aStart + i] == bj {
                hFwd[i + 1] = prevDiag + 1
              } else if above < hFwd[i] {
                hFwd[i + 1] = hFwd[i]
              }
              prevDiag = above
            }
          }
          for idx in 0..<cols { hBwd[idx] = 0 }
          for j in stride(from: bEnd - 1, through: mid, by: -1) {
            let bj = newIDs[j]
            var prevDiag = 0
            for r in 0..<n {
              let above = hBwd[r + 1]
              if oldIDs[aEnd - 1 - r] == bj {
                hBwd[r + 1] = prevDiag + 1
              } else if above < hBwd[r] {
                hBwd[r + 1] = hBwd[r]
              }
              prevDiag = above
            }
          }
          var bestI = 0
          var bestScore = -1
          for i in 0...n {
            let score = hFwd[i] + hBwd[n - i]
            if score > bestScore {
              bestScore = score
              bestI = i
            }
          }
          leftA0 = aStart
          leftA1 = aStart + bestI
          leftB0 = bStart
          leftB1 = mid
          rightA0 = aStart + bestI
          rightA1 = aEnd
          rightB0 = mid
          rightB1 = bEnd
        }
        let leftSize = (leftA1 - leftA0) + (leftB1 - leftB0)
        let rightSize = (rightA1 - rightA0) + (rightB1 - rightB0)
        if leftSize >= rightSize {
          if leftSize > 0 { stack.append((leftA0, leftA1, leftB0, leftB1)) }
          if rightSize > 0 { stack.append((rightA0, rightA1, rightB0, rightB1)) }
        } else {
          if rightSize > 0 { stack.append((rightA0, rightA1, rightB0, rightB1)) }
          if leftSize > 0 { stack.append((leftA0, leftA1, leftB0, leftB1)) }
        }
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
  static let minHistogramWorkBudget: Int64 = 8_192
  static let maxHistogramWorkBudget: Int64 = 64_000_000

  /// Computes the bounded histogram work budget in checked `Int64`, saturating
  /// at `maxHistogramWorkBudget` so spans >= 33,554,432 never trap on WASI32.
  static func histogramWorkBudget(oldLen: Int, newLen: Int) -> Int64 {
    let safeOld = oldLen > 0 ? Int64(oldLen) : 0
    let safeNew = newLen > 0 ? Int64(newLen) : 0
    let (span, spanOverflow) = safeOld.addingReportingOverflow(safeNew)
    if spanOverflow { return maxHistogramWorkBudget }
    let (scaled, mulOverflow) = span.multipliedReportingOverflow(by: 64)
    if mulOverflow || scaled > maxHistogramWorkBudget { return maxHistogramWorkBudget }
    return max(minHistogramWorkBudget, scaled)
  }

  @inline(__always)
  private static func histogramSpan(_ aStart: Int, _ aEnd: Int, _ bStart: Int, _ bEnd: Int) -> Int64 {
    let oldSpan = aEnd > aStart ? Int64(aEnd - aStart) : 0
    let newSpan = bEnd > bStart ? Int64(bEnd - bStart) : 0
    let (span, overflow) = oldSpan.addingReportingOverflow(newSpan)
    return overflow ? Int64.max : span
  }

  @inline(__always)
  private static func consumeHistogramWork(_ budget: inout Int64, by amount: Int64) -> Bool {
    if amount < 0 || amount > budget {
      budget = -1
      return false
    }
    budget -= amount
    return true
  }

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
    var workBudget = histogramWorkBudget(
      oldLen: initialA1 - initialA0, newLen: initialB1 - initialB0)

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
      let span = histogramSpan(aStart, aEnd, bStart, bEnd)
      if !consumeHistogramWork(&workBudget, by: span) {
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
          var maxSize = histogramSpan(gaps[0].a0, gaps[0].a1, gaps[0].b0, gaps[0].b1)
          for g in 1..<gaps.count {
            let sz = histogramSpan(gaps[g].a0, gaps[g].a1, gaps[g].b0, gaps[g].b1)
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
      candidates: while j < bEnd && workBudget >= 0 {
        let id = newIDs[j]
        let freq = counts[id]
        if freq > 0 && freq <= histogramMaxOccurrences && freq <= bestFreq {
          var pos = head[id]
          var nextJ = j + 1
          while pos >= 0 {
            if !consumeHistogramWork(&workBudget, by: 1) {
              break
            }
            var la = pos
            var lb = j
            var minFreq = freq
            while la > aStart && lb > bStart && oldIDs[la - 1] == newIDs[lb - 1] {
              if !consumeHistogramWork(&workBudget, by: 1) { break candidates }
              la -= 1
              lb -= 1
              let f = counts[oldIDs[la]]
              if f < minFreq { minFreq = f }
            }
            var ra = pos + 1
            var rb = j + 1
            while ra < aEnd && rb < bEnd && oldIDs[ra] == newIDs[rb] {
              if !consumeHistogramWork(&workBudget, by: 1) { break candidates }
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
        let leftSize = histogramSpan(leftA0, leftA1, leftB0, leftB1)
        let rightSize = histogramSpan(rightA0, rightA1, rightB0, rightB1)
        // Push the larger subproblem first so stack depth stays O(log N).
        if leftSize >= rightSize {
          if leftSize > 0 { stack.append((leftA0, leftA1, leftB0, leftB1)) }
          if rightSize > 0 { stack.append((rightA0, rightA1, rightB0, rightB1)) }
        } else {
          if rightSize > 0 { stack.append((rightA0, rightA1, rightB0, rightB1)) }
          if leftSize > 0 { stack.append((leftA0, leftA1, leftB0, leftB1)) }
        }
      } else {
        // Every common element exceeded `histogramMaxOccurrences` or work budget ran out; finish cleanly.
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
        out += operations(old: old, new: new, markup: false, insideTag: true)
      }
    }
    while i < input.count {
      if input[i].0 == .delete, i + 1 < input.count, input[i + 1].0 == .insert {
        let (combinedBytes, byteOverflow) = input[i].1.utf8.count.addingReportingOverflow(
          input[i + 1].1.utf8.count)
        if !byteOverflow && combinedBytes <= maxRefinementLineBytes {
          let delBytes = Array(input[i].1.utf8)
          let insBytes = Array(input[i + 1].1.utf8)
          if let delSlices = markupTokenSlices(in: delBytes, maxTokens: maxRefinementTokensPerPair),
            let insSlices = markupTokenSlices(
              in: insBytes, maxTokens: maxRefinementTokensPerPair - delSlices.count)
          {
            let delTokens = delSlices.map { String(decoding: delBytes[$0.start..<$0.end], as: UTF8.self) }
            let insTokens = insSlices.map { String(decoding: insBytes[$0.start..<$0.end], as: UTF8.self) }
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
    var unlimited = Int.max
    return balanced(kinds, budget: &unlimited)
  }

  static func balanced(_ kinds: ArraySlice<TagKind>, budget: inout Int) -> Bool {
    var open: [[UInt8]] = []
    for kind in kinds {
      guard budget > 0 else { return false }
      budget -= 1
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
    let a = x.utf8
    let b = y.utf8
    guard a.count == b.count else { return false }
    return a.elementsEqual(b)
  }

  /// Each insertion or deletion standing alone between two equalities,
  /// slid by whole tokens to the earliest place where it is balanced XML;
  /// left where it was if none is.
  static func balancedSlides(_ input: [(Operation, String)]) -> [(Operation, String)] {
    var diffs = input
    var balanceBudget = 200_000
    var index = 0
    while index < diffs.count && balanceBudget > 0 {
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
      guard length > 0 else {
        index += 1
        continue
      }
      var lowest = left.count
      while lowest > 0 && same(stretch[lowest - 1], stretch[lowest - 1 + length]) { lowest -= 1 }
      var highest = left.count
      while highest + length < stretch.count && same(stretch[highest], stretch[highest + length]) { highest += 1 }
      var chosen: Int? = nil
      if highest > lowest {
        // `stretch[i] == stretch[i + length]` for every `i in lowest..<highest`, so
        // every candidate window is a cyclic rotation of `kinds[0..<length]` and any
        // offset >= `length` repeats an earlier identical window.
        let maxShift = min(highest - lowest, length - 1)
        let sliceStart = lowest
        let sliceEnd = lowest + maxShift + length
        let kinds = stretch[sliceStart..<sliceEnd].map(tagKind)
        var prefixDepth = [Int](repeating: 0, count: length)
        var depth = 0
        var minDepth = 0
        for k in 0..<length {
          prefixDepth[k] = depth
          if depth < minDepth { minDepth = depth }
          switch kinds[k] {
          case .start: depth += 1
          case .end: depth -= 1
          case .other: break
          }
        }
        let netDepth = depth
        if netDepth == 0 {
          var offset = 0
          while offset <= maxShift && chosen == nil && balanceBudget > 0 {
            if prefixDepth[offset] == minDepth {
              if balanced(kinds[offset..<(offset + length)], budget: &balanceBudget) {
                chosen = lowest + offset
              }
            }
            offset += 1
          }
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

  /// What a character is to the tokenizer, backed by pinned Unicode 16.0.0
  /// integer tables (Embedded Swift / WASM safe): white space (ASCII, NBSP,
  /// NEL, Ogham space, General Punctuation and CJK spaces); punctuation
  /// (printable non-word ASCII preserving `_` as a word character, common
  /// mathematical/commercial signs `× ÷ ⁄ ⁒ −`, and all Unicode 16.0.0
  /// `Pc`/`Pd`/`Pe`/`Pf`/`Pi`/`Po`/`Ps` scalars); every other scalar a word's.
  enum CharacterClass {
    case space, word, punctuation

    init(_ value: UInt32) {
      if value < 0x80 {
        switch value {
        case 0x20, 0x09, 0x0A, 0x0B, 0x0C, 0x0D:
          self = .space
        // Letters, digits, and underscore.
        case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x5F:
          self = .word
        case 0x21...0x7E:
          self = .punctuation
        default:
          self = .word
        }
        return
      }
      switch value {
      case 0x85, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000:
        self = .space
      // Non-punctuation mathematical/commercial signs tokenized standalone.
      case 0xD7, 0xF7, 0x2044, 0x2052, 0x2212:
        self = .punctuation
      default:
        self = UnicodeTables.isPunctuation(value) ? .punctuation : .word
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
      if index > 0 { out.append(separator) }
      out.append(part)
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

    var hasFormula: Bool {
      tokens.contains { token in
        if case .formula = token.kind { return true }
        return false
      }
    }

    fileprivate func sameFormulas(as other: RenderedLine) -> Bool {
      var j = 0
      for token in tokens {
        guard case .formula = token.kind else { continue }
        while j < other.tokens.count {
          if case .formula = other.tokens[j].kind { break }
          j += 1
        }
        guard j < other.tokens.count, DiffEngine.same(token.text, other.tokens[j].text),
          Self.sameStyle(token.style, other.tokens[j].style)
        else { return false }
        j += 1
      }
      for token in other.tokens[j...] {
        if case .formula = token.kind { return false }
      }
      return true
    }

    fileprivate static func formulaRanges(_ lines: [RenderedLine]) -> [Range<Int>] {
      var ranges: [Range<Int>] = []
      var offset = 0
      for (index, line) in lines.enumerated() {
        if index > 0 { offset += 1 }
        for token in line.tokens {
          let end = offset + token.text.utf8.count
          if case .formula = token.kind, offset < end { ranges.append(offset..<end) }
          offset = end
        }
      }
      return ranges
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

    private static func sameStyle(_ a: [String], _ b: [String]) -> Bool {
      guard a.count == b.count else { return false }
      var i = 0
      while i < a.count {
        if !DiffEngine.same(a[i], b[i]) { return false }
        i += 1
      }
      return true
    }

    private static func analyzeTextBytes(
      _ utf8: [UInt8], foldLookalikes: Bool
    ) -> (nonSpace: [UInt8], hasLeadingSpace: Bool, hasTrailingSpace: Bool, hasInternalSpace: Bool) {
      let count = utf8.count
      var nonSpace: [UInt8] = []
      if !foldLookalikes { nonSpace.reserveCapacity(count) }
      var seenNonSpace = false
      var hasLeadingSpace = false
      var hasInternalSpace = false
      var pendingSpace = false
      var spanStart = -1
      var i = 0
      while i < count {
        let next = DiffEngine.nextGraphemeClusterEnd(in: utf8, from: i)
        if case .space = DiffEngine.clusterClass(in: utf8, from: i, to: next) {
          if spanStart >= 0 {
            if foldLookalikes {
              DiffEngine.appendSkeletonBytes(from: utf8, start: spanStart, end: i, to: &nonSpace)
            } else {
              nonSpace.append(contentsOf: utf8[spanStart..<i])
            }
            spanStart = -1
          }
          if !seenNonSpace {
            hasLeadingSpace = true
          } else {
            pendingSpace = true
          }
        } else {
          if pendingSpace {
            hasInternalSpace = true
            pendingSpace = false
          }
          seenNonSpace = true
          if spanStart < 0 { spanStart = i }
        }
        i = next
      }
      if spanStart >= 0 {
        if foldLookalikes {
          DiffEngine.appendSkeletonBytes(from: utf8, start: spanStart, end: count, to: &nonSpace)
        } else {
          nonSpace.append(contentsOf: utf8[spanStart..<count])
        }
      }
      return (nonSpace, hasLeadingSpace, pendingSpace, hasInternalSpace)
    }

    private static func encodeStructure(
      _ lines: [RenderedLine],
      includeBlockBoundaries: Bool,
      includeFigureGeometry: Bool,
      foldLookalikes: Bool
    ) -> [UInt8] {
      var bytes: [UInt8] = []
      var activeTextStyle: [String]? = nil
      var activeRawText: [UInt8] = []
      var pendingLineBreak = false
      var blockBoundaryIndex = 0
      var hasPreviousRole = false
      var previousRole = ""

      func flushTextRun() {
        guard let style = activeTextStyle else { return }
        let analyzed = analyzeTextBytes(activeRawText, foldLookalikes: foldLookalikes)
        if !analyzed.nonSpace.isEmpty {
          bytes.append(1)
          DiffEngine.appendVarint(style.count, to: &bytes)
          for name in style { DiffEngine.appendLengthPrefixed(name, to: &bytes) }
          if !style.isEmpty {
            let flags: UInt8 =
              (analyzed.hasLeadingSpace ? 1 : 0)
              | (analyzed.hasTrailingSpace ? 2 : 0)
              | (analyzed.hasInternalSpace ? 4 : 0)
            bytes.append(flags)
          }
          DiffEngine.appendVarint(analyzed.nonSpace.count, to: &bytes)
          bytes.append(contentsOf: analyzed.nonSpace)
        } else if !style.isEmpty && (analyzed.hasLeadingSpace || analyzed.hasTrailingSpace) {
          bytes.append(4)
          DiffEngine.appendVarint(style.count, to: &bytes)
          for name in style { DiffEngine.appendLengthPrefixed(name, to: &bytes) }
        }
        activeTextStyle = nil
        activeRawText.removeAll(keepingCapacity: true)
        pendingLineBreak = false
      }

      func emitBlockBoundary(opensBlock: Bool, role: String) {
        flushTextRun()
        bytes.append(5)
        DiffEngine.appendVarint(blockBoundaryIndex, to: &bytes)
        bytes.append(opensBlock ? 1 : 0)
        DiffEngine.appendLengthPrefixed(role, to: &bytes)
        blockBoundaryIndex += 1
        hasPreviousRole = true
        previousRole = role
      }

      for (lineIndex, line) in lines.enumerated() {
        if includeBlockBoundaries {
          if !hasPreviousRole || line.opensBlock || !DiffEngine.same(line.role, previousRole) {
            emitBlockBoundary(opensBlock: line.opensBlock, role: line.role)
          } else if lineIndex > 0, let _ = activeTextStyle, !activeRawText.isEmpty {
            pendingLineBreak = true
          }
        }
        for token in line.tokens {
          switch token.kind {
          case .figure:
            flushTextRun()
            bytes.append(3)
            if includeFigureGeometry {
              DiffEngine.appendVarint(token.style.count, to: &bytes)
              for name in token.style { DiffEngine.appendLengthPrefixed(name, to: &bytes) }
            }
            let captionNonSpace = analyzeTextBytes(
              Array(token.text.utf8), foldLookalikes: foldLookalikes
            ).nonSpace
            DiffEngine.appendVarint(captionNonSpace.count, to: &bytes)
            bytes.append(contentsOf: captionNonSpace)
          case .formula:
            flushTextRun()
            bytes.append(2)
            DiffEngine.appendVarint(token.style.count, to: &bytes)
            for name in token.style { DiffEngine.appendLengthPrefixed(name, to: &bytes) }
            DiffEngine.appendLengthPrefixed(token.text, to: &bytes)
          case .text:
            guard !token.text.utf8.isEmpty else { continue }
            if let curStyle = activeTextStyle, Self.sameStyle(curStyle, token.style) {
              if pendingLineBreak {
                activeRawText.append(0x0A)
                pendingLineBreak = false
              }
              activeRawText.append(contentsOf: token.text.utf8)
            } else {
              flushTextRun()
              activeTextStyle = token.style
              activeRawText.append(contentsOf: token.text.utf8)
              pendingLineBreak = false
            }
          }
        }
      }
      flushTextRun()
      return bytes
    }

    /// Length-prefixed token-structure fingerprint ignoring figure geometry
    /// (`style` on `.figure`) while preserving each styled `.text` run's
    /// normalized non-space content, styled-whitespace boundaries, `.formula`
    /// tokens, and `.figure` caption content.
    func nonFigureTokenStructureKey(foldLookalikes: Bool = false) -> [UInt8] {
      Self.encodeStructure(
        [self],
        includeBlockBoundaries: false,
        includeFigureGeometry: false,
        foldLookalikes: foldLookalikes)
    }

    /// Block-level structural fingerprint capturing every non-whitespace
    /// presentation fact across a run of rendered lines: block boundaries and
    /// role transitions, figure regions, atomic formulas, styled text runs,
    /// and styled whitespace boundaries.
    private static func structuralBlockSignature(_ lines: [RenderedLine]) -> [UInt8] {
      encodeStructure(
        lines,
        includeBlockBoundaries: true,
        includeFigureGeometry: true,
        foldLookalikes: false)
    }

    /// True only when `old` and `new` share identical structural metadata
    /// (figure regions, block breaks, roles, formulas, and non-whitespace
    /// styles) so a pure whitespace reflow classification will not conceal any
    /// structural edit.
    static func canReflow(old: [RenderedLine], new: [RenderedLine]) -> Bool {
      guard !old.isEmpty, !new.isEmpty else { return false }
      if old.count == new.count {
        var i = 0
        while i < old.count {
          if old[i].opensBlock != new[i].opensBlock { return false }
          if !DiffEngine.same(old[i].role, new[i].role) { return false }
          i += 1
        }
      } else {
        if old[0].opensBlock != new[0].opensBlock { return false }
        let sharedRole = old[0].role
        var i = 1
        while i < old.count {
          if old[i].opensBlock { return false }
          if !DiffEngine.same(old[i].role, sharedRole) { return false }
          i += 1
        }
        var j = 0
        while j < new.count {
          if j > 0 && new[j].opensBlock { return false }
          if !DiffEngine.same(new[j].role, sharedRole) { return false }
          j += 1
        }
      }
      return structuralBlockSignature(old) == structuralBlockSignature(new)
    }
  }

  // MARK: - Characters

  /// Whether two different texts would be read as the same: canonically
  /// equivalent spellings, or dashes, quotes and spaces of one family.
  public static func looksAlike(_ a: String, _ b: String) -> Bool {
    guard !same(a, b) else { return false }
    var left = SkeletonIterator(a)
    var right = SkeletonIterator(b)
    while let scalar = left.next() {
      if right.next() != scalar { return false }
    }
    return right.next() == nil
  }

  private static func folded(_ scalar: UInt32) -> UInt32 {
    switch scalar {
    case 0x2D, 0x2010...0x2015, 0x2212, 0xFE58, 0xFE63, 0xFF0D: return 0x2D
    case 0x27, 0x2018, 0x2019, 0x201B, 0x02BC, 0x2032: return 0x27
    case 0x22, 0x201C, 0x201D, 0x201F, 0x2033: return 0x22
    case 0x20, 0xA0, 0x1680, 0x2000...0x200A, 0x202F, 0x205F, 0x3000: return 0x20
    default: return scalar
    }
  }

  /// Only a run of non-starters can require ordering across the buffer
  /// boundary. Check the decomposed first scalar, including for Tibetan
  /// vowels whose original combining class is zero.
  private struct SkeletonIterator {
    var source: String.UnicodeScalarView.Iterator
    var pending: UInt32?
    var buffer: [UInt32] = []
    var index = 0

    init(_ text: String) {
      source = text.unicodeScalars.makeIterator()
    }

    mutating func next() -> UInt32? {
      if index == buffer.count {
        guard let first = pending ?? source.next()?.value else { return nil }
        pending = nil
        if first < 0xC0 { return folded(first) }
        buffer.removeAll(keepingCapacity: true)
        index = 0
        UnicodeTables.decomposeScalar(first, into: &buffer)
        while let scalar = source.next() {
          let start = buffer.count
          UnicodeTables.decomposeScalar(scalar.value, into: &buffer)
          if start >= 1024 && UnicodeTables.canonicalCombiningClass(buffer[start]) == 0 {
            pending = scalar.value
            buffer.removeSubrange(start...)
            break
          }
        }
        UnicodeTables.canonicalOrder(&buffer)
      }
      let result = folded(buffer[index])
      index += 1
      return result
    }
  }

  static func skeleton(_ text: String) -> [UInt32] {
    var iterator = SkeletonIterator(text)
    var result: [UInt32] = []
    while let scalar = iterator.next() { result.append(scalar) }
    return result
  }

  private static func appendSkeletonBytes(
    from bytes: [UInt8], start: Int, end: Int, to out: inout [UInt8]
  ) {
    let slice = String(decoding: bytes[start..<end], as: UTF8.self)
    var iterator = SkeletonIterator(slice)
    while let scalar = iterator.next() {
      appendVarint(Int(scalar), to: &out)
    }
  }

  /// A whitespace base with a combining mark, or with a preceding Prepend,
  /// belongs to a non-space cluster. Controls always break except for CRLF,
  /// whose two scalars are both whitespace.
  private struct NonSpaceIterator {
    var source: String.UnicodeScalarView.Iterator
    var current: UInt32?
    var precededByPrepend = false

    init(_ text: String) {
      source = text.unicodeScalars.makeIterator()
      current = source.next()?.value
    }

    mutating func next() -> UInt32? {
      while let scalar = current {
        let prepended = precededByPrepend
        precededByPrepend = isGraphemePrepend(scalar)
        current = source.next()?.value
        guard case .space = CharacterClass(scalar) else { return scalar }
        if scalar == 0x0D || scalar == 0x0A || isGraphemeControl(scalar) { continue }
        if prepended { return scalar }
        if let next = current, next == 0x200D || isGraphemeExtend(next) || isGraphemeSpacingMark(next) {
          return scalar
        }
      }
      return nil
    }
  }

  static func withoutSpacesEqual(_ a: String, _ b: String) -> Bool {
    var left = NonSpaceIterator(a)
    var right = NonSpaceIterator(b)
    while let scalar = left.next() {
      if right.next() != scalar { return false }
    }
    return right.next() == nil
  }

  private static func isXMLNameChar(_ scalar: UInt32) -> Bool {
    switch scalar {
    case 0x2D, 0x2E, 0x30...0x39, 0xB7, 0x300...0x36F, 0x203F...0x2040:
      return true
    default:
      return isNameStart(scalar)
    }
  }

  private static func isXMLSpace(_ byte: UInt8) -> Bool {
    byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
  }

  private static func scanXMLName(in bytes: [UInt8], from start: Int, limit: Int) -> Int? {
    guard start < limit, let first = decodeUTF8Scalar(bytes, at: start), first.next <= limit,
      isNameStart(first.scalar)
    else { return nil }
    var i = first.next
    while i < limit, let next = decodeUTF8Scalar(bytes, at: i), next.next <= limit,
      isXMLNameChar(next.scalar)
    {
      i = next.next
    }
    return i
  }

  private struct ParsedXMLAttribute {
    let name: Range<Int>
    let equalsIndex: Int
    let quote: UInt8
    let value: Range<Int>
  }

  private struct ParsedXMLStartTag {
    let selfClosing: Bool
    let name: Range<Int>
    let attributes: [ParsedXMLAttribute]
  }

  private static func parseXMLEndTagName(in bytes: [UInt8], from start: Int, to end: Int) -> Range<Int>? {
    guard end - start >= 4, bytes[start] == 0x3C, bytes[start + 1] == 0x2F,
      bytes[end - 1] == 0x3E
    else { return nil }
    let bodyEnd = end - 1
    guard let nameEnd = scanXMLName(in: bytes, from: start + 2, limit: bodyEnd) else { return nil }
    var i = nameEnd
    while i < bodyEnd {
      guard isXMLSpace(bytes[i]) else { return nil }
      i += 1
    }
    return (start + 2)..<nameEnd
  }

  private static func parseXMLStartTag(in bytes: [UInt8], from start: Int, to end: Int) -> ParsedXMLStartTag? {
    guard end - start >= 3, bytes[start] == 0x3C, bytes[end - 1] == 0x3E else { return nil }
    let second = bytes[start + 1]
    if second == 0x21 || second == 0x3F || second == 0x2F { return nil }
    let selfClosing = bytes[end - 2] == 0x2F
    let bodyEnd = selfClosing ? end - 2 : end - 1
    guard let nameEnd = scanXMLName(in: bytes, from: start + 1, limit: bodyEnd) else { return nil }
    let nameRange = (start + 1)..<nameEnd
    var attributes: [ParsedXMLAttribute] = []
    var i = nameEnd
    while i < bodyEnd {
      let wsStart = i
      while i < bodyEnd && isXMLSpace(bytes[i]) { i += 1 }
      if i == bodyEnd { break }
      // XML 1.0 requires whitespace between element name and attributes, and between attributes.
      guard i > wsStart else { return nil }
      guard let attrNameEnd = scanXMLName(in: bytes, from: i, limit: bodyEnd) else { return nil }
      let attrName = i..<attrNameEnd
      i = attrNameEnd
      while i < bodyEnd && isXMLSpace(bytes[i]) { i += 1 }
      guard i < bodyEnd && bytes[i] == 0x3D else { return nil }  // '='
      let equalsIndex = i
      i += 1
      while i < bodyEnd && isXMLSpace(bytes[i]) { i += 1 }
      guard i < bodyEnd && (bytes[i] == 0x22 || bytes[i] == 0x27) else { return nil }
      let quote = bytes[i]
      i += 1
      let valStart = i
      while i < bodyEnd && bytes[i] != quote { i += 1 }
      guard i < bodyEnd && bytes[i] == quote else { return nil }
      let valEnd = i
      i += 1
      attributes.append(
        ParsedXMLAttribute(
          name: attrName, equalsIndex: equalsIndex, quote: quote, value: valStart..<valEnd))
    }
    return ParsedXMLStartTag(selfClosing: selfClosing, name: nameRange, attributes: attributes)
  }

  private enum MarkupSpanKind: Equatable {
    case text
    case tagSpace
    case startTagName
    case endTagName
    case attrName
    case attrEquals
    case attrValue
    case tagClose
    case selfClose
    case entity
    case opaque
  }

  private struct MarkupSpan {
    let start: Int
    let end: Int
    let kind: MarkupSpanKind
  }

  /// True when an incomplete `<...` extending to EOF opens a comment, CDATA,
  /// processing instruction, declaration, or a tag with an unclosed attribute
  /// quote—none of which may collapse internal whitespace.
  private static func isUnclosedOpaqueMarkup(_ bytes: [UInt8], at start: Int) -> Bool {
    let n = bytes.count
    guard start + 1 < n else { return false }
    let second = bytes[start + 1]
    if second == 0x21 || second == 0x3F { return true }
    guard isValidTagStart(bytes, at: start) else { return false }
    var quote: UInt8 = 0
    var i = start + 1
    while i < n {
      let b = bytes[i]
      if quote != 0 {
        if b == quote { quote = 0 }
      } else if b == 0x22 || b == 0x27 {
        quote = b
      } else if b == 0x3C {
        return false
      }
      i += 1
    }
    return quote != 0
  }

  /// Partitions a complete XML byte buffer into sorted, non-overlapping lexical
  /// spans in O(N) time, preserving quoted-attribute, comment, CDATA, PI, and
  /// declaration state across line boundaries.
  private static func buildMarkupSpans(in bytes: [UInt8]) -> [MarkupSpan] {
    var spans: [MarkupSpan] = []
    let n = bytes.count
    guard n > 0 else { return spans }

    func appendSpan(_ start: Int, _ end: Int, _ kind: MarkupSpanKind) {
      guard start < end else { return }
      if let last = spans.last, last.kind == kind, last.end == start,
        kind == .text || kind == .tagSpace
      {
        spans[spans.count - 1] = MarkupSpan(start: last.start, end: end, kind: kind)
      } else {
        spans.append(MarkupSpan(start: start, end: end, kind: kind))
      }
    }

    func emitAtomic(_ start: Int, _ end: Int) {
      guard start < end else { return }
      if bytes[start] == 0x26 {
        appendSpan(start, end, .entity)
        return
      }
      if let nameRange = parseXMLEndTagName(in: bytes, from: start, to: end) {
        appendSpan(start, nameRange.upperBound, .endTagName)
        appendSpan(nameRange.upperBound, end - 1, .tagSpace)
        appendSpan(end - 1, end, .tagClose)
        return
      }
      if let tag = parseXMLStartTag(in: bytes, from: start, to: end) {
        appendSpan(start, tag.name.upperBound, .startTagName)
        var cursor = tag.name.upperBound
        for attr in tag.attributes {
          appendSpan(cursor, attr.name.lowerBound, .tagSpace)
          appendSpan(attr.name.lowerBound, attr.name.upperBound, .attrName)
          appendSpan(attr.name.upperBound, attr.equalsIndex, .tagSpace)
          appendSpan(attr.equalsIndex, attr.equalsIndex + 1, .attrEquals)
          let quotedStart = attr.value.lowerBound - 1
          let quotedEnd = attr.value.upperBound + 1
          appendSpan(attr.equalsIndex + 1, quotedStart, .tagSpace)
          appendSpan(quotedStart, quotedEnd, .attrValue)
          cursor = quotedEnd
        }
        let closeStart = tag.selfClosing ? (end - 2) : (end - 1)
        appendSpan(cursor, closeStart, .tagSpace)
        appendSpan(closeStart, end, tag.selfClosing ? .selfClose : .tagClose)
        return
      }
      appendSpan(start, end, .opaque)
    }

    var textStart = 0
    var i = 0
    while i < n {
      let b = bytes[i]
      if b == 0x26, let refEnd = referenceEnd(bytes, at: i) {
        appendSpan(textStart, i, .text)
        appendSpan(i, refEnd, .entity)
        textStart = refEnd
        i = refEnd
        continue
      }
      if b == 0x3C {
        let tag = tagEnd(bytes, at: i)
        if tag.complete {
          appendSpan(textStart, i, .text)
          emitAtomic(i, tag.end)
          textStart = tag.end
          i = tag.end
          continue
        }
        if tag.end == n && isUnclosedOpaqueMarkup(bytes, at: i) {
          appendSpan(textStart, i, .text)
          appendSpan(i, n, .opaque)
          textStart = n
          i = n
          continue
        }
        var j = i + 1
        while j < tag.end {
          if bytes[j] == 0x26, let refEnd = referenceEnd(bytes, at: j) {
            appendSpan(textStart, j, .text)
            appendSpan(j, refEnd, .entity)
            textStart = refEnd
            j = refEnd
            continue
          }
          j += 1
        }
        i = tag.end > j ? tag.end : j
        continue
      }
      i += 1
    }
    appendSpan(textStart, n, .text)
    return spans
  }

  /// Immutable document-level XML lexical index supporting O(log S + K)
  /// spacing-equality queries over arbitrary line or multi-line hunk ranges.
  private struct MarkupLexicon {
    let bytes: [UInt8]
    let spans: [MarkupSpan]

    init(_ bytes: [UInt8]) {
      self.bytes = bytes
      self.spans = DiffEngine.buildMarkupSpans(in: bytes)
    }

    private func firstSpanEndingAfter(_ pos: Int) -> Int {
      var lo = 0
      var hi = spans.count
      while lo < hi {
        let mid = lo + ((hi - lo) >> 1)
        if spans[mid].end <= pos {
          lo = mid + 1
        } else {
          hi = mid
        }
      }
      return lo
    }

    private func contextKind(for range: Range<Int>) -> MarkupSpanKind {
      guard !spans.isEmpty else { return .text }
      if range.isEmpty {
        let pos = range.lowerBound
        let idx = firstSpanEndingAfter(pos)
        if idx < spans.count {
          let span = spans[idx]
          if span.start < pos && pos < span.end {
            return span.kind
          }
        }
        return .text
      }
      let idx = firstSpanEndingAfter(range.lowerBound)
      if idx < spans.count && spans[idx].start < range.upperBound {
        return spans[idx].kind
      }
      return .text
    }

    private func clippedSignificantSpans(in range: Range<Int>) -> [MarkupSpan] {
      var out: [MarkupSpan] = []
      if range.isEmpty {
        let ctx = contextKind(for: range)
        if ctx == .attrValue || ctx == .opaque || ctx == .entity {
          out.append(MarkupSpan(start: range.lowerBound, end: range.upperBound, kind: ctx))
        }
        return out
      }
      var idx = firstSpanEndingAfter(range.lowerBound)
      while idx < spans.count && spans[idx].start < range.upperBound {
        let span = spans[idx]
        let s = span.start > range.lowerBound ? span.start : range.lowerBound
        let e = span.end < range.upperBound ? span.end : range.upperBound
        if s < e {
          switch span.kind {
          case .tagSpace:
            break
          case .text:
            if !DiffEngine.isWhitespaceOnlySpan(bytes, from: s, to: e) {
              out.append(MarkupSpan(start: s, end: e, kind: .text))
            }
          default:
            out.append(MarkupSpan(start: s, end: e, kind: span.kind))
          }
        }
        idx += 1
      }
      return out
    }

    static func spacingEqual(
      _ a: MarkupLexicon, _ rangeA: Range<Int>,
      _ b: MarkupLexicon, _ rangeB: Range<Int>
    ) -> Bool {
      let spansA = a.clippedSignificantSpans(in: rangeA)
      let spansB = b.clippedSignificantSpans(in: rangeB)
      guard spansA.count == spansB.count else { return false }
      if spansA.isEmpty {
        return a.contextKind(for: rangeA) == b.contextKind(for: rangeB)
      }
      var idx = 0
      while idx < spansA.count {
        let sA = spansA[idx]
        let sB = spansB[idx]
        guard sA.kind == sB.kind else { return false }
        if sA.kind == .text {
          let textA = String(decoding: a.bytes[sA.start..<sA.end], as: UTF8.self)
          let textB = String(decoding: b.bytes[sB.start..<sB.end], as: UTF8.self)
          guard DiffEngine.withoutSpacesEqual(textA, textB) else { return false }
        } else {
          guard DiffEngine.sliceEquals(a.bytes, sA.start, sA.end, b.bytes, sB.start, sB.end)
          else { return false }
        }
        idx += 1
      }
      return true
    }
  }

  private static func isWhitespaceOnlySpan(_ bytes: [UInt8], from start: Int, to end: Int) -> Bool {
    var allASCIIWS = true
    var i = start
    while i < end {
      let b = bytes[i]
      if b != 0x20 && b != 0x09 && b != 0x0A && b != 0x0D {
        allASCIIWS = false
        break
      }
      i += 1
    }
    if allASCIIWS { return true }
    var iter = NonSpaceIterator(String(decoding: bytes[start..<end], as: UTF8.self))
    return iter.next() == nil
  }

  /// Markup-aware spacing equality: requires identical XML token structure,
  /// element names, attribute names, attribute values, and opaque markup tokens,
  /// allowing only whitespace differences in text spans or XML tag syntax.
  static func markupSpacingEqual(_ a: String, _ b: String) -> Bool {
    guard withoutSpacesEqual(a, b) else { return false }
    let bytesA = Array(a.utf8)
    let bytesB = Array(b.utf8)
    let lexA = MarkupLexicon(bytesA)
    let lexB = MarkupLexicon(bytesB)
    return MarkupLexicon.spacingEqual(lexA, 0..<bytesA.count, lexB, 0..<bytesB.count)
  }

  private static func skeletonEqual(_ a: String, _ b: String) -> Bool {
    if same(a, b) { return true }
    var left = SkeletonIterator(a)
    var right = SkeletonIterator(b)
    while let scalar = left.next() {
      if right.next() != scalar { return false }
    }
    return right.next() == nil
  }

  private static func skeletonHashAndCount(_ text: String) -> (hash: UInt64, count: Int) {
    var h: UInt64 = 0xcbf2_9ce4_8422_2325
    let prime: UInt64 = 0x0000_0100_0000_01B3
    var count = 0
    var iterator = SkeletonIterator(text)
    while let scalar = iterator.next() {
      h = (h ^ UInt64(scalar & 0xFF)) &* prime
      h = (h ^ UInt64((scalar >> 8) & 0xFF)) &* prime
      h = (h ^ UInt64((scalar >> 16) & 0xFF)) &* prime
      h = (h ^ UInt64((scalar >> 24) & 0xFF)) &* prime
      count += 1
    }
    return (h, count)
  }

  /// Assigns exact canonical-skeleton equivalence class IDs across `removed` and `added`
  /// (with `-1` for empty lines) using hash grouping plus exact verification against
  /// bucket representatives. Pure integer sorting avoids `String` hashing/equality (WASM-safe).
  private static func canonicalSkeletonIDs(
    _ removed: [String], _ added: [String]
  ) -> (old: [Int], new: [Int]) {
    var oldIDs = [Int](repeating: -1, count: removed.count)
    var newIDs = [Int](repeating: -1, count: added.count)
    var entries: [(hash: UInt64, count: Int, combinedIndex: Int)] = []
    entries.reserveCapacity(removed.count + added.count)
    for (i, line) in removed.enumerated() where !line.utf8.isEmpty {
      let hc = skeletonHashAndCount(line)
      entries.append((hc.hash, hc.count, i))
    }
    for (j, line) in added.enumerated() where !line.utf8.isEmpty {
      let hc = skeletonHashAndCount(line)
      entries.append((hc.hash, hc.count, removed.count + j))
    }
    entries.sort { lhs, rhs in
      if lhs.hash != rhs.hash { return lhs.hash < rhs.hash }
      return lhs.count < rhs.count
    }

    func lineAt(_ combinedIndex: Int) -> String {
      combinedIndex < removed.count ? removed[combinedIndex] : added[combinedIndex - removed.count]
    }
    func setID(_ combinedIndex: Int, _ id: Int) {
      if combinedIndex < removed.count {
        oldIDs[combinedIndex] = id
      } else {
        newIDs[combinedIndex - removed.count] = id
      }
    }

    var nextID = 0
    var groupStart = 0
    while groupStart < entries.count {
      let h = entries[groupStart].hash
      let c = entries[groupStart].count
      var groupEnd = groupStart + 1
      while groupEnd < entries.count && entries[groupEnd].hash == h && entries[groupEnd].count == c {
        groupEnd += 1
      }
      if groupEnd - groupStart == 1 {
        setID(entries[groupStart].combinedIndex, nextID)
        nextID += 1
      } else {
        var reps: [(repIndex: Int, id: Int)] = []
        var k = groupStart
        while k < groupEnd {
          let idx = entries[k].combinedIndex
          let text = lineAt(idx)
          var assigned = -1
          for rep in reps {
            if skeletonEqual(text, lineAt(rep.repIndex)) {
              assigned = rep.id
              break
            }
          }
          if assigned < 0 {
            assigned = nextID
            nextID += 1
            reps.append((idx, assigned))
          }
          setID(idx, assigned)
          k += 1
        }
      }
      groupStart = groupEnd
    }
    return (oldIDs, newIDs)
  }

  private static func withoutSpacesBytes(_ bytes: [UInt8]) -> [UInt8] {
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

  static func withoutSpaces(_ text: String) -> [UInt8] {
    withoutSpacesBytes(Array(text.utf8))
  }
}
