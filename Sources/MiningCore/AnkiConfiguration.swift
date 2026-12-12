import Foundation

public enum AnkiFieldRole: String, CaseIterable, Codable, Sendable {
    case word, dictionaryForm, definition, sentence, sentenceTranslation, screenshot, wordAudio, sentenceAudio, vocabularyCard, audioCard

    public var title: String {
        switch self {
        case .word: "Card term"
        case .dictionaryForm: "Dictionary form"
        case .definition: "English definition"
        case .sentence: "Original sentence"
        case .sentenceTranslation: "English sentence translation"
        case .screenshot: "Screenshot"
        case .wordAudio: "Generated word audio"
        case .sentenceAudio: "Original sentence audio"
        case .vocabularyCard: "Vocabulary card mode (1)"
        case .audioCard: "Audio card mode (1)"
        }
    }

    public var required: Bool { self == .wordAudio || self == .sentenceAudio }
    public var isAutomatic: Bool { self == .vocabularyCard || self == .audioCard }
    private var aliases: [String] {
        switch self {
        case .word: ["Target Word", "Word", "Expression"]
        case .dictionaryForm: ["Dictionary form", "Lemma", "Definitions", "Definition", "Meaning"]
        case .definition: ["Definitions", "Definition", "Meaning"]
        case .sentence: ["Sentence", "Original sentence", "Source sentence"]
        case .sentenceTranslation: ["Translation", "Sentence translation", "Sentence EN"]
        case .screenshot: ["Screenshot", "Image", "Picture", "Images"]
        case .wordAudio: ["Word Audio", "Sound word", "Pronunciation"]
        case .sentenceAudio: ["Sentence Audio", "Sound sentence"]
        case .vocabularyCard: ["Is Vocabulary Card"]
        case .audioCard: ["Is Audio Card"]
        }
    }

    func suggestedField(in fields: [String]) -> String? {
        func normalized(_ value: String) -> String { value.lowercased().filter { $0.isLetter || $0.isNumber } }
        for alias in aliases {
            if let field = fields.first(where: { normalized($0) == normalized(alias) }) { return field }
        }
        guard fields.contains("Front"), fields.contains("Back") else { return nil }
        if self == .wordAudio { return "Front" }
        return self == .vocabularyCard || self == .audioCard ? nil : "Back"
    }
}

public struct AnkiNoteConfiguration: Codable, Equatable, Sendable {
    public var profileName: String
    public var deckName: String
    public var noteTypeName: String
    public var mapping: [AnkiFieldRole: String]

    public init(profileName: String, deckName: String, noteTypeName: String, mapping: [AnkiFieldRole: String]) {
        self.profileName = profileName; self.deckName = deckName; self.noteTypeName = noteTypeName; self.mapping = mapping
    }

    public static func suggested(profile: String, language: GameLanguage, decks: [String], noteTypes: [String]) -> Self {
        let deck = decks.first { $0.localizedCaseInsensitiveContains(language.name) && $0.hasSuffix("::Mining") }
            ?? decks.first { $0.localizedCaseInsensitiveContains(language.name) }
            ?? (decks.contains("Default") ? "Default" : "")
        let noteType = ["Migaku \(language.name) Custom", "Migaku \(language.name)", "Basic"].first { noteTypes.contains($0) } ?? ""
        return Self(profileName: profile, deckName: deck, noteTypeName: noteType, mapping: [:])
    }

    public static func suggestedMapping(fields: [String]) -> [AnkiFieldRole: String] {
        Dictionary(uniqueKeysWithValues: AnkiFieldRole.allCases.compactMap { role in role.suggestedField(in: fields).map { (role, $0) } })
    }

    public func validate(fields: [String]) throws {
        guard !profileName.isEmpty, !deckName.isEmpty, !noteTypeName.isEmpty else { throw MiningError.message("Choose an Anki deck and note type.") }
        for role in AnkiFieldRole.allCases where role.required {
            guard let field = mapping[role], !field.isEmpty else { throw MiningError.message("Choose an Anki field for \(role.title.lowercased()).") }
        }
        for (role, field) in mapping where !role.isAutomatic && !field.isEmpty && !fields.contains(field) {
            throw MiningError.message("The Anki field “\(field)” is missing. Refresh Anki and check the mapping.")
        }
    }
}

public struct AnkiPreferences: Codable, Equatable, Sendable {
    private var profiles: [String: [String: AnkiNoteConfiguration]] = [:]
    public init() {}
    public func configuration(profile: String, language: GameLanguage) -> AnkiNoteConfiguration? { profiles[profile]?[language.rawValue] }
    public mutating func set(_ configuration: AnkiNoteConfiguration, for language: GameLanguage) {
        profiles[configuration.profileName, default: [:]][language.rawValue] = configuration
    }
}

public enum CardDestination: Sendable {
    case anki(AnkiNoteConfiguration)
    case meguri

    public enum ReceiptKey: Hashable, Sendable {
        case anki(word: String, profile: String, deck: String, noteType: String)
        case meguri(word: String)
    }

    /// Editing the field mapping does not create a new destination.
    public func receiptKey(for word: String) -> ReceiptKey {
        switch self {
        case .anki(let target):
            .anki(word: word, profile: target.profileName, deck: target.deckName, noteType: target.noteTypeName)
        case .meguri: .meguri(word: word)
        }
    }

    private func includes(_ role: AnkiFieldRole) -> Bool {
        switch self {
        case .anki(let target): target.mapping[role]?.isEmpty == false
        case .meguri: role != .dictionaryForm
        }
    }

    public var needsScreenshot: Bool { includes(.screenshot) }

    /// Word and sentence audio are mandatory for both destinations.
    public func hasRequiredContent(sentence: String, explanation: WordExplanation, hasScreenshot: Bool) -> Bool {
        func present(_ role: AnkiFieldRole, _ text: String) -> Bool {
            !includes(role) || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return (!needsScreenshot || hasScreenshot)
            && present(.sentence, sentence)
            && present(.dictionaryForm, explanation.dictionaryForm)
            && present(.definition, explanation.definition)
            && present(.sentenceTranslation, explanation.sentenceTranslation)
    }
}

public struct AnkiCatalog: Sendable {
    // Meguri's mining bridge serves the open collection without Anki profiles.
    public let profileName: String?
    public let decks: [String]
    public let noteTypes: [String]
    public var isMeguri: Bool { profileName == nil }
    public var appName: String { isMeguri ? "Meguri" : "Anki" }

    public func validate(_ target: AnkiNoteConfiguration, fields: [String]) throws {
        guard target.profileName == profileName else {
            throw MiningError.message("Anki changed profiles. Refresh to reconnect.")
        }
        guard decks.contains(target.deckName), noteTypes.contains(target.noteTypeName) else {
            throw MiningError.message("Choose an available Anki deck and note type.")
        }
        try target.validate(fields: fields)
    }
}
