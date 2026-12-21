import Foundation

enum ExportFormat: String, Codable, CaseIterable, Identifiable {
    case png, jpeg, tiff
    var id: Self { self }
    var fileExtension: String { self == .jpeg ? "jpg" : rawValue }
}

struct LoRAChoice: Codable, Hashable, Identifiable {
    var modelID: String
    var scale: Double = 1
    var id: String { modelID }
}

struct GenerationOptions: Codable, Hashable {
    var prompt = ""
    var negativePrompt = ""
    var width = 832
    var height = 1216
    var steps = 35
    var guidance = 5.0
    var seed: Int?
    var count = 1
    var sampler = "DPM++ 2M"
    var scheduler = "Karras"
    var predictionType: String?
    var zeroTerminalSNR: Bool?
    var strength = 0.65
    var reference: URL?
    var preserveReferenceSize: Bool?
    var loras: [LoRAChoice] = []
    var autoEnhance = false
}

struct SamplingPreset: Codable, Equatable {
    let steps: Int
    let guidance: Double
    let sampler: String
    let scheduler: String
    let predictionType: String?
    let zeroTerminalSNR: Bool?

    init(_ options: GenerationOptions) {
        steps = options.steps
        guidance = options.guidance
        sampler = options.sampler
        scheduler = options.scheduler
        predictionType = options.predictionType
        zeroTerminalSNR = options.zeroTerminalSNR
    }

    func apply(to options: inout GenerationOptions) {
        options.steps = steps
        options.guidance = guidance
        options.sampler = sampler
        options.scheduler = scheduler
        options.predictionType = predictionType
        options.zeroTerminalSNR = zeroTerminalSNR
    }
}

struct EnhancementOptions: Codable, Hashable {
    var scale = 2.0
    var customLongEdge: Int?
    var softness = 0.0
}

struct PipelineWorkflow: Codable, Hashable, Identifiable {
    var id = UUID()
    var name: String
    var generationModelID: String
    var enhancementModelID: String
    var generation = GenerationOptions()
    var enhancement = EnhancementOptions()
}

enum JobStatus: String, Codable, CaseIterable {
    case pending, running, completed, failed, cancelled
}

struct StudioResult: Codable, Hashable, Identifiable {
    let id: UUID
    let original: URL
    var enhanced: URL?
    let seed: Int
    var index: Int = 0
    var createdAt: Date? = nil
}

struct GenerationHistoryEntry: Identifiable {
    let jobID: UUID
    let result: StudioResult
    let prompt: String
    let negativePrompt: String
    let modelName: String
    let modelVariant: String

    var id: UUID { result.id }
    var imageURL: URL { result.enhanced ?? result.original }

    func matches(_ terms: [String], date: Date?, calendar: Calendar = .current) -> Bool {
        guard !terms.isEmpty else { return true }
        var fields = [prompt, negativePrompt, modelName, modelVariant]
        if let date {
            var gregorian = Calendar(identifier: .gregorian)
            gregorian.timeZone = calendar.timeZone
            let parts = gregorian.dateComponents([.year, .month, .day], from: date)
            if let year = parts.year, let month = parts.month, let day = parts.day {
                fields.append(String(format: "%04d-%02d-%02d", year, month, day))
            }
            fields.append(date.formatted(date: .abbreviated, time: .omitted))
            fields.append(date.formatted(date: .numeric, time: .omitted))
            if calendar.isDateInToday(date) { fields.append("Today") }
            if calendar.isDateInYesterday(date) { fields.append("Yesterday") }
        }
        return terms.allSatisfy { term in fields.contains { $0.localizedStandardContains(term) } }
    }
}

/// Explicit export schema: job snapshots and worker requests contain machine-local paths.
struct SharedGenerationSettings: Encodable {
    let model: String
    let prompt: String
    let negativePrompt: String
    let seed: Int
    let width: Int
    let height: Int
    let sampling: SamplingPreset
    let loras: [LoRAChoice]
    let referenceStrength: Double?
    let enhancementModel: String?
    let enhancement: EnhancementOptions?

    init?(job: StudioJob, result: StudioResult, image: URL) {
        guard let generator = job.recipe.generator, job.results.contains(where: { $0.id == result.id }),
              image == result.original || image == result.enhanced else { return nil }
        let options = job.recipe.generation
        model = generator.id
        prompt = options.prompt
        negativePrompt = options.negativePrompt
        seed = result.seed
        width = options.width
        height = options.height
        sampling = SamplingPreset(options)
        loras = options.loras
        referenceStrength = job.recipe.reference == nil ? nil : options.strength
        enhancementModel = image == result.enhanced ? job.recipe.enhancer?.id : nil
        enhancement = enhancementModel == nil ? nil : job.recipe.enhancement
    }
}

struct InputImage: Codable {
    let url: URL
    let size: Int?
    let modified: Date?

    init(_ url: URL) throws {
        let resource = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey])
        guard resource.isRegularFile == true else { throw StudioError("Select an image file.") }
        self.url = url
        size = resource.fileSize
        modified = resource.contentModificationDate
    }

    func validate() throws {
        let current = try InputImage(url)
        if current.size != size || current.modified != modified {
            throw StudioError("The source changed after queueing: " + url.lastPathComponent)
        }
    }
}

struct JobRecipe: Codable {
    let generator: StudioModel?
    let enhancer: StudioModel?
    let loras: [StudioModel]
    let generation: GenerationOptions
    let enhancement: EnhancementOptions
    let reference: InputImage?
    let inputs: [InputImage]
    let seeds: [Int]
    let directory: URL
    let format: ExportFormat
    let jpegQuality: Double
    var awaitsRepairReview: Bool? = nil
    var approvedRepairJobID: UUID? = nil
    var video: VideoRecipe? = nil
}

enum VideoOperation: String, CaseIterable, Identifiable, Codable {
    case restore, upscale, restoreUpscale = "restore-upscale"
    var id: Self { self }
    var title: String {
        switch self {
        case .restore: "Restore"
        case .upscale: "Upscale"
        case .restoreUpscale: "Restore + Upscale"
        }
    }
    var restores: Bool { self != .upscale }
    var upscales: Bool { self != .restore }
    var variant: String { self == .upscale ? "relayvsr-bf16" : BundledBasicVSR.variant }
    func supportsModel(_ candidate: String) -> Bool {
        if self == .upscale { return candidate == variant || candidate == BundledMetalFX.variant }
        return candidate == variant || ["seedvr2-3b", "swiftvr"].contains(candidate)
    }
    var scales: [Int] { self == .restore ? [1] : [2, 4] }
    var defaultScale: Int {
        switch self {
        case .restore: 1
        case .restoreUpscale: 2
        case .upscale: 4
        }
    }
}

struct VideoRecipe: Codable {
    let operation: VideoOperation
    let model: StudioModel
    let source: InputImage
    let output: URL
    let scale: Int
    var upscaler: StudioModel? = nil
}

struct StudioJob: Codable, Identifiable {
    let id: UUID
    let title: String
    let recipe: JobRecipe
    var status = JobStatus.pending
    var message = "Queued"
    var progress: Double? = 0
    var elapsed: TimeInterval = 0
    var results: [StudioResult] = []
    var trashedResultIndices: Set<Int>?
    var hiddenFilmstripResults: Set<UUID>?
    var hiddenHistoryResults: Set<UUID>?
    var generationGroupID: UUID?
    var videoOutput: URL?

    var filmstripResults: [StudioResult] {
        results.filter { hiddenFilmstripResults?.contains($0.id) != true }
    }
}

struct StudioError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

struct InferenceRequest: Codable {
    var id = UUID().uuidString
    var operation: String
    var modelID: String?
    var modelPath: String
    var modelVariant: String
    var configPath: String?
    var inputPath: String?
    var outputPath: String
    var prompt: String
    var negativePrompt: String
    var width: Int
    var height: Int
    var steps: Int
    var guidance: Double
    var seed: Int
    var strength: Double
    var sampler: String
    var scheduler: String
    var predictionType: String?
    var zeroTerminalSNR: Bool?
    var loras: [AdapterWeight]
    var softness: Double
    var preserveReferenceSize: Bool? = nil
    var videoUpscaleScale: Int? = nil
    var videoAudioSource: String? = nil
}

struct AdapterWeight: Codable {
    var id: String?
    let path: String
    let scale: Double
}

@MainActor protocol InferenceClient: AnyObject {
    var runtimeIdentity: String { get }
    var measuredPeakBytes: UInt64? { get }
    var processingSize: ModelImageSize? { get }
    func render(_ request: InferenceRequest, progress: @escaping (Double?, String) -> Void) async throws
    func stop()
}

extension InferenceClient {
    var runtimeIdentity: String { "development" }
    var measuredPeakBytes: UInt64? { nil }
    var processingSize: ModelImageSize? { nil }
}

struct ModelMemorySample: Codable {
    let width: Int
    let height: Int
    let peak: UInt64
}

struct ModelImageSize: Codable {
    let width: Int
    let height: Int
}
