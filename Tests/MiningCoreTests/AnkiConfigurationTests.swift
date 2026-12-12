import Foundation
import Testing
@testable import MiningCore

private let customMigakuFields = ["Sentence", "Translation", "Target Word", "Definitions", "Screenshot", "Sentence Audio", "Word Audio", "Images", "Example Sentences", "Is Vocabulary Card", "Is Audio Card"]

@Test func noteReceiptsBelongToOneTermAndDestinationEvenAfterSettingsChanges() {
    let target = AnkiNoteConfiguration(profileName: "A", deckName: "German", noteTypeName: "Basic", mapping: [.word: "Front"])
    let original = CardDestination.anki(target).receiptKey(for: "Haus")
    let receipts: [CardDestination.ReceiptKey: Int64] = [original: 42, .meguri(word: "Haus"): 77]
    #expect(receipts[CardDestination.meguri.receiptKey(for: "Haus")] == 77)
    #expect(receipts[CardDestination.anki(target).receiptKey(for: "Wort")] == nil)
    var edited = target
    edited.mapping[.word] = "Back"
    #expect(receipts[CardDestination.anki(edited).receiptKey(for: "Haus")] == 42)
    for key in [\AnkiNoteConfiguration.profileName, \.deckName, \.noteTypeName] {
        var changed = target
        changed[keyPath: key] = "Other"
        #expect(receipts[CardDestination.anki(changed).receiptKey(for: "Haus")] == nil)
    }
}

@Test(arguments: GameLanguage.allCases)
func suggestsExistingMiningDeckAndCustomMigakuType(language: GameLanguage) throws {
    let decks = ["Default", "\(language.name)::Mining"]
    let types = ["Basic", "Migaku \(language.name) Custom"]
    var configuration = AnkiNoteConfiguration.suggested(profile: "Fixture", language: language, decks: decks, noteTypes: types)
    configuration.mapping = AnkiNoteConfiguration.suggestedMapping(fields: customMigakuFields)
    #expect(configuration.deckName == decks[1])
    #expect(configuration.noteTypeName == "Migaku \(language.name) Custom")
    #expect(configuration.mapping[.word] == "Target Word")
    #expect(configuration.mapping[.dictionaryForm] == "Definitions")
    #expect(configuration.mapping[.definition] == "Definitions")
    #expect(configuration.mapping[.wordAudio] == "Word Audio")
    #expect(configuration.mapping[.sentenceAudio] == "Sentence Audio")
    #expect(configuration.mapping[.audioCard] == "Is Audio Card")
    try configuration.validate(fields: customMigakuFields)
}

@Test func storesAnkiTargetsSeparatelyByProfileAndLanguage() throws {
    var preferences = AnkiPreferences()
    let german = AnkiNoteConfiguration(profileName: "Primary", deckName: "German", noteTypeName: "German Custom", mapping: [.wordAudio: "Audio"])
    let spanish = AnkiNoteConfiguration(profileName: "Primary", deckName: "Spanish", noteTypeName: "Spanish Custom", mapping: [.wordAudio: "Sound"])
    let other = AnkiNoteConfiguration(profileName: "Other", deckName: "Default", noteTypeName: "Basic", mapping: [.wordAudio: "Front"])
    preferences.set(german, for: .german)
    preferences.set(spanish, for: .spanish)
    preferences.set(other, for: .german)
    let restored = try JSONDecoder().decode(AnkiPreferences.self, from: JSONEncoder().encode(preferences))
    #expect(restored.configuration(profile: "Primary", language: .german) == german)
    #expect(restored.configuration(profile: "Primary", language: .spanish) == spanish)
    #expect(restored.configuration(profile: "Other", language: .german) == other)
    #expect(restored.configuration(profile: "Other", language: .spanish) == nil)
}

@Test func rejectsMissingMediaMappingsAndDeletedFields() throws {
    var configuration = AnkiNoteConfiguration(profileName: "Fixture", deckName: "Default", noteTypeName: "Basic", mapping: [:])
    #expect(throws: MiningError.self) { try configuration.validate(fields: ["Front", "Back"]) }
    configuration.mapping = [.wordAudio: "Front"]
    #expect(throws: MiningError.self) { try configuration.validate(fields: ["Front", "Back"]) }
    configuration.mapping = AnkiNoteConfiguration.suggestedMapping(fields: ["Front", "Back"])
    try configuration.validate(fields: ["Front", "Back"])
    #expect(configuration.mapping[.wordAudio] == "Front")
    #expect(configuration.mapping[.sentenceAudio] == "Back")
    configuration.mapping[.definition] = "Deleted field"
    #expect(throws: MiningError.self) { try configuration.validate(fields: ["Front", "Back"]) }
}

@Test func ankiDestinationMustStillExistInTheCurrentCatalog() throws {
    let fields = ["Front", "Back"]
    let target = AnkiNoteConfiguration(profileName: "Fixture", deckName: "Default", noteTypeName: "Basic",
                                       mapping: AnkiNoteConfiguration.suggestedMapping(fields: fields))
    let current = AnkiCatalog(profileName: "Fixture", decks: ["Default"], noteTypes: ["Basic"])
    try current.validate(target, fields: fields)
    for catalog in [
        AnkiCatalog(profileName: "Other", decks: ["Default"], noteTypes: ["Basic"]),
        AnkiCatalog(profileName: "Fixture", decks: [], noteTypes: ["Basic"]),
        AnkiCatalog(profileName: "Fixture", decks: ["Default"], noteTypes: []),
        AnkiCatalog(profileName: nil, decks: [], noteTypes: [])
    ] {
        #expect(throws: MiningError.self) { try catalog.validate(target, fields: fields) }
    }
}

@Test func onlyMappedContentIsRequiredForAnkiWhileMeguriKeepsAllMedia() {
    var configuration = AnkiNoteConfiguration(profileName: "Fixture", deckName: "Default", noteTypeName: "Basic",
                                              mapping: [.wordAudio: "Front", .sentenceAudio: "Back", .screenshot: ""])
    let blank = WordExplanation(dictionaryForm: "Wort", definition: "  ", sentenceTranslation: "\n")
    let full = WordExplanation(dictionaryForm: "Wort", definition: "word", sentenceTranslation: "A word.")
    func ready(_ destination: CardDestination, _ explanation: WordExplanation, frame: Bool) -> Bool {
        destination.hasRequiredContent(sentence: "Ein Wort.", explanation: explanation, hasScreenshot: frame)
    }
    #expect(ready(.anki(configuration), blank, frame: false))
    for role in [AnkiFieldRole.definition, .sentenceTranslation, .screenshot] {
        configuration.mapping[role] = "Back"
        #expect(!ready(.anki(configuration), blank, frame: false))
        #expect(ready(.anki(configuration), full, frame: true))
        configuration.mapping[role] = nil
    }
    #expect(!ready(.meguri, blank, frame: true))
    #expect(!ready(.meguri, full, frame: false))
    #expect(ready(.meguri, full, frame: true))
}
