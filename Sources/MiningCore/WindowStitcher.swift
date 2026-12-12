import Foundation

/// Aligns overlapping recognition windows using their shared words and approximate timing.
public struct WindowStitcher: Sendable {
    private var history: [SpokenWord] = []
    private var emittedThrough: TimeInterval = -1

    public init() {}

    public mutating func append(_ candidates: [SpokenWord], through cutoff: TimeInterval) -> [SpokenWord] {
        history.removeAll { $0.end < cutoff - 12 }
        guard !candidates.isEmpty else { return [] }
        // Punctuation can move between an attached suffix and a separate
        // aligned token. Match the spoken terms and keep the original spelling.
        let previous = history.suffix(10).filter { !$0.bareText.isEmpty }
        let terms = candidates.indices.filter { !candidates[$0].bareText.isEmpty }
        var anchor: Int?

        if !previous.isEmpty {
            for length in stride(from: min(previous.count, terms.count), through: 1, by: -1) {
                let suffix = previous.suffix(length)
                guard let first = suffix.first, let lastEnd = suffix.lazy.map(\.end).max() else { continue }
                var bestError = Double.infinity
                for end in (length - 1)..<terms.count {
                    let window = terms[(end - length + 1)...end]
                    var error: Double = 0
                    let matches = zip(suffix, window).allSatisfy { old, index in
                        let new = candidates[index]
                        let startDifference = abs(old.start - new.start)
                        let endDifference = abs(old.end - new.end)
                        error += startDifference + endDifference
                        return startDifference <= 0.9 && endDifference <= 0.9
                            && old.matchingText == new.matchingText
                    }
                    // The phrases must overlap, even when individual words shift.
                    // Onsets are ordered, but overlapping words can end out of order.
                    if matches, error < bestError, candidates[terms[end - length + 1]].start < lastEnd,
                       window.contains(where: { candidates[$0].end > first.start }) {
                        bestError = error
                        anchor = terms[end]
                    }
                }
                if anchor != nil { break }
            }
        }

        var remaining = candidates.dropFirst(anchor.map { $0 + 1 } ?? 0)
        if let anchor {
            let matched = candidates[anchor]
            remaining = remaining.drop { $0.start == matched.start && $0.end == matched.end && $0.bareText.isEmpty }
        }
        // Never anchor past a deferred word when alignments overlap. Adding a window
        // offset can put an exact sample boundary a few ulps past the cutoff.
        let ready = remaining.prefix { $0.end <= cutoff + 1e-9 }
        let fresh = ready.filter { anchor != nil || $0.end > emittedThrough + 0.03 }
        history.append(contentsOf: fresh)
        if let last = fresh.last { emittedThrough = max(emittedThrough, last.end) }
        return fresh
    }
}
