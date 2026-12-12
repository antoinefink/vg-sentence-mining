import Foundation

/// Aligns overlapping recognition windows using their shared words and approximate timing.
public struct WindowStitcher: Sendable {
    private var history: [SpokenWord] = []
    private var emittedThrough: TimeInterval = -1

    public init() {}

    public mutating func append(_ candidates: [SpokenWord], through cutoff: TimeInterval) -> [SpokenWord] {
        history.removeAll { $0.end < cutoff - 12 }
        guard !candidates.isEmpty else { return [] }
        let previous = history.suffix(10)
        var anchor: Int?

        if !previous.isEmpty {
            for length in stride(from: min(previous.count, candidates.count), through: 1, by: -1) {
                let suffix = previous.suffix(length)
                guard let first = suffix.first, let lastEnd = suffix.lazy.map(\.end).max() else { continue }
                var bestError = Double.infinity
                for end in (length - 1)..<candidates.count {
                    let window = candidates[(end - length + 1)...end]
                    var error: Double = 0
                    let matches = zip(suffix, window).allSatisfy { old, new in
                        let startDifference = abs(old.start - new.start)
                        let endDifference = abs(old.end - new.end)
                        error += startDifference + endDifference
                        return startDifference <= 0.9 && endDifference <= 0.9
                            && Self.normalized(old.text) == Self.normalized(new.text)
                    }
                    // The phrases must overlap, even when individual words shift.
                    // Onsets are ordered, but overlapping words can end out of order.
                    if matches, error < bestError, candidates[end - length + 1].start < lastEnd,
                       window.contains(where: { $0.end > first.start }) {
                        bestError = error
                        anchor = end
                    }
                }
                if anchor != nil { break }
            }
        }

        let remaining = candidates.dropFirst(anchor.map { $0 + 1 } ?? 0)
        // Never anchor past a deferred word when alignments overlap. Adding a window
        // offset can put an exact sample boundary a few ulps past the cutoff.
        let ready = remaining.prefix { $0.end <= cutoff + 1e-9 }
        let fresh = ready.filter { anchor != nil || $0.end > emittedThrough + 0.03 }
        history.append(contentsOf: fresh)
        if let last = fresh.last { emittedThrough = max(emittedThrough, last.end) }
        return fresh
    }

    private static func normalized(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters)).lowercased()
    }
}
