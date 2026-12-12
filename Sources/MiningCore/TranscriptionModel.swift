import Foundation

public enum TranscriptionModel: String, CaseIterable, Codable, Sendable {
    case parakeetUltra = "parakeet-ultra"
    case cohereTranscribe2 = "cohere-transcribe-2.0"
    case whisperLargeV3 = "whisper-large-v3"
    case qwen3ASR = "qwen3-asr-1.7b"

    public var name: String {
        switch self {
        case .parakeetUltra: "Parakeet Ultra"
        case .cohereTranscribe2: "Cohere Transcribe 2"
        case .whisperLargeV3: "Whisper Large V3"
        case .qwen3ASR: "Qwen3-ASR 1.7B"
        }
    }

    public var detail: String {
        switch self {
        case .parakeetUltra: "Fastest in our German tests. Does not use glossary hints."
        case .cohereTranscribe2: "Word-level timings. Uses Handy’s cached model when available."
        case .whisperLargeV3: "Supports glossary hints. Uses more processing time than Ultra."
        case .qwen3ASR: "Experimental. Supports glossary hints; word timing and recognition during background audio can be less reliable."
        }
    }

    public var supportsGlossary: Bool { self == .whisperLargeV3 || self == .qwen3ASR }

    public var downloadDetail: String {
        switch self {
        case .parakeetUltra: "About 1 GB · Fast everyday capture"
        case .cohereTranscribe2: "About 2.4 GB · 10 supported capture languages"
        case .whisperLargeV3: "About 3.5 GB · All 20 languages and glossary hints"
        case .qwen3ASR: "About 6 GB · Includes the word alignment model"
        }
    }

    public func supports(_ language: GameLanguage) -> Bool {
        switch self {
        case .parakeetUltra: ![GameLanguage.indonesian, .turkish, .vietnamese].contains(language)
        case .cohereTranscribe2: [.dutch, .english, .french, .german, .greek, .italian, .polish, .portuguese, .spanish, .vietnamese].contains(language)
        case .whisperLargeV3: true
        // Qwen's forced aligner has narrower coverage than the recognizer.
        case .qwen3ASR: [GameLanguage.english, .french, .german, .italian, .portuguese, .russian, .spanish].contains(language)
        }
    }

    public static func fallback(for language: GameLanguage, installed: Set<Self>) -> Self {
        let preferred: Self = parakeetUltra.supports(language) ? .parakeetUltra : .whisperLargeV3
        if installed.contains(preferred) { return preferred }
        return allCases.first { installed.contains($0) && $0.supports(language) } ?? preferred
    }
}
