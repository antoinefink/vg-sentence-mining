import AVFoundation
import AppKit
import Foundation

public struct Screenshot: Identifiable {
    public let id = UUID()
    public let date: Date
    public let url: URL
    public var expiresAt: Date { date.addingTimeInterval(1800) }
    public func isNear(_ timestamp: Date) -> Bool { abs(date.timeIntervalSince(timestamp)) <= 4 }
}

/// Owns only this app's temporary captures. Exported media belongs to the receiving collection.
@MainActor public final class SessionMedia {
    private struct AudioChunk {
        let start: Int
        let count: Int
        let url: URL
        var end: Int { start + count }
    }
    public private(set) var screenshots: [Screenshot] = []
    private var lastScreenshotData: Data?
    private var chunks: [AudioChunk] = []
    private var pending: [Float] = []
    private var sampleCount = 0
    private let root: URL
    public private(set) var sessionStart: Date?
    private var previewExpiresAt: Date?

    static func captureDirectory(in temporaryDirectory: URL, bundleIdentifier: String) -> URL {
        temporaryDirectory.appendingPathComponent("VG-Sentence-Mining-Captures", isDirectory: true)
            .appendingPathComponent(bundleIdentifier, isDirectory: true)
    }

    static func removeLegacyCaptures(in temporaryDirectory: URL, bundleIdentifier: String, anotherMainAppIsRunning: Bool) throws {
        guard bundleIdentifier == "io.antoine.vg-sentence-mining", !anotherMainAppIsRunning else { return }
        let legacyRoot = temporaryDirectory.appendingPathComponent("VG-Sentence-Mining-Captures", isDirectory: true)
        let entries: [URL]
        do {
            entries = try FileManager.default.contentsOfDirectory(at: legacyRoot, includingPropertiesForKeys: [.isDirectoryKey])
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return
        }
        for entry in entries where UUID(uuidString: entry.lastPathComponent) != nil {
            if try entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true {
                try FileManager.default.removeItem(at: entry)
            }
        }
    }

    public init(bufferDirectory: URL? = nil) throws {
        let bundleIdentifier = Bundle.main.bundleIdentifier ?? "io.antoine.vg-sentence-mining"
        if bufferDirectory == nil {
            let anotherMainAppIsRunning = NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier)
                .contains { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
            guard !anotherMainAppIsRunning else {
                throw MiningError.message("Another copy of this app is running. Use its existing window before opening a second copy.")
            }
            try Self.removeLegacyCaptures(in: FileManager.default.temporaryDirectory, bundleIdentifier: bundleIdentifier,
                                          anotherMainAppIsRunning: anotherMainAppIsRunning)
        }
        let parent = bufferDirectory ?? Self.captureDirectory(
            in: FileManager.default.temporaryDirectory,
            bundleIdentifier: bundleIdentifier
        )
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        for old in try FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)
            where UUID(uuidString: old.lastPathComponent) != nil {
            try Self.removeIfPresent(old)
        }
        root = parent.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try ensureDirectory()
    }

    private func ensureDirectory() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    private static func removeIfPresent(_ url: URL) throws {
        do { try FileManager.default.removeItem(at: url) }
        catch let error as CocoaError where error.code == .fileNoSuchFile { return }
    }

    private func write(_ data: Data, to url: URL) throws {
        do { try data.write(to: url, options: .atomic) }
        catch {
            // Temporary storage may have been purged while capture was idle.
            guard !FileManager.default.fileExists(atPath: root.path) else { throw error }
            try ensureDirectory()
            try data.write(to: url, options: .atomic)
        }
    }

    public func reset() throws {
        try ensureDirectory()
        for file in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
            try Self.removeIfPresent(file)
        }
        screenshots.removeAll(); chunks.removeAll(); pending.removeAll(); sampleCount = 0; sessionStart = nil
        lastScreenshotData = nil
        previewExpiresAt = nil
    }

    @discardableResult
    public func addScreenshot(_ data: Data, date: Date) throws -> Screenshot {
        let url = root.appendingPathComponent("\(UUID().uuidString).jpg")
        // Idle captures repeat the JPEG every second. Give each frame an
        // independently expiring name without rewriting identical bytes.
        if let previous = screenshots.last, data == lastScreenshotData {
            do { try FileManager.default.linkItem(at: previous.url, to: url) }
            catch { try write(data, to: url) }
        } else {
            try write(data, to: url)
        }
        lastScreenshotData = data
        let frame = Screenshot(date: date, url: url)
        screenshots.append(frame)
        return frame
    }

    public func appendAudio(_ samples: [Float], date: Date) throws {
        guard !samples.isEmpty else { return }
        if sessionStart == nil { sessionStart = date }
        pending.append(contentsOf: samples)
        guard pending.count >= 16000 else { return }
        var written = 0
        defer { pending.removeFirst(written) }
        while pending.count - written >= 16000 {
            try writeChunk(pending[written..<(written + 16000)])
            written += 16000
        }
    }

    public func flush() throws {
        if !pending.isEmpty { try writeChunk(pending[...]); pending.removeAll() }
    }

    private func writeChunk(_ samples: ArraySlice<Float>) throws {
        let url = root.appendingPathComponent("\(sampleCount).pcm")
        let data = samples.withUnsafeBufferPointer { Data(buffer: $0) }
        try write(data, to: url)
        chunks.append(AudioChunk(start: sampleCount, count: samples.count, url: url))
        sampleCount += samples.count
    }

    public func expire(now: Date) throws {
        // A missing temporary file is already expired. Retry other failures
        // next tick without blocking cleanup of the rest of the buffer.
        var firstError: Error?
        func remove(_ url: URL) -> Bool {
            do { try Self.removeIfPresent(url); return true }
            catch { firstError = firstError ?? error; return false }
        }
        if let latest = screenshots.last, latest.expiresAt <= now { lastScreenshotData = nil }
        screenshots.removeAll { $0.expiresAt <= now && remove($0.url) }
        if let sessionStart {
            let seconds = now.timeIntervalSince(sessionStart) - 1800
            chunks.removeAll { Double($0.end) / 16000 <= seconds && remove($0.url) }
            if Double(sampleCount + pending.count) / 16000 <= seconds {
                sampleCount += pending.count
                pending.removeAll()
            }
        }
        if let previewExpiresAt, previewExpiresAt <= now { try clearPreview() }
        if let firstError { throw firstError }
    }

    public func nearbyScreenshots(at date: Date) -> [Screenshot] {
        screenshots.filter {
            $0.isNear(date) && FileManager.default.isReadableFile(atPath: $0.url.path)
        }.sorted { $0.date < $1.date }
    }

    public func audioClip(start: Double, end: Double, preRoll: Double = 0, now: Date = Date()) throws -> URL {
        guard let sessionStart, sessionStart.addingTimeInterval(start + 1800) > now, end > start else {
            throw MiningError.message("This sentence has expired from the 30-minute buffer.")
        }
        let availableEnd = Double(sampleCount + pending.count) / 16000
        let lower = max(0, start - max(0, preRoll), now.timeIntervalSince(sessionStart) - 1800)
        let upper = min(end, availableEnd)
        guard start < availableEnd, upper > lower else {
            throw MiningError.message("The audio clip is no longer available.")
        }
        let first = Int((lower * 16000).rounded())
        let limit = Int((upper * 16000).rounded())
        let format = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1)!
        guard let length = AVAudioFrameCount(exactly: limit - first), length > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: length),
              let channel = buffer.floatChannelData?[0] else {
            throw MiningError.message("The audio clip is no longer available.")
        }
        buffer.frameLength = length
        let damaged = MiningError.message("Part of this sentence’s audio is missing or damaged. Choose another sentence.")
        let stride = MemoryLayout<Float>.stride
        var cursor = first
        // Copy directly into the final buffer. Never join audio across a lost
        // chunk or silently move the remaining words earlier in the clip.
        for chunk in chunks where chunk.end > first && chunk.start < limit {
            guard cursor >= chunk.start else { throw damaged }
            let data: Data
            do { data = try Data(contentsOf: chunk.url) }
            catch let error as CocoaError where error.code == .fileReadNoSuchFile { throw damaged }
            guard data.count == chunk.count * stride else { throw damaged }
            let end = min(limit, chunk.end)
            let range = ((cursor - chunk.start) * stride)..<((end - chunk.start) * stride)
            let destination = UnsafeMutableRawBufferPointer(start: channel.advanced(by: cursor - first), count: range.count)
            data.copyBytes(to: destination, from: range)
            cursor = end
        }
        if cursor < limit {
            guard cursor >= sampleCount, limit <= sampleCount + pending.count else { throw damaged }
            pending.withUnsafeBufferPointer { source in
                channel.advanced(by: cursor - first).update(from: source.baseAddress!.advanced(by: cursor - sampleCount),
                                                          count: limit - cursor)
            }
        }
        let url = root.appendingPathComponent("preview.wav")
        try ensureDirectory()
        let output = try AVAudioFile(forWriting: url, settings: [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16000, AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false])
        try output.write(from: buffer)
        previewExpiresAt = sessionStart.addingTimeInterval(lower + 1800)
        return url
    }

    public func clearPreview() throws {
        let url = root.appendingPathComponent("preview.wav")
        try Self.removeIfPresent(url)
        previewExpiresAt = nil
    }
}
