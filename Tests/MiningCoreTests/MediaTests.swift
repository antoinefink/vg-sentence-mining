import AVFoundation
import Foundation
import Testing
@testable import MiningCore

@Test @MainActor func newScreenshotsMatchTheSameInclusiveWindowAsStoredFrames() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("vg-nearby-\(UUID())")
    defer { try? FileManager.default.removeItem(at: directory) }
    let media = try SessionMedia(bufferDirectory: directory)
    let start = Date()
    let frames = try [-4.1, -4.0, -0.5, 0.0, 3.9, 4.0, 4.1].map {
        try media.addScreenshot(Data([1]), date: start.addingTimeInterval($0))
    }
    let stored = media.nearbyScreenshots(at: start)
    #expect(stored.map(\.id) == frames[1...5].map(\.id))
    #expect(frames.filter { $0.isNear(start) }.map(\.id) == stored.map(\.id))
}

@Test @MainActor func extractsOriginalSamplesAcrossDiskChunksAndExpiresMedia() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("vg-media-test-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    let media = try SessionMedia(bufferDirectory: directory)
    let date = Date(timeIntervalSince1970: 1000)
    let first = Array(repeating: Float(0.25), count: 16000)
    let second = Array(repeating: Float(-0.25), count: 16000)
    try media.appendAudio(first + second, date: date)
    try media.addScreenshot(Data([1, 2, 3]), date: date)
    let frame = try #require(media.screenshots.first)
    let clip = try media.audioClip(start: 0.5, end: 1.5, now: date.addingTimeInterval(2))
    let file = try AVAudioFile(forReading: clip)
    #expect(file.length == 16000)
    let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 16000)!
    try file.read(into: buffer)
    #expect(abs(buffer.floatChannelData![0][0] - 0.25) < 0.001)
    #expect(abs(buffer.floatChannelData![0][15999] + 0.25) < 0.001)
    try media.expire(now: date.addingTimeInterval(1802))
    #expect(media.screenshots.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: frame.url.path))
    #expect(!FileManager.default.fileExists(atPath: clip.path))
    #expect(throws: MiningError.self) { try media.audioClip(start: 0, end: 1, now: date.addingTimeInterval(1802)) }
}

@Test @MainActor func expiresUnflushedAudioAfterInterruptedCapture() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("vg-pending-test-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    let media = try SessionMedia(bufferDirectory: directory)
    let date = Date(timeIntervalSince1970: 1000)
    try media.appendAudio(Array(repeating: Float(0.25), count: 8000), date: date)
    try media.expire(now: date.addingTimeInterval(1801))
    try media.flush()
    let files = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil)!.allObjects as! [URL]
    #expect(files.filter { $0.pathExtension == "pcm" }.isEmpty)
}

@Test @MainActor func missingFilesDoNotBlockBufferExpiry() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("vg-expire-\(UUID())")
    defer { try? FileManager.default.removeItem(at: directory) }
    let media = try SessionMedia(bufferDirectory: directory)
    let start = Date()
    try media.appendAudio(Array(repeating: 0.1, count: 32_000), date: start)
    for i in 0...3 { try media.addScreenshot(Data([UInt8(i)]), date: start.addingTimeInterval(Double(i))) }
    let frames = media.screenshots
    let clip = try media.audioClip(start: 0, end: 1)
    let root = clip.deletingLastPathComponent()
    try FileManager.default.removeItem(at: frames[1].url)
    try FileManager.default.removeItem(at: root.appendingPathComponent("0.pcm"))
    try media.expire(now: start.addingTimeInterval(1802))
    try media.expire(now: start.addingTimeInterval(1802))
    #expect(media.screenshots.map(\.id) == [frames[3].id])
    #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == [frames[3].url.lastPathComponent])
}

@Test @MainActor func mediaResetRecoversAfterTemporaryStorageIsPurged() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("vg-purge-\(UUID())")
    defer { try? FileManager.default.removeItem(at: directory) }
    let media = try SessionMedia(bufferDirectory: directory)
    let start = Date()
    try media.addScreenshot(Data([1]), date: start)
    try media.appendAudio([0.25], date: start)
    try FileManager.default.removeItem(at: directory)
    try media.reset()
    #expect(media.sessionStart == nil && media.screenshots.isEmpty)
    try media.addScreenshot(Data([2]), date: start)
    let root = try #require(media.screenshots.first?.url.deletingLastPathComponent())
    let attributes = try FileManager.default.attributesOfItem(atPath: root.path)
    #expect(attributes[.posixPermissions] as? Int == 0o700)
    try media.appendAudio([-0.25, 0.1], date: start)
    try media.flush()
    let clip = try media.audioClip(start: 0, end: 1)
    #expect(try AVAudioFile(forReading: clip).length == 2)
    try FileManager.default.removeItem(at: clip)
    try media.clearPreview()
}

@Test @MainActor func aDamagedChunkCannotSilentlyShiftFollowingAudio() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("vg-damaged-\(UUID())")
    defer { try? FileManager.default.removeItem(at: directory) }
    let media = try SessionMedia(bufferDirectory: directory)
    let date = Date()
    try media.appendAudio(Array(repeating: 0.1, count: 32_000), date: date)
    let clip = try media.audioClip(start: 0, end: 2)
    let first = clip.deletingLastPathComponent().appendingPathComponent("0.pcm")
    for size in [0, 4_000, 63_999, 64_001] {
        try Data(repeating: 0, count: size).write(to: first)
        #expect(throws: MiningError.self) { try media.audioClip(start: 0, end: 2) }
    }
    try FileManager.default.removeItem(at: first)
    #expect(throws: MiningError.self) { try media.audioClip(start: 0, end: 2) }
    let good = try media.audioClip(start: 1, end: 2)
    #expect(try AVAudioFile(forReading: good).length == 16_000)
}

@Test @MainActor func aPurgedSessionCanCaptureNewMediaWithoutReusingOldSamples() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("vg-resume-\(UUID())")
    defer { try? FileManager.default.removeItem(at: directory) }
    let media = try SessionMedia(bufferDirectory: directory)
    let date = Date()
    try media.appendAudio(Array(repeating: 0.1, count: 16_000), date: date)
    try media.addScreenshot(Data([1]), date: date)
    try FileManager.default.removeItem(at: directory)
    try media.addScreenshot(Data([1]), date: date.addingTimeInterval(1))
    let frame = try #require(media.screenshots.last)
    #expect(try Data(contentsOf: frame.url) == Data([1]))
    #expect(media.nearbyScreenshots(at: date).map(\.id) == [frame.id])
    try media.appendAudio(Array(repeating: 0.2, count: 16_000), date: date.addingTimeInterval(1))
    #expect(throws: MiningError.self) { try media.audioClip(start: 0, end: 2) }
    let good = try media.audioClip(start: 1, end: 2)
    #expect(try AVAudioFile(forReading: good).length == 16_000)
}

@Test @MainActor func clipCopiesExactSamplesThroughPartialWritesAndALiveTail() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("vg-slices-\(UUID())")
    defer { try? FileManager.default.removeItem(at: directory) }
    let media = try SessionMedia(bufferDirectory: directory)
    let date = Date()
    let signal = (0..<51_003).map { Float(($0 % 97) - 48) / 64 }
    for (offset, batch) in [(0, 3), (3, 48_001), (48_004, 2_999)] {
        try media.appendAudio(Array(signal[offset..<(offset + batch)]), date: date)
        if offset == 0 { try media.flush() }
    }
    for (first, limit) in [(0, 1), (2, 4), (2, 50_021), (32_004, 48_003), (48_004, signal.count)] {
        let clip = try media.audioClip(start: Double(first) / 16000, end: Double(limit) / 16000)
        let decoded = try AudioFixture.read(Data(contentsOf: clip))
        let channel = try #require(decoded.channels.first)
        #expect(channel.count == limit - first)
        #expect(zip(channel, signal[first..<limit]).allSatisfy { abs($0 - $1) < 0.001 })
    }
}

@Test @MainActor func livePreviewReadsPendingSamplesWithoutExtraChunks() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("vg-clip-\(UUID())")
    defer { try? FileManager.default.removeItem(at: directory) }
    let media = try SessionMedia(bufferDirectory: directory)
    let start = Date()
    try media.appendAudio(Array(repeating: 0.25, count: 16_000), date: start)
    try media.appendAudio(Array(repeating: -0.25, count: 8_000), date: start.addingTimeInterval(1))
    _ = try media.audioClip(start: 0, end: 0.5)
    let clip = try media.audioClip(start: 0.75, end: 1.75)
    let decoded = try AudioFixture.read(Data(contentsOf: clip))
    let channel = try #require(decoded.channels.first)
    #expect(channel.count == 12_000)
    #expect(abs(channel[3999] - 0.25) < 0.001)
    #expect(abs(channel[4000] + 0.25) < 0.001)
    #expect(throws: MiningError.self) { try media.audioClip(start: 1.5, end: 2, preRoll: 0.2) }
    let root = clip.deletingLastPathComponent()
    #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.hasSuffix(".pcm") } == ["0.pcm"])
    try media.appendAudio(Array(repeating: 0, count: 8_000), date: start.addingTimeInterval(1.5))
    #expect(try Data(contentsOf: root.appendingPathComponent("16000.pcm")).count == 16_000 * MemoryLayout<Float>.size)
}

@Test @MainActor func expiredPreRollDoesNotExpireTheSentenceItself() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("vg-preroll-\(UUID())")
    defer { try? FileManager.default.removeItem(at: directory) }
    let media = try SessionMedia(bufferDirectory: directory)
    let start = Date()
    try media.appendAudio(Array(repeating: 0.1, count: 32_000), date: start)
    let now = start.addingTimeInterval(1801)
    try media.expire(now: now)
    let clip = try media.audioClip(start: 1.1, end: 2, preRoll: 0.2, now: now)
    #expect(try AVAudioFile(forReading: clip).length == 16_000)
    #expect(throws: MiningError.self) {
        try media.audioClip(start: 1.1, end: 2, preRoll: 0.2, now: now.addingTimeInterval(0.1))
    }
}

@Test @MainActor func identicalScreenshotsShareStorageButExpireSeparately() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("vg-frames-\(UUID())")
    defer { try? FileManager.default.removeItem(at: directory) }
    let media = try SessionMedia(bufferDirectory: directory)
    let start = Date()
    let image = Data(repeating: 7, count: 1024)
    try media.addScreenshot(image, date: start)
    try media.addScreenshot(image, date: start.addingTimeInterval(1))
    let first = media.screenshots[0], second = media.screenshots[1]
    let attributes = try FileManager.default.attributesOfItem(atPath: first.url.path)
    #expect(attributes[.referenceCount] as? Int == 2)
    try media.expire(now: start.addingTimeInterval(1800))
    #expect(!FileManager.default.fileExists(atPath: first.url.path))
    #expect(try Data(contentsOf: second.url) == image)
    try media.reset()
    try media.addScreenshot(image, date: start.addingTimeInterval(1801))
    #expect(try Data(contentsOf: media.screenshots[0].url) == image)
}

@Test @MainActor func recoveredAudioGapsKeepLaterClipsAndScreenshotsAligned() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("vg-gap-media-test-\(UUID())")
    defer { try? FileManager.default.removeItem(at: directory) }
    let media = try SessionMedia(bufferDirectory: directory)
    let start = Date(timeIntervalSince1970: 1000)
    var timeline = CaptureAudioTimeline()
    func append(_ samples: [Float], at date: Date) throws {
        let adjustment = try timeline.align(sampleCount: samples.count, at: date)
        for offset in stride(from: 0, to: adjustment.silenceSamples, by: 16000) {
            try media.appendAudio(Array(repeating: 0, count: min(16000, adjustment.silenceSamples - offset)), date: date)
        }
        try media.appendAudio(Array(samples.dropFirst(adjustment.trimmedSamples)), date: date)
    }
    try append(Array(repeating: 0.25, count: 16000), at: start)
    try media.addScreenshot(Data([1]), date: start)
    let resumed = start.addingTimeInterval(7.25)
    try append(Array(repeating: -0.25, count: 16000), at: resumed)
    try media.addScreenshot(Data([2]), date: resumed)
    #expect(media.sessionStart == start)
    #expect(timeline.sampleCount == 132000)

    let silentClip = try media.audioClip(start: 1, end: 7.25, now: start.addingTimeInterval(9))
    let silence = try AVAudioFile(forReading: silentClip)
    #expect(silence.length == 100000)
    let silentBuffer = try #require(AVAudioPCMBuffer(pcmFormat: silence.processingFormat, frameCapacity: AVAudioFrameCount(silence.length)))
    try silence.read(into: silentBuffer)
    let silentChannel = try #require(silentBuffer.floatChannelData?[0])
    #expect(UnsafeBufferPointer(start: silentChannel, count: Int(silentBuffer.frameLength)).allSatisfy { abs($0) < 0.0001 })

    let resumedClip = try media.audioClip(start: 7.25, end: 8.25, now: start.addingTimeInterval(9))
    let audio = try AVAudioFile(forReading: resumedClip)
    #expect(audio.length == 16000)
    let audioBuffer = try #require(AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: AVAudioFrameCount(audio.length)))
    try audio.read(into: audioBuffer)
    let channel = try #require(audioBuffer.floatChannelData?[0])
    #expect(UnsafeBufferPointer(start: channel, count: Int(audioBuffer.frameLength)).allSatisfy { abs($0 + 0.25) < 0.001 })
    #expect(media.nearbyScreenshots(at: resumed).map(\.date) == [resumed])
}

@Test @MainActor func previewCleanupCannotDeleteAnotherAppBundlesMedia() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("vg-isolation-test-\(UUID())")
    defer { try? FileManager.default.removeItem(at: directory) }
    let installed = try SessionMedia(bufferDirectory: SessionMedia.captureDirectory(in: directory, bundleIdentifier: "installed"))
    let date = Date(timeIntervalSince1970: 1000)
    try installed.addScreenshot(Data([1]), date: date)
    let installedFrame = try #require(installed.screenshots.first?.url)
    let previewDirectory = SessionMedia.captureDirectory(in: directory, bundleIdentifier: "preview")
    let preview = try SessionMedia(bufferDirectory: previewDirectory)
    try preview.addScreenshot(Data([2]), date: date)
    let previewFrame = try #require(preview.screenshots.first?.url)
    _ = try SessionMedia(bufferDirectory: previewDirectory)
    #expect(FileManager.default.fileExists(atPath: installedFrame.path))
    #expect(!FileManager.default.fileExists(atPath: previewFrame.path))
}

@Test @MainActor func migratesLegacyCapturesOnlyFromTheMainAppWithoutAnotherRunningCopy() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("vg-legacy-test-\(UUID())")
    defer { try? FileManager.default.removeItem(at: directory) }
    let root = directory.appendingPathComponent("VG-Sentence-Mining-Captures")
    let legacy = root.appendingPathComponent(UUID().uuidString)
    let preview = SessionMedia.captureDirectory(in: directory, bundleIdentifier: "preview")
    try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: preview, withIntermediateDirectories: true)
    try Data([1]).write(to: legacy.appendingPathComponent("recording.pcm"))
    try SessionMedia.removeLegacyCaptures(in: directory, bundleIdentifier: "preview", anotherMainAppIsRunning: false)
    #expect(FileManager.default.fileExists(atPath: legacy.path))
    try SessionMedia.removeLegacyCaptures(in: directory, bundleIdentifier: "io.antoine.vg-sentence-mining", anotherMainAppIsRunning: true)
    #expect(FileManager.default.fileExists(atPath: legacy.path))
    try SessionMedia.removeLegacyCaptures(in: directory, bundleIdentifier: "io.antoine.vg-sentence-mining", anotherMainAppIsRunning: false)
    #expect(!FileManager.default.fileExists(atPath: legacy.path))
    #expect(FileManager.default.fileExists(atPath: preview.path))
}
