import Foundation

/// Levenshtein distance for callers that only care whether two short terms are within a small
/// limit (vocabulary correction, screen-context hint matching).
///
/// It stops as soon as every cell of a row exceeds the limit, and its two rows live in one
/// stack buffer, so a comparison that fails early costs a few steps and no heap allocation.
enum BoundedEditDistance {
  /// The edit distance between `lhs` and `rhs` when it is at most `maxDistance`; otherwise
  /// `maxDistance + 1` (the exact value past the limit is never needed).
  static func distance<Element: Equatable>(
    _ lhs: [Element],
    _ rhs: [Element],
    maxDistance: Int
  ) -> Int {
    let limit = max(0, maxDistance)
    guard abs(lhs.count - rhs.count) <= limit else { return limit + 1 }
    if lhs.isEmpty { return rhs.count }
    if rhs.isEmpty { return lhs.count }

    let width = rhs.count + 1
    return withUnsafeTemporaryAllocation(of: Int.self, capacity: width * 2) { buffer in
      guard var previous = buffer.baseAddress else { return limit + 1 }
      var current = previous + width
      for index in 0..<width { previous[index] = index }

      for leftIndex in 1...lhs.count {
        current[0] = leftIndex
        var rowMinimum = leftIndex
        let left = lhs[leftIndex - 1]
        for rightIndex in 1..<width {
          let substitution = previous[rightIndex - 1] + (left == rhs[rightIndex - 1] ? 0 : 1)
          let value = min(substitution, previous[rightIndex] + 1, current[rightIndex - 1] + 1)
          current[rightIndex] = value
          if value < rowMinimum { rowMinimum = value }
        }
        if rowMinimum > limit { return limit + 1 }
        swap(&previous, &current)
      }

      let result = previous[width - 1]
      return result > limit ? limit + 1 : result
    }
  }
}
