import Foundation

/// Aligns 16 kHz PCM with packet timestamps without moving the session origin.
public struct CaptureAudioTimeline: Sendable {
    public struct Adjustment: Sendable {
        public let silenceSamples: Int
        public let trimmedSamples: Int
        public let offset: TimeInterval
        public let expectedSample: Int
    }

    private static let sampleRate = 16_000.0
    private var sessionStart: Date?
    public private(set) var sampleCount = 0

    public init() {}

    // Date subtraction can put an exact 60 ms or 10 s boundary a fraction
    // of a sample over the limit. Make both decisions in whole samples.
    private static func correctionSamples(for offset: TimeInterval) -> Double {
        let samples = (offset * sampleRate).rounded()
        return abs(samples) <= 0.06 * sampleRate ? 0 : samples
    }

    public static func isDiscontinuity(_ offset: TimeInterval) -> Bool {
        correctionSamples(for: offset) != 0
    }

    public mutating func align(sampleCount packetSamples: Int, at date: Date) throws -> Adjustment {
        guard packetSamples >= 0, date.timeIntervalSince1970.isFinite else {
            throw MiningError.message("The audio capture returned an invalid timestamp.")
        }
        let origin = sessionStart ?? date
        let offset = date.timeIntervalSince(origin) - Double(sampleCount) / Self.sampleRate
        let correction = Self.correctionSamples(for: offset)
        guard correction.isFinite, abs(correction) <= 10 * Self.sampleRate else {
            throw MiningError.message("The audio capture clock jumped \(String(format: "%.3f", offset)) seconds. Start a new capture to restore alignment.")
        }
        let silence = max(0, Int(correction))
        let trim = min(packetSamples, max(0, -Int(correction)))
        let adjustment = Adjustment(silenceSamples: silence, trimmedSamples: trim, offset: offset, expectedSample: sampleCount)
        if packetSamples > 0 {
            sessionStart = origin
            sampleCount += silence + packetSamples - trim
        }
        return adjustment
    }
}
