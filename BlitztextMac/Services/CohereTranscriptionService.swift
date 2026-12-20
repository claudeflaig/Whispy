import Foundation
import FluidAudio
import OSLog

private let cohereLogger = Logger(subsystem: "app.claudeflaig.whispy", category: "Cohere")

enum CohereTranscriptionError: LocalizedError {
    case modelMissing
    case noText

    var errorDescription: String? {
        switch self {
        case .modelMissing:
            return "Cohere Transcribe ist nicht installiert. Bitte in den Einstellungen installieren."
        case .noText:
            return "Kein Text erkannt."
        }
    }
}

/// Cohere Transcribe 2.0 Nano (Apache 2.0, 14 languages) on the Neural Engine through
/// FluidAudio's Core ML port. The model works on the complete recording after the user
/// stops speaking; it has no live preview.
actor CohereTranscriptionService {
    static let shared = CohereTranscriptionService()

    static let displayName = "Cohere Transcribe 2 Nano"
    static let modelPageURL = URL(string: "https://huggingface.co/CohereLabs/cohere-transcribe-2.0-nano")!

    private static let repo = Repo.cohereTranscribe2NanoCoreml

    private var models: CoherePipeline.LoadedModels?
    private var loadTask: Task<CoherePipeline.LoadedModels, Error>?
    private let pipeline = CoherePipeline()

    static var downloadRootURL: URL {
        AppSupportPaths.localModelsDirectoryURL.appendingPathComponent("cohere", isDirectory: true)
    }

    /// ModelHub stores the repo's `q8/` folder under `<root>/<repo.folderName>`.
    static var modelDirectoryURL: URL {
        downloadRootURL.appendingPathComponent(repo.folderName, isDirectory: true)
    }

    static var isModelInstalled: Bool {
        let fileManager = FileManager.default
        let directory = modelDirectoryURL
        let hasEncoder = ["cohere_encoder_v3.mlmodelc", "cohere_encoder_v2.mlmodelc", "cohere_encoder.mlmodelc"]
            .contains { fileManager.fileExists(atPath: directory.appendingPathComponent($0).path) }
        let hasDecoder = (try? fileManager.contentsOfDirectory(atPath: directory.path))?
            .contains { $0.hasPrefix("cohere_decoder_cache_external") && $0.hasSuffix(".mlmodelc") } ?? false
        let hasVocab = fileManager.fileExists(atPath: directory.appendingPathComponent("vocab.json").path)
        return hasEncoder && hasDecoder && hasVocab
    }

    func downloadAndInstall(progressHandler: @escaping @Sendable (Double) -> Void) async throws {
        if Self.isModelInstalled {
            progressHandler(1)
            return
        }
        try FileManager.default.createDirectory(at: Self.downloadRootURL, withIntermediateDirectories: true)
        try await ModelHub.download(Self.repo, to: Self.downloadRootURL) { progress in
            let fraction = progress.fractionCompleted
            progressHandler(fraction.isFinite ? min(max(fraction, 0), 1) : 0)
        }
        guard Self.isModelInstalled else {
            throw CohereTranscriptionError.modelMissing
        }
        progressHandler(1)
    }

    /// Loads (and on first use compiles for the Neural Engine) the encoder and decoder, so
    /// the first dictation does not pay for it.
    func prepare() async throws {
        _ = try await loadedModels()
    }

    func transcribe(audioURL: URL, language: String) async throws -> String {
        let samples = try AudioConverter().resampleAudioFile(audioURL)
        return try await transcribe(audioSamples: samples, language: language)
    }

    func transcribe(audioSamples: [Float], language: String) async throws -> String {
        guard !audioSamples.isEmpty else { throw CohereTranscriptionError.noText }
        let models = try await loadedModels()
        let start = Date()
        let result = try await pipeline.transcribeLong(
            audio: audioSamples,
            models: models,
            language: Self.cohereLanguage(for: language),
            transcriptMode: .clean
        )
        cohereLogger.info(
            "Transcribed \(Double(audioSamples.count) / 16_000, format: .fixed(precision: 1)) s in \(Int(Date().timeIntervalSince(start) * 1000)) ms, capped windows: \(result.cappedWindows)"
        )
        let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw CohereTranscriptionError.noText }
        return text
    }

    /// Whispy stores ISO codes such as "de"; an empty or unsupported code lets the model
    /// detect the language itself.
    static func cohereLanguage(for code: String) -> CohereAsrConfig.Language? {
        let normalized = code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let base = normalized.split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? normalized
        return CohereAsrConfig.Language(rawValue: base)
    }

    private func loadedModels() async throws -> CoherePipeline.LoadedModels {
        if let models { return models }
        if let loadTask { return try await loadTask.value }
        guard Self.isModelInstalled else { throw CohereTranscriptionError.modelMissing }

        let directory = Self.modelDirectoryURL
        let task = Task {
            try await CoherePipeline.loadModels(
                encoderDir: directory,
                decoderDir: directory,
                vocabDir: directory,
                model: .transcribe2Nano,
                wordTimestamps: false
            )
        }
        loadTask = task
        do {
            let start = Date()
            let loaded = try await task.value
            cohereLogger.info("Models loaded in \(Int(Date().timeIntervalSince(start) * 1000)) ms")
            models = loaded
            loadTask = nil
            return loaded
        } catch {
            loadTask = nil
            throw error
        }
    }
}
