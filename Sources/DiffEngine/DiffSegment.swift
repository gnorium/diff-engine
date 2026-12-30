/// A stretch of a line that shares one fate against the line it is paired
/// with: kept, or changed.
public enum DiffSegment: Sendable {
  case unchanged(String)
  case changed(String)

  public var text: String {
    switch self {
    case .unchanged(let t), .changed(let t): return t
    }
  }
}

#if SERVER
  extension DiffSegment: Equatable {
    public static func == (lhs: DiffSegment, rhs: DiffSegment) -> Bool {
      switch (lhs, rhs) {
      case (.unchanged(let a), .unchanged(let b)), (.changed(let a), .changed(let b)):
        return DiffEngine.same(a, b)
      default:
        return false
      }
    }
  }
#endif
