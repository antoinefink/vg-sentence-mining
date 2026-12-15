import Foundation
import MiningCore
@testable import MiningSpeech
import Testing

@Test func speechEnvironmentDoesNotInheritAnUnrelatedPythonRuntime() {
    let inherited = [
        "UV_CACHE_DIR": "uv", "PIP_CONFIG_FILE": "pip", "HF_HOME": "cache", "PYTHONHOME": "home",
        "PYTHONPATH": "foreign", "VIRTUAL_ENV": "venv", "__PYVENV_LAUNCHER__": "launcher",
        "TRANSCRIBE_LIBRARY": "library", "HOME": "/users/test", "PATH": "/bin", "LANG": "de_DE.UTF-8"
    ]
    let clean = SpeechProcess.environment(from: inherited)
    #expect(clean == ["HOME": "/users/test", "PATH": "/bin", "LANG": "de_DE.UTF-8", "PYTHONNOUSERSITE": "1"])
}

private func fakeWorker(runtime: URL, model: TranscriptionModel = .parakeetUltra, script: String) throws -> SpeechWorker {
    let bin = runtime.appendingPathComponent(".venv/bin", isDirectory: true)
    try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
    let executable = bin.appendingPathComponent("python")
    try ("#!/bin/sh\n" + script + "\n").write(to: executable, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
    return try SpeechWorker(runtime: runtime, models: runtime.appendingPathComponent("Selected Models", isDirectory: true), model: model)
}

@Test func workerExitIsDetectedEvenWhenAChildInheritsItsOutput() async throws {
    let runtime = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: runtime) }
    let worker = try fakeWorker(runtime: runtime, script: "/bin/sleep 5 & exit 1")
    let start = Date()
    await #expect(throws: (any Error).self) { try await worker.start() }
    await worker.shutdown()
    #expect(Date().timeIntervalSince(start) < 3)
}

@Test func cancellingALargeRequestDoesNotWaitForAnInheritedInputPipe() async throws {
    let runtime = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: runtime) }
    let worker = try fakeWorker(runtime: runtime, script: """
    exec 3<&0
    (trap '' TERM; exec /bin/sleep 6 <&3) &
    printf '%s\\n' '{"kind":"ready","protocol":1,"model":"parakeet-ultra","glossarySupported":false}'
    /bin/dd bs=1 count=1 of="${0%/.venv/bin/python}/started"
    wait
    """)
    try await worker.start()
    let request = Task {
        try await worker.transcribe(Array(repeating: 0.1, count: 512000), language: .german, glossary: [])
    }
    let marker = runtime.appendingPathComponent("started")
    for _ in 0..<200 {
        if (try? Data(contentsOf: marker).count) == 1 { break }
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(try Data(contentsOf: marker).count == 1)
    let start = Date()
    request.cancel()
    await #expect(throws: CancellationError.self) { try await request.value }
    await worker.shutdown()
    #expect(Date().timeIntervalSince(start) < 3)
}

@Test func largeRequestsDetectWorkerExitWhenANonReaderStillHasStdin() async throws {
    let runtime = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: runtime) }
    let worker = try fakeWorker(runtime: runtime, script: """
    exec 3<&0
    /bin/sleep 6 <&3 >/dev/null &
    printf '%s\\n' '{"kind":"ready","protocol":1,"model":"parakeet-ultra","glossarySupported":false}'
    /bin/sleep 0.3
    exit 1
    """)
    try await worker.start()
    let start = Date()
    await #expect(throws: (any Error).self) {
        try await worker.transcribe(Array(repeating: 0.1, count: 512000), language: .german, glossary: [])
    }
    await worker.shutdown()
    #expect(Date().timeIntervalSince(start) < 3)
}
@Test func exitedSpeechWorkerReportsAnErrorWithoutCrashingTheApp() async throws {
    let runtime = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: runtime) }
    let script = """
    printf '%s\\n' "$@" > "${0%/.venv/bin/python}/arguments.txt"
    printf '%s\\n' '{"kind":"ready","protocol":1,"model":"parakeet-ultra","glossarySupported":false}'
    exit 0
    """
    let models = runtime.appendingPathComponent("Selected Models", isDirectory: true)
    let worker = try fakeWorker(runtime: runtime, script: script)
    try await worker.start()
    let arguments = try String(contentsOf: runtime.appendingPathComponent("arguments.txt"), encoding: .utf8)
        .components(separatedBy: "\n")
    let modelsFlag = try #require(arguments.firstIndex(of: "--models"))
    #expect(arguments[modelsFlag + 1] == models.path)
    try await Task.sleep(for: .milliseconds(50))
    await #expect(throws: (any Error).self) {
        try await worker.transcribe(Array(repeating: 0.1, count: 16000), language: .german, glossary: [])
    }
    await worker.shutdown()
}

@Test func largeRequestsReachAReadingWorkerWithoutTruncation() throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: file) }
    try Data().write(to: file)
    let sink = try FileHandle(forWritingTo: file)
    defer { try? sink.close() }
    let process = Process(), input = Pipe()
    process.executableURL = URL(fileURLWithPath: "/bin/cat")
    process.standardInput = input
    process.standardOutput = sink
    let writer = input.fileHandleForWriting
    try SpeechProcess.configureWriter(writer)
    try process.run()
    defer { SpeechProcess.terminate(process) }
    let data = Data((0..<2_750_000).map { i in UInt8(truncatingIfNeeded: i ^ (i >> 8) ^ (i >> 16)) })
    try SpeechProcess.write(data, to: writer, process: process, cancelled: { false })
    try writer.close()
    process.waitUntilExit()
    #expect(process.terminationStatus == 0)
    #expect(try Data(contentsOf: file) == data)
}

@Test func speechRequestPreservesFloatBytesAndOnlySendsUsableGlossaryTerms() async throws {
    let runtime = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: runtime) }
    let worker = try fakeWorker(runtime: runtime, model: .whisperLargeV3, script: #"""
    printf '%s\n' '{"kind":"ready","protocol":1,"model":"whisper-large-v3","glossarySupported":true}'
    IFS= read -r line
    printf '%s\n' "$line" > "${0%/.venv/bin/python}/request.json"
    id=$(printf '%s\n' "$line" | /usr/bin/sed -E 's/.*"id":"([^"]+)".*/\1/')
    printf '{"id":"%s","words":[{"text":"A","start":0.05,"end":0.1005},{"text":"B","start":0.05,"end":0.075}]}\n' "$id"
    """#)
    let glossary = (1...500).map { "Term \($0)" }
    let audio = Array(repeating: Float(0.99999994), count: 1_600)
    try await worker.start()
    let words = try await worker.transcribe(audio, language: .german, glossary: glossary)
    await worker.shutdown()
    #expect(words == [.init(text: "A", start: 0.05, end: 0.1), .init(text: "B", start: 0.05, end: 0.075)])
    let data = try Data(contentsOf: runtime.appendingPathComponent("request.json"))
    let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    let encoded = try #require(json["audio"] as? String)
    #expect(Data(base64Encoded: encoded) == audio.withUnsafeBytes { Data($0) })
    #expect(json["glossary"] as? [String] == Array(glossary.prefix(32)))
    #expect(!String(decoding: data, as: UTF8.self).contains("\\/"))
}

@Test(arguments: [
    #"[{"text":"Ende","start":1.0005,"end":1.0009}]"#,
    #"[{"text":"   ","start":0.0,"end":0.1}]"#,
    #"[{"text":"a","start":0.5,"end":0.7},{"text":"b","start":0.4,"end":0.8}]"#
])
func workerRejectsInvalidTimingsBeforeClippingTheLastWord(reply: String) async throws {
    let runtime = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: runtime) }
    let worker = try fakeWorker(runtime: runtime, script: #"""
    printf '%s\n' '{"kind":"ready","protocol":1,"model":"parakeet-ultra","glossarySupported":false}'
    IFS= read -r line
    id=$(printf '%s\n' "$line" | /usr/bin/sed -E 's/.*"id":"([^"]+)".*/\1/')
    printf '{"id":"%s","words":%s}\n' "$id" '\#(reply)'
    """#)
    try await worker.start()
    let error = await #expect(throws: MiningError.self) {
        try await worker.transcribe(Array(repeating: 0.1, count: 16_000), language: .german, glossary: [])
    }
    #expect(error?.localizedDescription.contains("invalid word timings") == true)
    await worker.shutdown()
}

@Test func oneFailedWindowLeavesTheWorkerReadyForLaterAudio() async throws {
    let runtime = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: runtime) }
    let worker = try fakeWorker(runtime: runtime, script: #"""
    printf '%s\n' '{"kind":"ready","protocol":1,"model":"parakeet-ultra","glossarySupported":false}'
    reply() { IFS= read -r line; id=$(printf '%s\n' "$line" | /usr/bin/sed -E 's/.*"id":"([^"]+)".*/\1/'); printf '{"id":"%s",%s}\n' "$id" "$1"; }
    reply '"error":"This audio failed.","recoverable":true'
    reply '"words":[{"text":"Weiter","start":0.1,"end":0.5}]'
    reply '"error":"The request is invalid."'
    reply '"words":[]'
    """#)
    let audio = Array(repeating: Float(0.1), count: 16_000)
    try await worker.start()
    await #expect(throws: RecognitionWindowError.self) { try await worker.transcribe(audio, language: .german, glossary: []) }
    #expect(try await worker.transcribe(audio, language: .german, glossary: []).map(\.text) == ["Weiter"])
    // Other errors still end the worker.
    await #expect(throws: MiningError.self) { try await worker.transcribe(audio, language: .german, glossary: []) }
    await #expect(throws: (any Error).self) { try await worker.transcribe(audio, language: .german, glossary: []) }
    await worker.shutdown()
}

@Test func workerChecksTheReplySizeEvenWhenTheLastChunkIncludesANewline() async throws {
    let runtime = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: runtime) }
    let worker = try fakeWorker(runtime: runtime, script: #"""
    printf '%8388580s' ''
    /bin/sleep 0.1
    printf '%s\n' '{"kind":"ready","protocol":1,"model":"parakeet-ultra","glossarySupported":false}'
    """#)
    let error = await #expect(throws: MiningError.self) { try await worker.start() }
    #expect(error?.localizedDescription.contains("size limit") == true)
    await worker.shutdown()
}

@Test func missingModelsFolderReportsTheConfiguredFolderProblem() async {
    let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    do {
        try await LocalSpeechEngine().prepare(modelDirectory: missing)
        Issue.record("A missing models folder must not load.")
    } catch {
        #expect(error.localizedDescription.contains("models folder"))
        #expect(error.localizedDescription.contains("Settings"))
    }
}
