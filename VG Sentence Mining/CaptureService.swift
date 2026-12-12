import AVFoundation
import CoreImage
import MiningCore
import OSLog
import ScreenCaptureKit

struct AudioPacket: Sendable {
    let samples: [Float]
    let date: Date
}

enum CaptureEvent: Sendable {
    case audio(AudioPacket)
    case screenshot(Data, Date)
}

@MainActor final class CaptureService {
    private var active: (stream: SCStream, output: CaptureOutput)?

    func start(filter: SCContentFilter) async throws -> AsyncThrowingStream<CaptureEvent, Error> {
        guard active == nil else { throw MiningError.message("Capture is already running.") }
        let (events, continuation) = AsyncThrowingStream<CaptureEvent, Error>.makeStream(bufferingPolicy: .bufferingOldest(1600))
        let output = CaptureOutput(continuation: continuation)
        let configuration = SCStreamConfiguration()
        configuration.width = max(1, min(1920, Int(filter.contentRect.width * CGFloat(filter.pointPixelScale))))
        configuration.height = max(1, Int(Double(configuration.width) * filter.contentRect.height / max(1, filter.contentRect.width)))
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        configuration.capturesAudio = true
        configuration.excludesCurrentProcessAudio = true
        configuration.sampleRate = 48000
        configuration.channelCount = 2
        configuration.showsCursor = false
        let capture = SCStream(filter: filter, configuration: configuration, delegate: output)
        try capture.addStreamOutput(output, type: .screen, sampleHandlerQueue: output.queue)
        try capture.addStreamOutput(output, type: .audio, sampleHandlerQueue: output.queue)
        active = (capture, output)
        do { try await capture.startCapture() }
        catch {
            if active?.stream === capture { active = nil }
            continuation.finish(throwing: error)
            throw error
        }
        return events
    }

    func stop() async throws {
        guard let session = active else { return }
        active = nil
        defer { session.output.finish() }
        try await session.stream.stopCapture()
    }
}

// Each stream owns its callback state. Late callbacks can only reach that
// stream's continuation, and only its serial sample queue touches the caches.
private final class CaptureOutput: NSObject, SCStreamOutput, SCStreamDelegate {
    let queue = DispatchQueue(label: "io.antoine.vg.capture")
    private let continuation: AsyncThrowingStream<CaptureEvent, Error>.Continuation
    private let context = CIContext()
    private let logger = Logger(subsystem: "io.antoine.vg-sentence-mining", category: "Capture")
    private var resampler: CaptureAudioResampler?
    private var lastAudioEnd: Date?
    private var lastScreenshot = -Double.infinity
    private var lastImage: Data?
    private let hostEpoch = Date().timeIntervalSince1970 - CMClockGetTime(CMClockGetHostTimeClock()).seconds

    init(continuation: AsyncThrowingStream<CaptureEvent, Error>.Continuation) {
        self.continuation = continuation
    }

    func finish(error: Error? = nil) {
        // Keep this output alive until samples queued before stop have drained.
        queue.async {
            do { try self.finishAudio() }
            catch let drainError { self.continuation.finish(throwing: error ?? drainError); return }
            self.continuation.finish(throwing: error)
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        let error = error as NSError
        logger.error("ScreenCaptureKit stopped: domain=\(error.domain, privacy: .public), code=\(error.code, privacy: .public)")
        finish(error: error)
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard buffer.isValid else { return }
        let date = Date(timeIntervalSince1970: hostEpoch + buffer.presentationTimeStamp.seconds)
        do {
            if type == .audio {
                let samples = try audioSamples(buffer, date: date)
                if !samples.isEmpty { yield(.audio(AudioPacket(samples: samples, date: date))) }
            } else if type == .screen {
                guard let attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
                      let rawStatus = attachments.first?[.status] as? Int,
                      let status = SCFrameStatus(rawValue: rawStatus) else { return }
                guard status == .complete || status == .idle else { lastImage = nil; return }
                guard buffer.presentationTimeStamp.seconds - lastScreenshot >= 0.9 else { return }
                if status == .complete {
                    guard let pixel = buffer.imageBuffer else { return }
                    let image = CIImage(cvPixelBuffer: pixel)
                    let contentRect = (attachments.first?[.contentRect] as? [String: Any])
                        .flatMap { CGRect(dictionaryRepresentation: $0 as CFDictionary) }
                    let scale = (attachments.first?[.scaleFactor] as? NSNumber)?.doubleValue ?? 1
                    guard let data = ScreenshotEncoder.jpeg(from: image, contentRect: contentRect, scaleFactor: scale, context: context) else {
                        lastImage = nil
                        return
                    }
                    lastImage = data
                }
                guard let lastImage else { return }
                lastScreenshot = buffer.presentationTimeStamp.seconds
                yield(.screenshot(lastImage, date))
            }
        } catch { continuation.finish(throwing: error) }
    }

    private func yield(_ event: CaptureEvent) {
        if case .dropped = continuation.yield(event) {
            continuation.finish(throwing: MiningError.message("Transcription fell behind capture. Stop and restart the session."))
        }
    }

    private func finishAudio() throws {
        guard let resampler, let lastAudioEnd else { return }
        let samples = try resampler.finish()
        if !samples.isEmpty {
            let date = lastAudioEnd.addingTimeInterval(-Double(samples.count) / 16000)
            yield(.audio(AudioPacket(samples: samples, date: date)))
        }
    }

    private func audioSamples(_ buffer: CMSampleBuffer, date: Date) throws -> [Float] {
        guard buffer.numSamples > 0, let description = buffer.formatDescription else { return [] }
        let format = AVAudioFormat(cmAudioFormatDescription: description)
        // Keep converter latency on the original side of a gap or overlap.
        let offset = lastAudioEnd.map { date.timeIntervalSince($0) } ?? 0
        if resampler?.inputFormat != format || abs(offset) > CaptureAudioTimeline.jitterTolerance {
            try finishAudio()
            logger.notice("Capture audio format: input_rate=\(format.sampleRate, privacy: .public), channels=\(format.channelCount, privacy: .public), input_frames=\(buffer.numSamples, privacy: .public), presentation_time=\(buffer.presentationTimeStamp.seconds, privacy: .public), output_rate=16000")
            resampler = try CaptureAudioResampler(inputFormat: format)
        }
        guard let resampler else { throw MiningError.message("Cannot convert the game's audio format.") }
        let samples = try buffer.withAudioBufferList { list, _ in
            guard let input = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: list.unsafePointer) else {
                throw MiningError.message("Cannot read the game's captured audio samples.")
            }
            return try resampler.convert(input)
        }
        lastAudioEnd = date.addingTimeInterval(Double(buffer.numSamples) / format.sampleRate)
        return samples
    }
}
