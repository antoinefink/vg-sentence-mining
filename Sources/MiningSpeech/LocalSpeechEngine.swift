@preconcurrency import AVFoundation
@preconcurrency import FluidAudio
import Foundation
import MiningCore
import OSLog

/// A bounded, overlapping recognition window. Only the selected language is decoded.
public actor LocalSpeechEngine {
    private var recognizer: SpeechWorker?
    private var diarizer: LSEENDDiarizer?
    private var voiceActivity: VadManager?
    private var audioBuffer = RecognitionAudioBuffer()
    private var stitcher = WindowStitcher()
    private var diarizerOffset: Double = 0
    private var previousSpeakers: SpeakerWindow?
    private var language: GameLanguage = .german
    private var preparedModelDirectory: URL?
    private let rate = 16000
    private var consecutiveFailures = 0
    private let logger = Logger(subsystem: "io.antoine.vg-sentence-mining", category: "Recognition")

    public init() {}

    public func prepare(modelDirectory: URL, model: TranscriptionModel = .parakeetUltra) async throws {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: modelDirectory.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw MiningError.message("The models folder is unavailable. In Settings, choose the speech folder containing Models and SpeechRuntime.")
        }
        await unload()
        if preparedModelDirectory != modelDirectory.standardizedFileURL {
            voiceActivity = nil
            diarizer = nil
            preparedModelDirectory = modelDirectory.standardizedFileURL
        }
        let runtime = modelDirectory.deletingLastPathComponent().appendingPathComponent("SpeechRuntime", isDirectory: true)
        let worker = try SpeechWorker(runtime: runtime, models: modelDirectory, model: model)
        do {
            try await worker.start()
            if voiceActivity == nil {
                voiceActivity = try await VadManager(config: VadConfig(defaultThreshold: SpeechActivityFilter.threshold, computeUnits: .cpuOnly),
                                                     modelDirectory: modelDirectory.appendingPathComponent("SpeechDetection"))
            }
            if diarizer == nil {
                let speakers = LSEENDDiarizer()
                try await speakers.initialize(variant: .dihard3, cacheDirectory: modelDirectory.appendingPathComponent("Speakers"))
                diarizer = speakers
            }
            recognizer = worker
        } catch {
            await worker.shutdown()
            throw error
        }
    }

    public func unload() async {
        if let recognizer { await recognizer.shutdown() }
        recognizer = nil
        discardSession()
    }

    public func start(language: GameLanguage) {
        self.language = language
        discardSession()
    }

    public func discardSession() {
        audioBuffer.reset()
        consecutiveFailures = 0
        stitcher = WindowStitcher(); diarizerOffset = 0; previousSpeakers = nil
        diarizer?.reset()
    }

    public func ingest(_ audio: [Float]) throws {
        guard let diarizer, recognizer != nil else { throw MiningError.message("Load the local models first.") }
        try audioBuffer.append(audio)
        if Double(audioBuffer.totalSamples) / Double(rate) - diarizerOffset >= 1800 {
            // Inference can still be draining audio from before this reset.
            let boundary = Double(audioBuffer.totalSamples - audio.count) / Double(rate)
            try diarizer.finalizeSession()
            previousSpeakers = SpeakerWindow(speakers: diarizer.timeline.speakers, offset: diarizerOffset,
                                             start: Double(audioBuffer.retainedStart) / Double(rate), end: boundary)
            diarizer.reset()
            diarizerOffset = boundary
        }
        try diarizer.addAudio(audio, sourceSampleRate: Double(rate))
        _ = try diarizer.process()
    }

    public func recognizePending(glossary: [String] = []) async throws -> [SpokenWord] {
        guard let window = audioBuffer.next() else { return [] }
        let words = try await recognizeOrSkip(window, glossary: glossary)
        audioBuffer.acknowledge(window)
        return words
    }

    public func finish(glossary: [String] = []) async throws -> [SpokenWord] {
        _ = try diarizer?.finalizeSession()
        var words: [SpokenWord] = []
        while let window = audioBuffer.next(final: true) {
            words += try await recognizeOrSkip(window, glossary: glossary)
            audioBuffer.acknowledge(window)
        }
        audioBuffer.reset()
        return words
    }

    public func transcribe(_ audio: [Float], language: GameLanguage, glossary: [String] = []) async throws -> [SpokenWord] {
        guard let recognizer, let voiceActivity else { throw MiningError.message("Load the local speech models first.") }
        guard !audio.isEmpty else { return [] }
        guard audio.count <= rate * 32 else { throw MiningError.message("Transcribe at most 32 seconds at a time.") }
        guard audio.contains(where: { abs($0) > 0.00001 }) else { return [] }
        let probabilities = try await voiceActivity.process(audio).map(\.probability)
        let activity = SpeechActivityFilter(probabilities: probabilities, duration: Double(audio.count) / Double(rate))
        guard let range = activity.sampleRange else { return [] }
        let offset = Double(range.lowerBound) / Double(rate)
        let words = try await recognizer.transcribe(Array(audio[range]), language: language, glossary: glossary)
        return words.map { SpokenWord(text: $0.text, start: $0.start + offset, end: $0.end + offset, speaker: $0.speaker) }
            .filter { activity.contains($0) }
    }

    /// Windows overlap, so the next one usually covers a window that failed.
    /// Repeated failures mean that the model itself needs attention.
    private func recognizeOrSkip(_ window: RecognitionAudioBuffer.Window, glossary: [String]) async throws -> [SpokenWord] {
        do {
            let words = try await recognize(window, glossary: glossary)
            consecutiveFailures = 0
            return words
        } catch let error as RecognitionWindowError {
            consecutiveFailures += 1
            logger.error("Recognition window failed: start_sample=\(window.startSample, privacy: .public), end_sample=\(window.endSample, privacy: .public), consecutive=\(self.consecutiveFailures, privacy: .public). \(error.message, privacy: .public)")
            guard consecutiveFailures < 3 else {
                throw MiningError.message("Speech recognition failed several times in a row. Details are in SpeechRuntime/Logs in your speech folder.")
            }
            return []
        }
    }

    private func recognize(_ window: RecognitionAudioBuffer.Window, glossary: [String]) async throws -> [SpokenWord] {
        guard let diarizer else { return [] }
        let start = Double(window.startSample) / Double(rate)
        let end = Double(window.endSample) / Double(rate)
        let cutoff = end - (window.isFinal ? 0 : 0.5)
        if start > diarizerOffset + SpeakerWindow.tolerance { previousSpeakers = nil }
        let speakers = SpeakerWindow(speakers: diarizer.timeline.speakers, offset: diarizerOffset,
                                     start: start, end: end, previous: previousSpeakers)
        let decoded = try await transcribe(window.samples, language: language, glossary: glossary)
        let words = decoded.map { timing in
            let wordStart = start + timing.start
            let wordEnd = start + timing.end
            return SpokenWord(text: timing.text, start: wordStart, end: wordEnd,
                              speaker: speakers.speaker(start: wordStart, end: wordEnd))
        }
        return stitcher.append(words, through: cutoff)
    }
}
