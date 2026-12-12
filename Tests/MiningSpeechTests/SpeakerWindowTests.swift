import FluidAudio
@testable import MiningSpeech
import Testing

@Test func speakersUseGreatestOverlapThenNearestWithinTolerance() {
    let first = DiarizerSpeaker(index: 0), second = DiarizerSpeaker(index: 1)
    first.finalizedSegments = [.init(speakerIndex: 0, startFrame: 0, endFrame: 100, frameDurationSeconds: 1)]
    second.tentativeSegments = [.init(speakerIndex: 1, startFrame: 100, endFrame: 102, frameDurationSeconds: 1)]
    let window = SpeakerWindow(speakers: [0: first, 1: second], offset: 0, start: 98, end: 106)
    #expect(window.speaker(start: 99, end: 100.1) == 0)
    #expect(window.speaker(start: 99.9, end: 101) == 1)
    #expect(window.speaker(start: 102.5, end: 103) == 1)
    #expect(window.speaker(start: 102.7, end: 103) == nil)
}

@Test func pendingWordsKeepTheirSpeakersAcrossDiarizerReset() {
    let old = DiarizerSpeaker(index: 2)
    old.finalizedSegments = (0..<900).map {
        .init(speakerIndex: 2, startFrame: 2 * $0, endFrame: 2 * $0 + 1, frameDurationSeconds: 1)
    }
    let tail = SpeakerWindow(speakers: [2: old], offset: 1800, start: 3568, end: 3600)
    old.finalizedSegments.removeAll()
    let current = DiarizerSpeaker(index: 1)
    current.finalizedSegments = [.init(speakerIndex: 1, startFrame: 0, endFrame: 2, frameDurationSeconds: 1)]
    let window = SpeakerWindow(speakers: [1: current], offset: 3600, start: 3596, end: 3604, previous: tail)
    #expect(window.speaker(start: 3598.2, end: 3598.8) == 2)
    #expect(window.speaker(start: 3599.8, end: 3600.2) == 1)
    #expect(window.speaker(start: 3601, end: 3601.5) == 1)
    #expect(window.speaker(start: 3580, end: 3581) == nil)
    #expect(tail.speaker(start: 2000, end: 2001) == nil)
}

@Test func finalizationPaddingCannotClaimTheNextSpeakersWords() {
    let old = DiarizerSpeaker(index: 0), current = DiarizerSpeaker(index: 1)
    old.finalizedSegments = [.init(speakerIndex: 0, startFrame: 1799, endFrame: 1800, frameDurationSeconds: 1)]
    current.finalizedSegments = [.init(speakerIndex: 1, startFrame: 0, endFrame: 1, frameDurationSeconds: 1)]
    let tail = SpeakerWindow(speakers: [0: old], offset: 0, start: 1792, end: 1799.91)
    let window = SpeakerWindow(speakers: [1: current], offset: 1799.91, start: 1796, end: 1804, previous: tail)
    #expect(window.speaker(start: 1799.92, end: 1799.99) == 1)
}
