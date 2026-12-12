import CryptoKit
import Foundation

public struct AnkiClient: Sendable {
    private let endpoint = URL(string: "http://127.0.0.1:8765")!
    private let session: URLSession
    public init(session: URLSession = .shared) { self.session = session }

    public func decks() async throws -> [String] {
        guard let result = try await call("deckNames") as? [String] else { throw MiningError.message("Anki returned an unexpected deck list.") }
        return result
    }

    public func activeProfile() async throws -> String {
        guard let profile = try await call("getActiveProfile") as? String, !profile.isEmpty else { throw MiningError.message("Open an Anki profile, then refresh.") }
        return profile
    }

    public func fields(noteType: String) async throws -> [String] {
        guard let fields = try await call("modelFieldNames", parameters: ["modelName": noteType]) as? [String],
              !fields.isEmpty, fields.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }),
              Set(fields).count == fields.count else { throw MiningError.message("Anki returned an unexpected field list.") }
        return fields
    }

    public func catalog() async throws -> AnkiCatalog {
        let profile: String
        do {
            profile = try await activeProfile()
        } catch {
            guard error.localizedDescription == "unsupported action", try await isMeguri() else { throw error }
            let availability: MeguriAvailability = try await meguriRequest("srs-check")
            guard availability.ok else { throw MiningError.message("Meguri’s collection is unavailable. Open a collection and reconnect.") }
            return AnkiCatalog(profileName: nil, decks: [], noteTypes: [])
        }
        async let deckNames = decks()
        let types = try await call("modelNames") as? [String]
        let allDecks = try await deckNames
        guard let types, try await activeProfile() == profile else { throw MiningError.message("Anki changed profiles. Refresh to reconnect.") }
        return AnkiCatalog(profileName: profile, decks: allDecks, noteTypes: types)
    }

    public func send(word: String, sentence: String, explanation: WordExplanation, screenshot: Data?, sentenceAudio: Data, wordAudio: Data, configuration: AnkiNoteConfiguration) async throws -> Int64 {
        let fieldNames = try await fields(noteType: configuration.noteTypeName)
        try configuration.validate(fields: fieldNames)
        guard !word.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              CardDestination.anki(configuration).hasRequiredContent(sentence: sentence, explanation: explanation, hasScreenshot: screenshot?.isEmpty == false) else {
            throw MiningError.message("Complete the fields selected in your Anki export settings.")
        }
        guard try await decks().contains(configuration.deckName) else { throw MiningError.message("The selected Anki deck is missing. Refresh Anki in Settings.") }
        guard try await activeProfile() == configuration.profileName else { throw MiningError.message("Anki changed profiles. Refresh and select an export destination in Settings.") }
        let normalized = try await Self.normalize(wordAudio: wordAudio, sentenceAudio: sentenceAudio)
        try Task.checkCancellation()
        guard try await activeProfile() == configuration.profileName else { throw MiningError.message("Anki changed profiles. Refresh and select an export destination in Settings.") }
        let id = UUID().uuidString.lowercased()
        var values = Dictionary(uniqueKeysWithValues: fieldNames.map { ($0, "") })
        for role in AnkiFieldRole.allCases {
            guard let field = role.isAutomatic ? role.suggestedField(in: fieldNames) : configuration.mapping[role], !field.isEmpty else { continue }
            let content: String
            switch role {
            case .word:
                // Basic puts both roles on Back. Keep the formatted term only once.
                if configuration.mapping[.dictionaryForm] == field,
                   explanation.dictionaryForm.trimmingCharacters(in: .whitespacesAndNewlines) == word { continue }
                content = CardHTML.escape(word)
            case .dictionaryForm: content = "<b>\(CardHTML.escape(explanation.dictionaryForm))</b>"
            case .definition: content = CardHTML.escape(explanation.definition)
            case .sentence: content = CardHTML.escape(sentence)
            case .sentenceTranslation: content = CardHTML.escape(explanation.sentenceTranslation)
            case .vocabularyCard, .audioCard: content = "1"
            case .screenshot, .wordAudio, .sentenceAudio: continue
            }
            let separator = values[field]?.isEmpty == false ? "<br>" : ""
            values[field, default: ""] += separator + content
        }
        var pictures: [[String: Any]] = []
        if let field = configuration.mapping[.screenshot], !field.isEmpty, let screenshot {
            pictures.append(["filename": "vg-\(id).jpg", "data": screenshot.base64EncodedString(), "fields": [field]])
        }
        let audio: [[String: Any]] = [
            ["filename": "vg-word-\(id).wav", "data": normalized.word.base64EncodedString(), "fields": [configuration.mapping[.wordAudio]!]],
            ["filename": "vg-sentence-\(id).wav", "data": normalized.sentence.base64EncodedString(), "fields": [configuration.mapping[.sentenceAudio]!]],
        ]
        let note: [String: Any] = [
            "deckName": configuration.deckName, "modelName": configuration.noteTypeName, "fields": values,
            "options": ["allowDuplicate": configuration.mapping[.sentence] == fieldNames.first], "tags": ["vg-sentence-mining"],
            "picture": pictures, "audio": audio,
        ]
        guard let result = try await call("addNote", parameters: ["note": note]) as? NSNumber,
              CFGetTypeID(result) != CFBooleanGetTypeID(), let noteID = Int64(exactly: result), noteID > 0 else {
            throw Self.unconfirmed("Anki")
        }
        return noteID
    }

    public func sendToMeguri(word: String, sentence: String, explanation: WordExplanation,
                             screenshot: Data, sentenceAudio: Data, wordAudio: Data) async throws -> Int64 {
        guard !word.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              CardDestination.meguri.hasRequiredContent(sentence: sentence, explanation: explanation, hasScreenshot: !screenshot.isEmpty) else {
            throw MiningError.message("Complete the card text and choose a screenshot before sending to Meguri.")
        }
        let audio = try await Self.normalize(wordAudio: wordAudio, sentenceAudio: sentenceAudio)
        try Task.checkCancellation()
        guard try await isMeguri() else { throw Self.meguriUnavailable }
        func attachment(_ bytes: Data, mimeType: String, source: String) -> [String: String] {
            ["id": SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined(),
             source: "data:\(mimeType);base64,\(bytes.base64EncodedString())"]
        }
        let payload: [String: Any] = [
            "targetWord": CardHTML.escape(word),
            "sentence": CardHTML.escape(sentence),
            "translation": CardHTML.escape(explanation.sentenceTranslation),
            "definitions": CardHTML.escape(explanation.definition),
            "wordAudio": [attachment(audio.word, mimeType: "audio/wav", source: "input")],
            "sentenceAudio": [attachment(audio.sentence, mimeType: "audio/wav", source: "input")],
            "images": [attachment(screenshot, mimeType: "image/jpeg", source: "src")],
        ]
        let result: MeguriReceipt = try await meguriRequest("receive", payload: payload)
        guard result.success == true, result.created == true, let id = result.id, id > 0 else {
            throw Self.unconfirmed("Meguri")
        }
        return id
    }

    private static func normalize(wordAudio: Data, sentenceAudio: Data) async throws -> (word: Data, sentence: Data) {
        try await Task.detached(priority: .userInitiated) {
            (word: try AudioNormalizer.normalizedWAV(wordAudio), sentence: try AudioNormalizer.normalizedWAV(sentenceAudio))
        }.value
    }

    private struct MeguriHello: Decodable { let status: String; let port: Int }
    private struct MeguriAvailability: Decodable { let ok: Bool }
    private struct MeguriReceipt: Decodable {
        let success: Bool?
        let created: Bool?
        let id: Int64?
    }
    private struct ServiceFailure: Decodable { let error: String }

    private static let meguriUnavailable = MiningError.message("Couldn’t reach Meguri. Keep it open with AnkiConnect enabled in Settings → Integrations.")
    private static let ankiUnavailable = MiningError.message("Couldn’t reach the card export service on port 8765. In Meguri, turn on AnkiConnect in Settings → Integrations. In Anki, enable the AnkiConnect add-on.")

    private static func unconfirmed(_ app: String, message: String? = nil) -> MiningError {
        let detail = message ?? "\(app) did not confirm the export."
        return .message("\(detail) Check your collection before trying again.")
    }

    private static func connectionError(_ error: URLError, writingTo app: String?, unavailable: MiningError) -> Error {
        switch error.code {
        case .cannotConnectToHost, .cannotFindHost, .notConnectedToInternet: return unavailable
        case .timedOut, .networkConnectionLost:
            // A write can succeed before we lose the reply.
            return app.map { unconfirmed($0) } ?? unavailable
        default: return error
        }
    }

    private func isMeguri() async throws -> Bool {
        do {
            let (data, status) = try await meguriResponse("anki-hello")
            guard status == 200, let hello = try? JSONDecoder().decode(MeguriHello.self, from: data) else { return false }
            return hello.status == "connect" && hello.port == endpoint.port
        } catch let error as URLError where [.cannotConnectToHost, .cannotFindHost, .notConnectedToInternet, .timedOut, .networkConnectionLost].contains(error.code) {
            return false
        }
    }

    private func meguriRequest<T: Decodable>(_ path: String, payload: [String: Any]? = nil) async throws -> T {
        let data: Data
        let status: Int?
        do {
            (data, status) = try await meguriResponse(path, payload: payload)
        } catch let error as URLError {
            throw Self.connectionError(error, writingTo: path == "receive" ? "Meguri" : nil, unavailable: Self.meguriUnavailable)
        }
        let decoder = JSONDecoder()
        if let failure = try? decoder.decode(ServiceFailure.self, from: data) {
            let message = failure.error.trimmingCharacters(in: .whitespacesAndNewlines)
            if !message.isEmpty {
                if path == "receive", let receipt = try? decoder.decode(MeguriReceipt.self, from: data), receipt.created == true {
                    throw Self.unconfirmed("Meguri", message: message)
                }
                throw MiningError.message(message)
            }
        }
        guard status == 200, let result = try? decoder.decode(T.self, from: data) else {
            if path == "receive" { throw Self.unconfirmed("Meguri") }
            throw MiningError.message("Meguri’s mining bridge returned an unexpected response for /\(path).")
        }
        return result
    }

    private func meguriResponse(_ path: String, payload: [String: Any]? = nil) async throws -> (Data, Int?) {
        var request = URLRequest(url: endpoint.appendingPathComponent(path), cachePolicy: .reloadIgnoringLocalCacheData)
        request.timeoutInterval = payload == nil ? 5 : 30
        if let payload {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        }
        let (data, response) = try await session.data(for: request, delegate: LoopbackRequestDelegate())
        return (data, (response as? HTTPURLResponse)?.statusCode)
    }

    private func call(_ action: String, parameters: [String: Any] = [:]) async throws -> Any {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["action": action, "version": 6, "params": parameters])
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request, delegate: LoopbackRequestDelegate())
        } catch let error as URLError {
            throw Self.connectionError(error, writingTo: action == "addNote" ? "Anki" : nil, unavailable: Self.ankiUnavailable)
        }
        let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        if let message = (body?["error"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !message.isEmpty {
            if action == "addNote", let result = body?["result"] as? NSNumber, result.int64Value > 0 {
                throw Self.unconfirmed("Anki", message: message)
            }
            throw MiningError.message(message)
        }
        guard (response as? HTTPURLResponse)?.statusCode == 200, let body else {
            if action == "addNote" { throw Self.unconfirmed("Anki") }
            throw MiningError.message("The service on port 8765 returned an unexpected AnkiConnect response.")
        }
        return body["result"] ?? NSNull()
    }
}

private final class LoopbackRequestDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
