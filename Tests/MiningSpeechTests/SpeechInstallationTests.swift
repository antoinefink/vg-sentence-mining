import Foundation
import MiningCore
@testable import MiningSpeech
import Testing

@Test func cancellingOneInstallDoesNotCancelTheNextOnTheSameInstaller() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let directories = SpeechDirectories(directory: root)
    let installer = SpeechModelInstaller()
    // Stub both executables and the installed weights. A retry should finish entirely offline.
    let runtime = directories.runtimeDirectory
    let model = TranscriptionModel.cohereTranscribe2
    let python = "Environments/\(model.rawValue)/.venv/bin/python"
    for path in [SpeechModelInstaller.uvExecutable, python] {
        let executable = runtime.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: executable, withDestinationURL: URL(fileURLWithPath: "/usr/bin/true"))
        try #require(FileManager.default.isExecutableFile(atPath: executable.path))
    }
    let manifest: [String: Any] = ["protocol": 1, "environments": [model.rawValue: python],
                                   "models": [model.rawValue: ["path": "weights.gguf", "revision": "rev"]]]
    try JSONSerialization.data(withJSONObject: manifest).write(to: runtime.appendingPathComponent("manifest.json"))
    try FileManager.default.createDirectory(at: directories.modelsDirectory, withIntermediateDirectories: true)
    try Data([1]).write(to: directories.modelsDirectory.appendingPathComponent("weights.gguf"))
    let cancelled = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        try await installer.install(model, in: directories) { _ in }
    }
    await #expect(throws: CancellationError.self) { try await cancelled.value }
    try await installer.install(model, in: directories) { _ in }
}

@Test(arguments: [false, true]) func cancellingADownloadStopsTheInstallerProcessPromptly(ignoresTermination: Bool) async throws {
    let log = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: log) }
    try Data().write(to: log)
    let runner = InstallProcess()
    let (updates, continuation) = AsyncStream<SpeechInstallProgress>.makeStream()
    defer { continuation.finish() }
    let command = ignoresTermination
        ? "trap '' TERM; /bin/sleep 5 & printf '%s\\n' '{\"message\":\"started\"}'; wait"
        : "printf '%s\\n' '{\"message\":\"started\"}'; exec /bin/sleep 30"
    let task = Task {
        try await runner.run(URL(fileURLWithPath: "/bin/sh"),
                             ["-c", command],
                             environment: nil, log: log) { continuation.yield($0) }
    }
    var iterator = updates.makeAsyncIterator()
    let update = await iterator.next()
    #expect(update?.message == "started")
    let start = Date()
    runner.cancel()
    do {
        try await task.value
        Issue.record("Cancellation must stop the installer.")
    } catch { #expect(error is CancellationError) }
    #expect(Date().timeIntervalSince(start) < 3)
}

@Test func installerDoesNotWaitForInheritedOutputAfterTheChildExits() async throws {
    let log = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: log) }
    try Data().write(to: log)
    let runner = InstallProcess()
    let (updates, continuation) = AsyncStream<SpeechInstallProgress>.makeStream()
    let start = Date()
    try await runner.run(URL(fileURLWithPath: "/bin/sh"),
                         ["-c", "/bin/sleep 5 & printf '%s\\n' '{\"message\":\"done\"}'; exit 0"],
                         environment: nil, log: log) { continuation.yield($0) }
    continuation.finish()
    #expect(Date().timeIntervalSince(start) < 3)
    var iterator = updates.makeAsyncIterator()
    let update = await iterator.next()
    #expect(update?.message == "done")
}

@Test func lowDiskSpaceDuringModelDownloadHasASpecificRecoveryMessage() async throws {
    let log = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: log) }
    try Data().write(to: log)
    do {
        try await InstallProcess().run(URL(fileURLWithPath: "/bin/sh"), ["-c", "exit \(ENOSPC)"], environment: nil, log: log)
        Issue.record("An out-of-space download cannot be successful.")
    } catch let error as MiningError {
        #expect(error.localizedDescription.contains("disk space"))
        #expect(error.localizedDescription.contains("another folder"))
    }
}

@Test func interruptedInstallationDoesNotReplaceTheWorkingInterpreter() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let isolated = root.appendingPathComponent("Environments/parakeet-ultra/.venv/bin/python")
    try FileManager.default.createDirectory(at: isolated.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("#!/bin/sh\n".utf8).write(to: isolated)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: isolated.path)
    #expect(SpeechInstallation.python(runtime: root, model: .parakeetUltra) == root.appendingPathComponent(".venv/bin/python"))
    let manifest: [String: Any] = ["protocol": 1, "environments": ["parakeet-ultra": "Environments/parakeet-ultra/.venv/bin/python"]]
    try JSONSerialization.data(withJSONObject: manifest).write(to: root.appendingPathComponent("manifest.json"))
    #expect(SpeechInstallation.python(runtime: root, model: .parakeetUltra) == isolated)
    #expect(SpeechInstallation.python(runtime: root, model: .whisperLargeV3) == root.appendingPathComponent(".venv/bin/python"))
}

@Test func installedStatusRequiresTheSelectedModelsAndQwenAligner() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let directories = SpeechDirectories(directory: root)
    let bin = directories.runtimeDirectory.appendingPathComponent(".venv/bin")
    try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
    let python = bin.appendingPathComponent("python")
    try Data("#!/bin/sh\n".utf8).write(to: python)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: python.path)
    let manifest: [String: Any] = ["protocol": 1, "models": [
        "qwen3-asr-1.7b": ["path": "qwen3-asr-1.7b/rev", "revision": "rev"],
        "qwen3-aligner": ["path": "qwen3-aligner/rev", "revision": "rev"]]]
    try JSONSerialization.data(withJSONObject: manifest).write(to: directories.runtimeDirectory.appendingPathComponent("manifest.json"))
    let recognizer = directories.modelsDirectory.appendingPathComponent("qwen3-asr-1.7b/rev")
    let aligner = directories.modelsDirectory.appendingPathComponent("qwen3-aligner/rev")
    try FileManager.default.createDirectory(at: recognizer.appendingPathComponent("weights"), withIntermediateDirectories: true)
    try Data([1]).write(to: recognizer.appendingPathComponent("weights/model.safetensors"))
    #expect(!SpeechInstallation.isInstalled(.qwen3ASR, in: directories))
    try FileManager.default.createDirectory(at: aligner, withIntermediateDirectories: true)
    try Data([1]).write(to: aligner.appendingPathComponent("config.json"))
    try FileManager.default.createDirectory(at: aligner.appendingPathComponent(".cache"), withIntermediateDirectories: true)
    try Data([1]).write(to: aligner.appendingPathComponent(".cache/partial.npz"))
    let weights = aligner.appendingPathComponent("model.npz")
    try Data().write(to: weights)
    #expect(!SpeechInstallation.isInstalled(.qwen3ASR, in: directories))
    try Data([2]).write(to: weights)
    #expect(SpeechInstallation.isInstalled(.qwen3ASR, in: directories))
    #expect(SpeechInstallation.installedModels(in: directories) == [.qwen3ASR])
    #expect(!SpeechInstallation.isInstalled(.whisperLargeV3, in: directories))
    try FileManager.default.removeItem(at: python)
    #expect(!SpeechInstallation.isInstalled(.qwen3ASR, in: directories))
}

@Test func nativeModelRequiresNonemptyWeightsAndSupportsRelocatedLinks() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let directories = SpeechDirectories(directory: root)
    let bin = directories.runtimeDirectory.appendingPathComponent(".venv/bin")
    try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: bin.appendingPathComponent("python"), withDestinationURL: URL(fileURLWithPath: "/bin/sh"))
    let name = TranscriptionModel.cohereTranscribe2.rawValue
    let manifest: [String: Any] = ["protocol": 1, "models": [
        name: ["path": "/previous/Models/\(name)/rev/weights.gguf", "revision": "rev"]]]
    try JSONSerialization.data(withJSONObject: manifest).write(to: directories.runtimeDirectory.appendingPathComponent("manifest.json"))
    let folder = directories.modelsDirectory.appendingPathComponent("\(name)/rev")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let cache = root.appendingPathComponent("cached")
    try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("weights.gguf"), withDestinationURL: cache)
    #expect(SpeechInstallation.installedModels(in: directories).isEmpty)
    try Data().write(to: cache)
    #expect(SpeechInstallation.installedModels(in: directories).isEmpty)
    try Data([1]).write(to: cache)
    #expect(SpeechInstallation.installedModels(in: directories) == [.cohereTranscribe2])
    try FileManager.default.removeItem(at: cache)
    try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
    #expect(SpeechInstallation.installedModels(in: directories).isEmpty)
}

@Test func modelInstallationIntegration() async throws {
    let environment = ProcessInfo.processInfo.environment
    guard environment["VG_INSTALL_INTEGRATION"] == "1" else { return }
    let modelName = environment["VG_INSTALL_MODEL"] ?? TranscriptionModel.parakeetUltra.rawValue
    let model = try #require(TranscriptionModel(rawValue: modelName))
    let directories = SpeechDirectories.load(
        defaults: UserDefaults(suiteName: "io.antoine.vg-sentence-mining") ?? .standard,
        environment: environment)
    let otherModels = Set(TranscriptionModel.allCases.filter { $0 != model && SpeechInstallation.isInstalled($0, in: directories) })
    try await SpeechModelInstaller().install(model, in: directories) { progress in
        print(progress.message)
    }
    #expect(SpeechInstallation.isInstalled(model, in: directories))
    #expect(Set(TranscriptionModel.allCases.filter { $0 != model && SpeechInstallation.isInstalled($0, in: directories) }) == otherModels)
    let engine = LocalSpeechEngine()
    try await engine.prepare(modelDirectory: directories.modelsDirectory, model: model)
    let silent = try await engine.transcribe(Array(repeating: 0, count: 16000), language: .german)
    #expect(silent.isEmpty)
    await engine.unload()
}
