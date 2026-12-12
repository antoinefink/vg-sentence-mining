import FluidAudio

/// A value snapshot of the speaker turns that can match one recognition window.
struct SpeakerWindow {
    private struct Turn {
        let speaker: Int
        let start: Double
        let end: Double
    }

    static let tolerance = 0.6
    private var turns: [Turn] = []

    init(speakers: [Int: DiarizerSpeaker], offset: Double, start: Double, end: Double, previous: SpeakerWindow? = nil) {
        let lower = start - Self.tolerance, upper = end + Self.tolerance
        if let previous {
            // Finalization pads to a frame boundary. That padding must not
            // compete with real speech from the next diarizer session.
            for turn in previous.turns where turn.end >= lower && turn.start <= upper && turn.start < offset {
                turns.append(Turn(speaker: turn.speaker, start: turn.start, end: min(turn.end, offset)))
            }
        }
        for speaker in speakers.values {
            // Both lists are chronological for a given speaker. Walk only
            // the tail, including long turns that began before the window.
            for segments in [speaker.finalizedSegments, speaker.tentativeSegments] {
                for segment in segments.reversed() {
                    let end = offset + Double(segment.endTime)
                    if end < lower { break }
                    let start = offset + Double(segment.startTime)
                    if start <= upper {
                        turns.append(Turn(speaker: segment.speakerIndex, start: start, end: end))
                    }
                }
            }
        }
    }

    func speaker(start: Double, end: Double) -> Int? {
        var best: Int?
        var bestScore = -Double.infinity
        for turn in turns {
            // Signed overlap is negative distance for disjoint intervals.
            let score = min(end, turn.end) - max(start, turn.start)
            if score >= -Self.tolerance, score > bestScore {
                best = turn.speaker
                bestScore = score
            }
        }
        return best
    }
}
