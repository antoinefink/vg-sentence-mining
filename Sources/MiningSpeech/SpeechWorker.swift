import Foundation
import Darwin
import MiningCore

/// One audio window failed, but the worker can still recognize later audio.
struct RecognitionWindowError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

final class SpeechWorker: @unchecked Sendable {
    private struct Reply: Decodable {
        struct Word: Decodable { let text: String; let start: Double; let end: Double }
        var kind: String?
        var `protocol`: Int?
        var model: String?
        var glossarySupported: Bool?
        var id: String?
        var words: [Word]?
        var error: String?
        var recoverable: Bool?
    }
    private struct Request: Encodable {
        let id: String
        let audio: Data
        let language: String
        let glossary: [String]
    }

    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let lifecycle = NSLock()
    // Blocking pipe operations must not occupy Swift's cooperative executor.
    // Serialize requests and final descriptor cleanup, but never cancellation.
    private let io = DispatchQueue(label: "io.antoine.vg.speech.worker", qos: .userInitiated)
    private var stopped = false
    private var pending = Data()
    private let model: TranscriptionModel
    private let log: FileHandle
    private let logURL: URL

    init(runtime: URL, models: URL, model: TranscriptionModel) throws {
        self.model = model
        let python = SpeechInstallation.python(runtime: runtime, model: model)
        guard FileManager.default.isExecutableFile(atPath: python.path),
              let script = Bundle.module.url(forResource: "speech_worker", withExtension: "py") else {
            throw MiningError.message("The speech engine is missing. Install \(model.name) in Settings → Transcription, or choose an existing speech folder.")
        }
        let logs = runtime.appendingPathComponent("Logs", isDirectory: true)
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        logURL = logs.appendingPathComponent("\(model.rawValue).log")
        if let size = try? logURL.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 8 * 1024 * 1024 {
            let previous = logURL.appendingPathExtension("previous")
            if FileManager.default.fileExists(atPath: previous.path) { try FileManager.default.removeItem(at: previous) }
            try FileManager.default.moveItem(at: logURL, to: previous)
        }
        if !FileManager.default.fileExists(atPath: logURL.path) {
            FileManager.default.createFile(atPath: logURL.path, contents: nil)
        }
        log = try FileHandle(forWritingTo: logURL)
        try log.seekToEnd()
        process.executableURL = python
        process.arguments = ["-u", script.path, "--runtime", runtime.path, "--models", models.path, "--model", model.rawValue]
        var environment = SpeechProcess.environment()
        environment["HF_HUB_OFFLINE"] = "1"
        environment["TOKENIZERS_PARALLELISM"] = "false"
        environment["PYTHONUNBUFFERED"] = "1"
        process.environment = environment
        do {
            try SpeechProcess.configureWriter(input.fileHandleForWriting)
            try SpeechProcess.makeNonblocking(output.fileHandleForReading)
        } catch {
            throw MiningError.message("Could not configure the local speech connection.")
        }
        process.standardInput = input
        process.standardOutput = output
        process.standardError = log
    }

    deinit { stop(); try? log.close() }

    func start() async throws {
        try await operation(timeout: 120) {
            try self.launch()
            let reply = try self.readReply()
            guard reply.error == nil, reply.kind == "ready", reply.protocol == 1, reply.model == self.model.rawValue,
                  reply.glossarySupported == self.model.supportsGlossary else {
                throw MiningError.message("The local speech runtime could not load \(self.model.name). See \(self.logURL.path).")
            }
        }
    }

    func transcribe(_ audio: [Float], language: GameLanguage, glossary: [String]) async throws -> [SpokenWord] {
        guard model.supports(language) else { throw MiningError.message("\(model.name) does not support word timings for \(language.name). Choose another transcription model.") }
        return try await operation(timeout: 60) {
            let data = audio.withUnsafeBytes { Data($0) }
            // The worker considers only the first 32 entries. Avoid sending the
            // full game glossary with each overlapping recognition window.
            let request = Request(id: UUID().uuidString, audio: data, language: language.rawValue,
                                  glossary: self.model.supportsGlossary ? Array(glossary.prefix(32)) : [])
            let encoder = JSONEncoder()
            encoder.outputFormatting = .withoutEscapingSlashes
            var encoded = try encoder.encode(request)
            encoded.append(10)
            do {
                try SpeechProcess.write(encoded, to: self.input.fileHandleForWriting, process: self.process,
                                        cancelled: self.isStopped)
            } catch {
                throw MiningError.message("The local speech runtime stopped or timed out. Reload the models; see \(self.logURL.path).")
            }
            let reply = try self.readReply()
            guard reply.id == request.id else { throw MiningError.message("The speech runtime returned an unexpected response. Reload the models.") }
            if let error = reply.error {
                if reply.recoverable == true { throw RecognitionWindowError(message: error) }
                throw MiningError.message(error)
            }
            guard let words = reply.words else { throw MiningError.message("The speech runtime returned no word timings.") }
            let duration = Double(audio.count) / 16000
            var previousStart = 0.0
            return try words.map { word in
                let end = min(duration, word.end)
                guard !word.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      word.start.isFinite, word.end.isFinite, word.start >= previousStart,
                      end > word.start, word.end <= duration + 0.001 else {
                    throw MiningError.message("The speech runtime returned invalid word timings. See \(self.logURL.path).")
                }
                previousStart = word.start
                return SpokenWord(text: word.text, start: word.start, end: end)
            }
        }
    }

    func shutdown() async {
        stop()
        await withCheckedContinuation { continuation in
            io.async {
                try? self.input.fileHandleForWriting.close()
                try? self.output.fileHandleForReading.close()
                if self.process.isRunning { self.process.waitUntilExit() }
                continuation.resume()
            }
        }
    }

    private func operation<T: Sendable>(timeout: TimeInterval, _ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let result: Result<T, Error> = await withCheckedContinuation { continuation in
                io.async {
                    continuation.resume(returning: Result { try self.perform(timeout: timeout, body) })
                }
            }
            try Task.checkCancellation()
            return try result.get()
        } onCancel: { self.stop() }
    }

    private func perform<T>(timeout: TimeInterval, _ body: () throws -> T) throws -> T {
        guard !isStopped() else { throw CancellationError() }
        let deadline = DispatchWorkItem { [weak self] in self?.stop() }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: deadline)
        defer { deadline.cancel() }
        do { return try body() }
        catch let error as RecognitionWindowError { throw error }
        catch { stop(); throw error }
    }

    private func launch() throws {
        lifecycle.lock()
        defer { lifecycle.unlock() }
        guard !stopped else { throw CancellationError() }
        try process.run()
        try? output.fileHandleForWriting.close()
        try? input.fileHandleForReading.close()
    }

    private func isStopped() -> Bool { lifecycle.withLock { stopped } }

    private func stop() {
        lifecycle.lock()
        defer { lifecycle.unlock() }
        guard !stopped else { return }
        stopped = true
        // Shutdown closes the descriptors once queued I/O has returned.
        SpeechProcess.terminate(process)
    }

    private func readReply() throws -> Reply {
        var scanned = 0
        while true {
            let newline = pending.dropFirst(scanned).firstIndex(of: 10)
            let length = (newline ?? pending.endIndex) - pending.startIndex
            guard length <= 8 * 1024 * 1024 else {
                throw MiningError.message("The speech runtime response exceeded its size limit.")
            }
            if let newline {
                let line = pending[..<newline]
                pending.removeSubrange(...newline)
                return try JSONDecoder().decode(Reply.self, from: line)
            }
            scanned = pending.count
            let chunk = try SpeechProcess.read(from: output.fileHandleForReading, process: process, cancelled: isStopped)
            guard !chunk.isEmpty else {
                throw MiningError.message("The local speech runtime stopped or timed out. Reload the models; see \(logURL.path).")
            }
            pending.append(chunk)
        }
    }
}
