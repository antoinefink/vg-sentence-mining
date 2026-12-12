import Foundation
import Synchronization
import Testing
@testable import MiningCore

private final class MockProtocol: URLProtocol, @unchecked Sendable {
    static let handler = Mutex<(@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))?>(nil)
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let handle = Self.handler.withLock { $0! }
            var captured = request
            if captured.httpBody == nil, let stream = captured.httpBodyStream {
                stream.open()
                defer { stream.close() }
                var body = Data(), buffer = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let count = stream.read(&buffer, maxLength: buffer.count)
                    if count <= 0 { break }
                    body.append(contentsOf: buffer.prefix(count))
                }
                captured.httpBody = body
            }
            let (response, data) = try handle(captured)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}

@Suite(.serialized) struct NetworkServicesTests {
    private func session(_ handler: @escaping @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)) -> URLSession {
        MockProtocol.handler.withLock { $0 = handler }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockProtocol.self]
        return URLSession(configuration: configuration)
    }

    @Test(arguments: [
        (GameLanguage.czech, "svoboda", "Czech", "cs-CZ"), (.danish, "frihed", "Danish", "da-DK"),
        (.dutch, "vrijheid", "Dutch", "nl-NL"), (.english, "freedom", "English", "en-US"),
        (.finnish, "vapaus", "Finnish", "fi-FI"), (.french, "liberté", "French", "fr-FR"),
        (.german, "Freiheit", "German", "de-DE"), (.greek, "ελευθερία", "Greek", "el-GR"),
        (.hungarian, "szabadság", "Hungarian", "hu-HU"), (.indonesian, "kebebasan", "Indonesian", "id-ID"),
        (.italian, "libertà", "Italian", "it-IT"), (.polish, "wolność", "Polish", "pl-PL"),
        (.portuguese, "liberdade", "Portuguese", "pt-PT"), (.romanian, "libertate", "Romanian", "ro-RO"),
        (.russian, "свобода", "Russian", "ru-RU"), (.spanish, "libertad", "Spanish", "es-ES"),
        (.swedish, "frihet", "Swedish", "sv-SE"), (.turkish, "özgürlük", "Turkish", "tr-TR"),
        (.ukrainian, "свобода", "Ukrainian", "uk-UA"), (.vietnamese, "tự do", "Vietnamese", "vi-VN")
    ], PronunciationModel.allCases)
    func generatesOnlyTheTargetWordWithTheCorrectLanguage(fixture: (GameLanguage, String, String, String), model: PronunciationModel) async throws {
        let (language, word, name, locale) = fixture
        let requests = Mutex<[URLRequest]>([])
        let audio = Data([73, 68, 51, 1, 2, 3])
        let network = session { request in
            requests.withLock { $0.append(request) }
            let result = request.httpMethod == "POST"
                ? Data(#"{"id":"abc123","status":"succeeded","output":"https://replicate.delivery/test/word.mp3"}"#.utf8) : audio
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, result)
        }
        let inworldLanguages = ["en", "fr", "de", "it", "pt", "ru", "es", "nl", "pl"]
        if model == .inworldTTS2, !inworldLanguages.contains(language.rawValue) {
            await #expect(throws: MiningError.self) {
                try await ReplicatePronunciation(session: network).generate(word: word, language: language, model: model, token: "test-token")
            }
            #expect(requests.withLock { $0.isEmpty })
            return
        }
        let result = try await ReplicatePronunciation(session: network).generate(word: word, language: language, model: model, token: "test-token")
        #expect(result == audio)
        let sent = requests.withLock { $0 }
        #expect(sent.count == 2)
        let expectedPath: String
        let expectedInput: [String: Any]
        switch model {
        case .speech28HD:
            expectedPath = "/v1/models/minimax/speech-2.8-hd/predictions"
            expectedInput = ["text": word, "voice_id": language == .german ? "German_FriendlyMan" : language == .spanish ? "Spanish_Narrator" : "English_Wiselady", "language_boost": name, "audio_format": "mp3", "sample_rate": 32000, "speed": 1, "emotion": "neutral"]
        case .elevenV3:
            expectedPath = "/v1/models/elevenlabs/v3/predictions"
            expectedInput = ["prompt": word, "voice": "Rachel", "language_code": language.rawValue]
        case .inworldTTS2:
            expectedPath = "/v1/models/inworld/realtime-tts-2/predictions"
            expectedInput = ["text": word, "voice_id": "Dennis", "language": language.rawValue, "audio_format": "mp3", "sample_rate": 48000]
        case .gemini31Flash:
            expectedPath = "/v1/models/google/gemini-3.1-flash-tts/predictions"
            expectedInput = ["text": word, "voice": "Iapetus", "language_code": locale, "prompt": "Pronounce only the provided word clearly and naturally, at a measured pace. Use neutral dictionary pronunciation, with no introduction or extra words."]
        }
        #expect(sent[0].url?.path == expectedPath)
        #expect(sent[0].value(forHTTPHeaderField: "Authorization") == "Bearer test-token")
        #expect(sent[0].value(forHTTPHeaderField: "Cancel-After") == "60s")
        let body = try JSONSerialization.jsonObject(with: sent[0].httpBody!) as! [String: Any]
        let input = body["input"] as! [String: Any]
        #expect(NSDictionary(dictionary: input).isEqual(NSDictionary(dictionary: expectedInput)))
    }

    @Test func refusesAudioURLsOutsideReplicateWithoutSendingCredentials() async throws {
        let requests = Mutex<[URLRequest]>([])
        let network = session { request in
            requests.withLock { $0.append(request) }
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(#"{"id":"abc123","status":"succeeded","output":"https://evil.example/word.mp3"}"#.utf8))
        }
        await #expect(throws: MiningError.self) {
            try await ReplicatePronunciation(session: network).generate(word: "Hallo", language: .german, token: "test-token")
        }
        #expect(requests.withLock { $0.allSatisfy { $0.url?.host == "api.replicate.com" } })
    }

    @Test(arguments: [
        #"{"id":"other","status":"succeeded","output":"https://replicate.delivery/other.mp3"}"#,
        #"{"id":"original","output":"private-provider-detail"}"#,
    ])
    func rejectsInvalidPronunciationPollsAndCancelsOnlyTheOriginalPrediction(reply: String) async throws {
        let requests = Mutex<[String]>([])
        let network = session { request in
            let path = request.url!.path
            requests.withLock { $0.append("\(request.httpMethod!) \(path)") }
            let body = path.hasSuffix("/predictions") ? #"{"id":"original","status":"processing"}"# : reply
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
        }
        do {
            _ = try await ReplicatePronunciation(session: network).generate(word: "Hola", language: .spanish, token: "test-token")
            Issue.record("An invalid prediction must not return audio")
        } catch {
            #expect(error.localizedDescription == "Replicate returned an invalid prediction.")
        }
        #expect(requests.withLock { $0 } == [
            "POST /v1/models/minimax/speech-2.8-hd/predictions",
            "GET /v1/predictions/original",
            "POST /v1/predictions/original/cancel",
        ])
    }

    @Test(arguments: [16_385, 5 * 1024 * 1024, 5 * 1024 * 1024 + 1])
    func pronunciationAudioWithoutContentLengthHonorsTheStreamingLimit(size: Int) async throws {
        var fixture = Data(repeating: 0x41, count: size)
        fixture[0] = 0x42
        fixture[size - 1] = 0x43
        let network = session { [fixture] request in
            let data = request.httpMethod == "POST"
                ? Data(#"{"id":"abc123","status":"succeeded","output":"https://replicate.delivery/word.mp3"}"#.utf8) : fixture
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
        }
        let client = ReplicatePronunciation(session: network)
        if size > 5 * 1024 * 1024 {
            await #expect(throws: MiningError.self) {
                try await client.generate(word: "Hola", language: .spanish, token: "test-token")
            }
        } else {
            let audio = try await client.generate(word: "Hola", language: .spanish, token: "test-token")
            #expect(audio == fixture)
        }
    }

    @Test func pollsPendingPredictionsAndDoesNotExposeProviderErrorBodies() async throws {
        let calls = Mutex(0)
        let network = session { request in
            let index = calls.withLock { $0 += 1; return $0 }
            let json = index == 1 ? #"{"id":"abc123","status":"starting"}"# : #"{"id":"abc123","status":"failed","error":"private-provider-detail"}"#
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(json.utf8))
        }
        do {
            _ = try await ReplicatePronunciation(session: network).generate(word: "Hola", language: .spanish, token: "test-token")
            Issue.record("A failed prediction must not return audio")
        } catch {
            #expect(!error.localizedDescription.contains("private-provider-detail"))
        }
        #expect(calls.withLock { $0 } >= 2)
    }

    @Test func exportsWordAudioOnFrontAndSentenceMediaOnBack() async throws {
        let requests = Mutex<[URLRequest]>([])
        let network = session { request in
            requests.withLock { $0.append(request) }
            let action = (try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any])["action"] as! String
            let result: Any
            switch action {
            case "getActiveProfile": result = "Fixture"
            case "deckNames": result = ["Default"]
            case "modelFieldNames": result = ["Front", "Back"]
            default: result = 123
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, try JSONSerialization.data(withJSONObject: ["result": result, "error": NSNull()]))
        }
        let wordAudio = try AudioFixture.wave(amplitude: 0.02), sentenceAudio = try AudioFixture.wave(amplitude: 0.6), picture = Data([5, 6])
        let configuration = AnkiNoteConfiguration(profileName: "Fixture", deckName: "Default", noteTypeName: "Basic", mapping: AnkiNoteConfiguration.suggestedMapping(fields: ["Front", "Back"]))
        let id = try await AnkiClient(session: network).send(word: "<Wort>", sentence: "Ein <Satz>.", explanation: .init(dictionaryForm: "Wort", definition: "word", sentenceTranslation: "A sentence."), screenshot: picture, sentenceAudio: sentenceAudio, wordAudio: wordAudio, configuration: configuration)
        #expect(id == 123)
        let request = requests.withLock { $0.last! }
        let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
        let note = (body["params"] as! [String: Any])["note"] as! [String: Any]
        let fields = note["fields"] as! [String: String]
        #expect(fields["Front"] == "")
        #expect(fields["Back"]!.contains("&lt;Wort&gt;"))
        #expect(fields["Back"]!.contains("Ein &lt;Satz&gt;."))
        let audio = note["audio"] as! [[String: Any]]
        #expect(audio.count == 2)
        #expect(audio[0]["fields"] as? [String] == ["Front"])
        #expect((audio[0]["filename"] as? String)?.hasSuffix(".wav") == true)
        let wordBase64 = try #require(audio[0]["data"] as? String)
        let exportedWord = try AudioFixture.read(#require(Data(base64Encoded: wordBase64)))
        #expect(abs(AudioFixture.rms(exportedWord.channels[0]) - 0.1) < 0.002)
        #expect(audio[1]["fields"] as? [String] == ["Back"])
        let sentenceBase64 = try #require(audio[1]["data"] as? String)
        let exportedSentence = try AudioFixture.read(#require(Data(base64Encoded: sentenceBase64)))
        #expect(abs(AudioFixture.rms(exportedSentence.channels[0]) - 0.1) < 0.002)
        #expect((note["picture"] as! [[String: Any]])[0]["fields"] as? [String] == ["Back"])
    }

    @Test(arguments: [["Front", "Front"], ["Front", " "], []])
    func rejectsMalformedAnkiFieldLists(fields: [String]) async throws {
        let network = session { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, try JSONSerialization.data(withJSONObject: ["result": fields, "error": NSNull()]))
        }
        await #expect(throws: MiningError.self) { try await AnkiClient(session: network).fields(noteType: "Basic") }
    }

    @Test(arguments: ["false", "true", "-1", "0", "1.25", "null", "123", "timeout", "lost", "malformed", "rejection", "contradictory", "offline", "http500"])
    func optionalAnkiContentAndNoteConfirmation(receipt: String) async throws {
        let sent = Mutex<[Data]>([])
        let network = session { request in
            let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            let result: Any
            switch body["action"] as? String {
            case "getActiveProfile": result = "Fixture"
            case "deckNames": result = ["Default"]
            case "modelFieldNames": result = ["Front", "Back"]
            case "addNote":
                sent.withLock { $0.append(request.httpBody!) }
                if receipt == "timeout" { throw URLError(.timedOut) }
                if receipt == "lost" { throw URLError(.networkConnectionLost) }
                if receipt == "offline" { throw URLError(.cannotConnectToHost) }
                if receipt == "http500" {
                    let failure = HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!
                    return (failure, Data("Server error".utf8))
                }
                if receipt == "contradictory" { return (response, Data(#"{"result":123,"error":"Anki error."}"#.utf8)) }
                if receipt == "rejection" {
                    let rejected = HTTPURLResponse(url: request.url!, statusCode: 400, httpVersion: nil, headerFields: nil)!
                    return (rejected, Data(#"{"result":null,"error":"Choose another deck."}"#.utf8))
                }
                return (response, Data("{\"result\":\(receipt),\"error\":null}".utf8))
            default: throw MiningError.message("Unexpected action")
            }
            return (response, try JSONSerialization.data(withJSONObject: ["result": result, "error": NSNull()]))
        }
        let audio = try AudioFixture.wave(amplitude: 0.1)
        let config = AnkiNoteConfiguration(profileName: "Fixture", deckName: "Default", noteTypeName: "Basic",
                                           mapping: [.word: "Back", .dictionaryForm: "Back", .wordAudio: "Front", .sentenceAudio: "Back"])
        do {
            let id = try await AnkiClient(session: network).send(word: "Wort", sentence: "Ein Wort.",
                explanation: .init(dictionaryForm: "Wort", definition: "", sentenceTranslation: ""),
                screenshot: nil, sentenceAudio: audio, wordAudio: audio, configuration: config)
            #expect(receipt == "123" && id == 123)
        } catch let error as MiningError {
            #expect(receipt != "123")
            if receipt == "rejection" {
                #expect(error.localizedDescription == "Choose another deck.")
            } else if receipt == "offline" {
                #expect(error.localizedDescription.contains("Couldn’t reach"))
            } else {
                #expect(error.localizedDescription.contains("Check your collection"))
                if receipt == "contradictory" { #expect(error.localizedDescription.contains("Anki error.")) }
            }
        }
        #expect(sent.withLock { $0.count } == 1)
        let payload = try #require(sent.withLock { $0.first })
        let body = try JSONSerialization.jsonObject(with: payload) as! [String: Any]
        let note = (body["params"] as! [String: Any])["note"] as! [String: Any]
        #expect((note["picture"] as? [Any])?.isEmpty == true)
        #expect((note["fields"] as? [String: String])?["Back"] == "<b>Wort</b>")
    }

    @Test(arguments: [
        ("verwest", "verwesen", "Seine Leiche verwest in der Sonne.", "verwesen"),
        ("Häusern", "das Haus", "Wir wohnen in großen Häusern.", "das Haus"),
        ("grünen", "grün", "Sie sitzt auf dem grünen Stuhl.", "grün"),
        ("in der Sonne", "Sonne", "Er sitzt in der Sonne.", "in der Sonne")
    ])
    func dictionaryTargetIsPronouncedAndExportedWithTheOriginalSentence(selected: String, dictionary: String, sentence: String, expected: String) async throws {
        let requests = Mutex<[URLRequest]>([])
        let audio = try AudioFixture.wave(amplitude: 0.1)
        let names = ["Target Word", "Definitions", "Sentence", "Sentence Translation", "Word Audio", "Sentence Audio", "Screenshot", "Is Audio Card", "Is Vocabulary Card"]
        let network = session { request in
            requests.withLock { $0.append(request) }
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            if request.url?.host == "replicate.delivery" { return (response, audio) }
            if request.url?.host == "api.replicate.com" {
                return (response, try JSONSerialization.data(withJSONObject: [
                    "id": "fixture", "status": "succeeded", "output": "https://replicate.delivery/fixture.wav"
                ]))
            }
            let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
            let result: Any
            switch body["action"] as? String {
            case "getActiveProfile": result = "Fixture"
            case "deckNames": result = ["German::Mining"]
            case "modelFieldNames": result = names
            default: result = 123
            }
            return (response, try JSONSerialization.data(withJSONObject: ["result": result, "error": NSNull()]))
        }
        let target = try #require(LearningTarget.resolve(selectedText: selected, dictionaryForm: dictionary))
        let wordAudio = try await ReplicatePronunciation(session: network).generate(word: target, language: .german, token: "test-token")
        let configuration = AnkiNoteConfiguration(profileName: "Fixture", deckName: "German::Mining", noteTypeName: "Migaku German Custom", mapping: AnkiNoteConfiguration.suggestedMapping(fields: names))
        _ = try await AnkiClient(session: network).send(word: target, sentence: sentence,
            explanation: .init(dictionaryForm: dictionary, definition: "Contextual meaning", sentenceTranslation: "Translation"),
            screenshot: Data([1]), sentenceAudio: audio, wordAudio: wordAudio, configuration: configuration)
        let captured = requests.withLock { $0 }
        let tts = try #require(captured.first { $0.url?.host == "api.replicate.com" })
        let ttsBody = try JSONSerialization.jsonObject(with: tts.httpBody!) as! [String: Any]
        #expect((ttsBody["input"] as! [String: Any])["text"] as? String == expected)
        let exported = try JSONSerialization.jsonObject(with: captured.last!.httpBody!) as! [String: Any]
        let note = (exported["params"] as! [String: Any])["note"] as! [String: Any]
        let fields = note["fields"] as! [String: String]
        #expect(fields["Target Word"] == expected)
        #expect(fields["Sentence"] == sentence)
    }

    @Test func profileChangesPreventEveryAnkiWrite() async throws {
        let actions = Mutex<[String]>([])
        let network = session { request in
            let action = (try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any])["action"] as! String
            actions.withLock { $0.append(action) }
            let result: Any = action == "getActiveProfile" ? "Different profile" : action == "deckNames" ? ["Default"] : ["Front", "Back"]
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, try JSONSerialization.data(withJSONObject: ["result": result, "error": NSNull()]))
        }
        let configuration = AnkiNoteConfiguration(profileName: "Expected profile", deckName: "Default", noteTypeName: "Basic", mapping: AnkiNoteConfiguration.suggestedMapping(fields: ["Front", "Back"]))
        await #expect(throws: MiningError.self) {
            try await AnkiClient(session: network).send(word: "Wort", sentence: "Ein Satz.", explanation: .init(dictionaryForm: "Wort", definition: "word", sentenceTranslation: "A sentence."), screenshot: Data([1]), sentenceAudio: Data([2]), wordAudio: Data([3]), configuration: configuration)
        }
        #expect(!actions.withLock { $0 }.contains("addNote"))
        #expect(!actions.withLock { $0 }.contains("storeMediaFile"))
    }

    @Test func profileChangesWhilePreparingAudioPreventTheExport() async throws {
        let reads = Mutex(0)
        let actions = Mutex<[String]>([])
        let network = session { request in
            let action = (try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any])["action"] as! String
            actions.withLock { $0.append(action) }
            let result: Any
            switch action {
            case "getActiveProfile": result = reads.withLock { $0 += 1; return $0 == 1 ? "Fixture" : "Changed" }
            case "deckNames": result = ["Default"]
            case "modelFieldNames": result = ["Front", "Back"]
            default: throw MiningError.message("Unexpected write")
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, try JSONSerialization.data(withJSONObject: ["result": result, "error": NSNull()]))
        }
        let audio = try AudioFixture.wave(amplitude: 0.1)
        let configuration = AnkiNoteConfiguration(profileName: "Fixture", deckName: "Default", noteTypeName: "Basic", mapping: AnkiNoteConfiguration.suggestedMapping(fields: ["Front", "Back"]))
        await #expect(throws: MiningError.self) {
            try await AnkiClient(session: network).send(word: "Wort", sentence: "Ein Satz.", explanation: .init(dictionaryForm: "Wort", definition: "word", sentenceTranslation: "A sentence."), screenshot: Data([1]), sentenceAudio: audio, wordAudio: audio, configuration: configuration)
        }
        #expect(reads.withLock { $0 } == 2)
        #expect(!actions.withLock { $0 }.contains("addNote"))
    }

    @Test func discoversAnkiProfileDecksAndNoteTypesWithoutAnyWriteActions() async throws {
        let actions = Mutex<[String]>([])
        let network = session { request in
            let action = (try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any])["action"] as! String
            actions.withLock { $0.append(action) }
            let result: Any
            switch action {
            case "getActiveProfile": result = "Fixture"
            case "deckNames": result = ["German::Mining", "Spanish::Mining"]
            case "modelNames": result = ["Migaku German Custom", "Migaku Spanish Custom"]
            default: throw MiningError.message("Discovery attempted a non-read action")
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, try JSONSerialization.data(withJSONObject: ["result": result, "error": NSNull()]))
        }
        let catalog = try await AnkiClient(session: network).catalog()
        #expect(catalog.profileName == "Fixture")
        #expect(catalog.decks == ["German::Mining", "Spanish::Mining"])
        #expect(catalog.noteTypes == ["Migaku German Custom", "Migaku Spanish Custom"])
        #expect(actions.withLock { $0 }.allSatisfy { ["getActiveProfile", "deckNames", "modelNames"].contains($0) })
    }

    @Test func rejectsCatalogWhenAnkiSwitchesProfilesDuringDiscovery() async throws {
        let profileReads = Mutex(0)
        let network = session { request in
            let action = (try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any])["action"] as! String
            let result: Any
            switch action {
            case "getActiveProfile": result = profileReads.withLock { $0 += 1; return $0 == 1 ? "First profile" : "Second profile" }
            case "deckNames": result = ["Default"]
            case "modelNames": result = ["Basic"]
            default: throw MiningError.message("Discovery attempted a non-read action")
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, try JSONSerialization.data(withJSONObject: ["result": result, "error": NSNull()]))
        }
        await #expect(throws: MiningError.self) { try await AnkiClient(session: network).catalog() }
        #expect(profileReads.withLock { $0 } == 2)
    }

    @Test(arguments: [URLError.Code.timedOut, .networkConnectionLost, .cannotConnectToHost])
    func failedDiscoveryDoesNotImplyAPossibleWrite(code: URLError.Code) async throws {
        let network = session { request in
            let body = try #require(JSONSerialization.jsonObject(with: request.httpBody!) as? [String: Any])
            #expect(body["action"] as? String == "getActiveProfile")
            throw URLError(code)
        }
        let error = await #expect(throws: MiningError.self) { try await AnkiClient(session: network).catalog() }
        #expect(error?.localizedDescription.contains("Couldn’t reach") == true)
        #expect(error?.localizedDescription.contains("Check your collection") == false)
    }

    @Test(arguments: [true, false])
    func detectsMeguriWhenTheProfileActionIsUnsupported(collectionOpen: Bool) async throws {
        let paths = Mutex<[String]>([])
        let network = session { request in
            let url = try #require(request.url)
            paths.withLock { $0.append(url.path) }
            let body: [String: Any]
            switch url.path {
            case "", "/":
                let payload = try #require(JSONSerialization.jsonObject(with: request.httpBody!) as? [String: Any])
                #expect(payload["action"] as? String == "getActiveProfile")
                body = ["result": NSNull(), "error": "unsupported action"]
            case "/anki-hello": body = ["status": "connect", "port": 8765]
            case "/srs-check": body = ["ok": collectionOpen, "version": "4"]
            default: throw MiningError.message("Discovery attempted an unexpected request")
            }
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, try JSONSerialization.data(withJSONObject: body))
        }
        let client = AnkiClient(session: network)
        if collectionOpen {
            let catalog = try await client.catalog()
            #expect(catalog.isMeguri)
            #expect(catalog.appName == "Meguri")
        } else {
            let error = await #expect(throws: MiningError.self) {
                try await client.catalog()
            }
            #expect(error?.localizedDescription == "Meguri’s collection is unavailable. Open a collection and reconnect.")
        }
        let visited = paths.withLock { $0 }
        #expect(visited.count == 3)
        #expect(Array(visited.dropFirst()) == ["/anki-hello", "/srs-check"])
    }

    @Test(arguments: [true, false])
    func aMissingMeguriEndpointPreservesTheOriginalAnkiConnectError(connectionLost: Bool) async throws {
        let paths = Mutex<[String]>([])
        let network = session { request in
            let url = try #require(request.url)
            paths.withLock { $0.append(url.path) }
            let isGreeting = url.path == "/anki-hello"
            if isGreeting && connectionLost { throw URLError(.cannotConnectToHost) }
            let body = Data(#"{"result":null,"error":"unsupported action"}"#.utf8)
            return (HTTPURLResponse(url: url, statusCode: isGreeting ? 404 : 200, httpVersion: nil, headerFields: nil)!, body)
        }
        let error = await #expect(throws: MiningError.self) {
            try await AnkiClient(session: network).catalog()
        }
        #expect(error?.localizedDescription == "unsupported action")
        #expect(paths.withLock { Array($0.dropFirst()) } == ["/anki-hello"])
    }

    @Test(arguments: [true, false])
    func meguriExportsTextAndEmbeddedMediaAndSurfacesRejections(receivesCard: Bool) async throws {
        let requests = Mutex<[URLRequest]>([])
        let wordAudio = try AudioFixture.wave(amplitude: 0.02)
        let sentenceAudio = try AudioFixture.wave(amplitude: 0.6)
        let screenshot = Data([0xff, 0xd8, 0xff, 0xd9])
        let network = session { request in
            requests.withLock { $0.append(request) }
            let url = try #require(request.url)
            let body: [String: Any]
            let status: Int
            switch url.path {
            case "/anki-hello":
                body = ["status": "connect", "port": 8765]
                status = 200
            case "/receive":
                body = receivesCard ? ["success": true, "created": true, "id": 987] :
                    ["success": false, "error": "Choose a destination in Meguri."]
                status = receivesCard ? 200 : 400
            default: throw MiningError.message("Meguri export attempted an unexpected request")
            }
            return (HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!, try JSONSerialization.data(withJSONObject: body))
        }
        let client = AnkiClient(session: network)
        let explanation = WordExplanation(dictionaryForm: "Wort", definition: "word", sentenceTranslation: "A sentence.")
        if receivesCard {
            let id = try await client.sendToMeguri(word: "<Wort>", sentence: "Ein <Satz>.", explanation: explanation,
                                                   screenshot: screenshot, sentenceAudio: sentenceAudio, wordAudio: wordAudio)
            #expect(id == 987)
        } else {
            let error = await #expect(throws: MiningError.self) {
                try await client.sendToMeguri(word: "<Wort>", sentence: "Ein <Satz>.", explanation: explanation,
                                              screenshot: screenshot, sentenceAudio: sentenceAudio, wordAudio: wordAudio)
            }
            #expect(error?.localizedDescription == "Choose a destination in Meguri.")
        }
        let sent = requests.withLock { $0 }
        #expect(sent.map(\.httpMethod) == ["GET", "POST"])
        let request = try #require(sent.last)
        let body = try #require(JSONSerialization.jsonObject(with: request.httpBody!) as? [String: Any])
        #expect(body["targetWord"] as? String == "&lt;Wort&gt;")
        #expect(body["sentence"] as? String == "Ein &lt;Satz&gt;.")
        #expect(body["translation"] as? String == "A sentence.")
        #expect(body["definitions"] as? String == "word")
        let attachments = [
            ("wordAudio", "input", "audio/wav", try AudioNormalizer.normalizedWAV(wordAudio)),
            ("sentenceAudio", "input", "audio/wav", try AudioNormalizer.normalizedWAV(sentenceAudio)),
            ("images", "src", "image/jpeg", screenshot),
        ]
        for (field, key, mime, bytes) in attachments {
            let entries = try #require(body[field] as? [[String: String]])
            #expect(entries.count == 1)
            #expect(entries.first?[key] == "data:\(mime);base64,\(bytes.base64EncodedString())")
            #expect(entries.first?["id"]?.count == 64)
        }
    }

    @Test func meguriRejectsMissingContentBeforeContactingTheCollection() async throws {
        let network = session { _ in
            Issue.record("Incomplete cards must not be sent")
            throw URLError(.badServerResponse)
        }
        let audio = try AudioFixture.wave(amplitude: 0.1)
        let client = AnkiClient(session: network)
        for (term, text, image) in [("Wort", "Ein Wort.", Data()), (" ", "Ein Wort.", Data([1])), ("Wort", "\n", Data([1]))] {
            await #expect(throws: MiningError.self) {
                try await client.sendToMeguri(word: term, sentence: text,
                    explanation: .init(dictionaryForm: "Wort", definition: "word", sentenceTranslation: "A word."),
                    screenshot: image, sentenceAudio: audio, wordAudio: audio)
            }
        }
    }

    @Test(arguments: ["true", "0", "-1", "null", "1.5", "{}", "timeout", "lost", "rejection", "contradictory"])
    func unreadableMeguriReceiptWarnsBeforeRetrying(receipt: String) async throws {
        let writes = Mutex(0)
        let network = session { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            if request.url?.path == "/anki-hello" { return (response, Data(#"{"status":"connect","port":8765}"#.utf8)) }
            writes.withLock { $0 += 1 }
            if receipt == "timeout" { throw URLError(.timedOut) }
            if receipt == "lost" { throw URLError(.networkConnectionLost) }
            if receipt == "rejection" {
                let rejected = HTTPURLResponse(url: request.url!, statusCode: 400, httpVersion: nil, headerFields: nil)!
                return (rejected, Data(#"{"error":"Choose a destination.","id":"invalid"}"#.utf8))
            }
            if receipt == "contradictory" {
                return (response, Data(#"{"success":true,"created":true,"id":12,"error":"Choose a destination."}"#.utf8))
            }
            let body = receipt == "{}" ? receipt : #"{"success":true,"created":true,"id":\#(receipt)}"#
            return (response, Data(body.utf8))
        }
        let audio = try AudioFixture.wave(amplitude: 0.1)
        let error = await #expect(throws: MiningError.self) {
            try await AnkiClient(session: network).sendToMeguri(word: "Wort", sentence: "Ein Wort.",
                explanation: .init(dictionaryForm: "Wort", definition: "word", sentenceTranslation: "A word."),
                screenshot: Data([1]), sentenceAudio: audio, wordAudio: audio)
        }
        if receipt == "rejection" {
            #expect(error?.localizedDescription == "Choose a destination.")
        } else {
            #expect(error?.localizedDescription.contains("Check your collection") == true)
            if receipt == "contradictory" { #expect(error?.localizedDescription.contains("Choose a destination.") == true) }
        }
        #expect(writes.withLock { $0 } == 1)
    }

    @Test func mapsMigakuFieldsAndAudioVocabularyModeWithoutChangingTemplates() async throws {
        let captured = Mutex<[URLRequest]>([])
        let names = ["Sentence", "Translation", "Target Word", "Definitions", "Screenshot", "Sentence Audio", "Word Audio", "Is Vocabulary Card", "Is Audio Card"]
        let network = session { request in
            captured.withLock { $0.append(request) }
            let action = (try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any])["action"] as! String
            let result: Any
            switch action {
            case "getActiveProfile": result = "Fixture"
            case "deckNames": result = ["German::Mining"]
            case "modelFieldNames": result = names
            default: result = 123
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, try JSONSerialization.data(withJSONObject: ["result": result, "error": NSNull()]))
        }
        var configuration = AnkiNoteConfiguration(profileName: "Fixture", deckName: "German::Mining", noteTypeName: "Migaku German Custom", mapping: AnkiNoteConfiguration.suggestedMapping(fields: names))
        configuration.mapping[.vocabularyCard] = "Old field"
        configuration.mapping[.audioCard] = "Target Word"
        _ = try await AnkiClient(session: network).send(word: "<Wort>", sentence: "Ein <Satz>.", explanation: .init(dictionaryForm: "das Wort", definition: "word & term", sentenceTranslation: "A sentence."), screenshot: Data([1]), sentenceAudio: AudioFixture.wave(amplitude: 0.05), wordAudio: AudioFixture.wave(amplitude: 0.4), configuration: configuration)
        let requests = captured.withLock { $0 }
        let body = try JSONSerialization.jsonObject(with: requests.last!.httpBody!) as! [String: Any]
        let note = (body["params"] as! [String: Any])["note"] as! [String: Any]
        let fields = note["fields"] as! [String: String]
        #expect(note["modelName"] as? String == "Migaku German Custom")
        #expect(fields["Target Word"] == "&lt;Wort&gt;")
        #expect(fields["Definitions"]!.contains("das Wort"))
        #expect(fields["Definitions"]!.contains("word &amp; term"))
        #expect(fields["Sentence"] == "Ein &lt;Satz&gt;.")
        #expect(fields["Is Audio Card"] == "1")
        #expect(fields["Is Vocabulary Card"] == "1")
        #expect((note["options"] as! [String: Any])["allowDuplicate"] as? Bool == true)
        #expect((note["audio"] as! [[String: Any]])[0]["fields"] as? [String] == ["Word Audio"])
        #expect((note["audio"] as! [[String: Any]])[1]["fields"] as? [String] == ["Sentence Audio"])
        #expect((note["picture"] as! [[String: Any]])[0]["fields"] as? [String] == ["Screenshot"])
        let actions = try requests.map { (try JSONSerialization.jsonObject(with: $0.httpBody!) as! [String: Any])["action"] as! String }
        #expect(actions.allSatisfy { ["getActiveProfile", "deckNames", "modelFieldNames", "addNote"].contains($0) })
    }
}

@Test func keepsReplicateTokensInKeychainAndSupportsReplacementAndRemoval() throws {
    let store = ReplicateTokenStore(service: "io.antoine.vg-sentence-mining.tests.\(UUID().uuidString)")
    defer { try? store.delete() }
    #expect(try store.load() == nil)
    try store.save("fixture-token-one")
    #expect(try store.load() == "fixture-token-one")
    try store.save("fixture-token-two")
    #expect(try store.load() == "fixture-token-two")
    try store.delete()
    #expect(try store.load() == nil)
}
