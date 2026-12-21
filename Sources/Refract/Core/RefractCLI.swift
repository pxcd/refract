import Darwin
import Foundation

@MainActor
enum RefractCLI {
    private static let usage = """
    Usage: Refract --cli models [--catalog-dir DIR]
           Refract --cli enhance --model ID --output DIR [--scale N] [--softness N] [--] IMAGE_OR_FOLDER ...
           Refract --cli generate --model ID --output DIR --prompt TEXT [--width N] [--height N] [--count N] [--seed N] [--steps N]
           Refract --cli video --operation restore|restore-upscale|upscale [--model ID] --input VIDEO --output RESULT.mp4 [--scale 1|2|4]

    All commands accept --catalog-dir DIR to read a different Refract model index.
    Enhancement defaults to 1× and softness 0. Generation defaults to 832×1216, one output, and model-specific sampling.
    Video restoration defaults to BasicVSR++ 1×. Upscaling defaults to Apple MetalFX.
    Pass --model to override the model for restore or upscale. Restore-upscale accepts --model and --upscale-model.
    """

    static func run(_ arguments: [String]) async -> Int32 {
        if arguments == ["--help"] || arguments == ["help"] {
            print(usage)
            return 0
        }
        let options: Options
        do { options = try Options(arguments) }
        catch {
            report(error.localizedDescription + "\n" + usage)
            return 2
        }

        let task = Task { try await execute(options) }
        let signals = [SIGINT, SIGTERM].map { number in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { task.cancel() }
            source.resume()
            return source
        }
        defer { signals.forEach { $0.cancel() } }
        do { return try await task.value }
        catch is CancellationError {
            report("Refract job interrupted.")
            return 1
        } catch {
            report(error.localizedDescription)
            return 1
        }
    }

    private static func execute(_ options: Options) async throws -> Int32 {
        let fm = FileManager.default
        let catalogDirectory = options.values["--catalog-dir"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Refract")
        let models = ModelStore(directory: catalogDirectory)
        if let notice = models.notice { throw StudioError(notice) }
        if options.command == .models {
            try writeJSON(models.models.filter { $0.kind != .lora }.map(ModelInfo.init))
            return 0
        }

        if options.command == .video {
            return try await executeVideo(options, models: models)
        }
        let modelID = try options.required("--model")
        let kind: ModelKind = options.command == .enhance ? .enhancement : .generation
        guard let model = models.models.first(where: { $0.id == modelID && $0.kind == kind }) else {
            throw StudioError("Model '\(modelID)' is unavailable for \(options.command.rawValue). Use --cli models to list model IDs.")
        }
        let output = URL(fileURLWithPath: try options.required("--output"), isDirectory: true).standardizedFileURL
        let studio = StudioStore(models: models, worker: WorkerClient(), directory: nil, defaults: nil)
        defer { studio.shutdown() }
        studio.outputDirectory = output

        let id: UUID
        switch options.command {
        case .models, .video:
            return 0
        case .enhance:
            let scale: Double = try options.number("--scale") ?? 1
            let softness: Double = try options.number("--softness") ?? 0
            guard (1...4).contains(scale), (0...1).contains(softness) else {
                throw StudioError("Use a scale from 1 to 4 and softness from 0 to 1.")
            }
            studio.enhancement = EnhancementOptions(scale: scale, softness: softness)
            id = try await studio.queueEnhancement(options.inputs.map { URL(fileURLWithPath: $0) }, modelID: model.id)
        case .generate:
            guard let profile = GenerationProfile(rawValue: model.variant) else {
                throw StudioError("This generation model requires a supported runtime.")
            }
            var draft = GenerationOptions()
            profile.defaultSampling.apply(to: &draft)
            draft.prompt = try options.required("--prompt")
            draft.width = try options.number("--width") ?? draft.width
            draft.height = try options.number("--height") ?? draft.height
            draft.count = try options.number("--count") ?? draft.count
            draft.seed = try options.number("--seed")
            draft.steps = try options.number("--steps") ?? draft.steps
            id = try studio.queueGeneration(draft, modelID: model.id)
        }

        while let job = studio.jobs.first(where: { $0.id == id }) {
            try Task.checkCancellation()
            if job.status == .pending || job.status == .running {
                try await Task.sleep(for: .milliseconds(100))
                continue
            }
            try writeJSON(JobReport(job, enhancing: kind == .enhancement))
            guard job.status == .completed else {
                report(job.message)
                return 1
            }
            return 0
        }
        throw StudioError("Refract lost the queued job.")
    }

    private static func executeVideo(_ options: Options, models: ModelStore) async throws -> Int32 {
        guard let operation = VideoOperation(rawValue: try options.required("--operation")) else {
            throw StudioError("Use --operation restore, restore-upscale, or upscale.")
        }
        let input = URL(fileURLWithPath: try options.required("--input")).standardizedFileURL
        let output = URL(fileURLWithPath: try options.required("--output")).standardizedFileURL
        let scale: Int = try options.number("--scale") ?? operation.defaultScale
        let modelID = options.values["--model"] ?? (operation.restores ? BundledBasicVSR.id : BundledMetalFX.id)
        let studio = StudioStore(models: models, worker: WorkerClient(), directory: nil, defaults: nil)
        defer { studio.shutdown() }
        let id = try studio.queueVideo(input, output: output, operation: operation, modelID: modelID, scale: scale,
                                       upscalerID: options.values["--upscale-model"])
        var previous: VideoEvent?
        do {
            while let job = studio.jobs.first(where: { $0.id == id }) {
                let terminal = job.status != .pending && job.status != .running
                let event = VideoEvent(type: terminal ? "result" : "progress", jobID: id, status: job.status,
                                       progress: job.progress, message: job.message, elapsedSeconds: job.elapsed,
                                       output: job.videoOutput?.path)
                if event != previous { try writeJSON(event); previous = event }
                if terminal {
                    await studio.finishVideoCLI()
                    return job.status == .completed ? 0 : 1
                }
                try Task.checkCancellation()
                try await Task.sleep(for: .milliseconds(100))
            }
        } catch is CancellationError {
            studio.cancel(id)
            await studio.finishVideoCLI()
            if let job = studio.jobs.first(where: { $0.id == id }) {
                try writeJSON(VideoEvent(type: "result", jobID: id, status: job.status, progress: job.progress,
                                         message: job.message, elapsedSeconds: job.elapsed, output: job.videoOutput?.path))
            }
            return 130
        }
        throw StudioError("Refract lost the queued video job.")
    }

    private struct VideoEvent: Encodable, Equatable {
        let type: String
        let jobID: UUID
        let status: JobStatus
        let progress: Double?
        let message: String
        let elapsedSeconds: TimeInterval
        let output: String?
    }

    private struct ModelInfo: Encodable {
        let id: String
        let name: String
        let kind: ModelKind
        let variant: String

        init(_ model: StudioModel) {
            id = model.id
            name = model.name
            kind = model.kind
            variant = model.variant
        }
    }

    private struct JobReport: Encodable {
        struct Output: Encodable {
            let path: String
            let seed: Int
        }

        let jobID: UUID
        let status: JobStatus
        let elapsedSeconds: TimeInterval
        let outputs: [Output]

        init(_ job: StudioJob, enhancing: Bool) {
            jobID = job.id
            status = job.status
            elapsedSeconds = job.elapsed
            outputs = job.results.compactMap { result in
                let url = enhancing ? result.enhanced : result.original
                return url.map { Output(path: $0.path, seed: result.seed) }
            }
        }
    }

    private static func writeJSON(_ value: some Encodable) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(value)
        data.append(10)
        try FileHandle.standardOutput.write(contentsOf: data)
    }

    private static func report(_ message: String) {
        try? FileHandle.standardError.write(contentsOf: Data((message + "\n").utf8))
    }

    private enum Command: String {
        case models, enhance, generate, video

        var flags: Set<String> {
            switch self {
            case .models: return ["--catalog-dir"]
            case .enhance: return ["--catalog-dir", "--model", "--output", "--scale", "--softness"]
            case .generate: return ["--catalog-dir", "--model", "--output", "--prompt", "--width", "--height", "--count", "--seed", "--steps"]
            case .video: return ["--catalog-dir", "--model", "--input", "--output", "--operation", "--scale", "--upscale-model"]
            }
        }
    }

    private struct Options {
        let command: Command
        var values: [String: String] = [:]
        var inputs: [String] = []

        init(_ arguments: [String]) throws {
            var args = arguments.makeIterator()
            guard let name = args.next(), let command = Command(rawValue: name) else {
                throw StudioError("Choose models, enhance, generate, or video.")
            }
            self.command = command
            while let argument = args.next() {
                if argument == "--", command == .enhance {
                    while let input = args.next() { inputs.append(input) }
                    break
                }
                if command == .enhance, !argument.hasPrefix("--") {
                    inputs.append(argument)
                    continue
                }
                guard command.flags.contains(argument) else { throw StudioError("Unexpected argument '\(argument)'.") }
                guard values[argument] == nil else { throw StudioError("Pass \(argument) only once.") }
                guard let value = args.next(), !value.isEmpty, !command.flags.contains(value), value != "--" else {
                    throw StudioError("Pass a value for \(argument).")
                }
                values[argument] = value
            }
            if command != .models {
                _ = try required("--output")
            }
            if command == .enhance || command == .generate { _ = try required("--model") }
            if command == .enhance && inputs.isEmpty { throw StudioError("Pass at least one image or folder.") }
            if command == .generate { _ = try required("--prompt") }
            if command == .video {
                _ = try required("--input")
                guard let operation = VideoOperation(rawValue: try required("--operation")) else {
                    throw StudioError("Use --operation restore, restore-upscale, or upscale.")
                }
                if operation != .restoreUpscale && values["--upscale-model"] != nil {
                    throw StudioError("Use --upscale-model with restore-upscale.")
                }
                let scale: Int? = try number("--scale")
                if let scale, !operation.scales.contains(scale) {
                    throw StudioError("Use scale 1 for restore only or 2 or 4 for workflows with upscaling.")
                }
            }
        }

        func required(_ name: String) throws -> String {
            guard let value = values[name] else { throw StudioError("Pass \(name).") }
            return value
        }

        func number<Value: LosslessStringConvertible>(_ name: String) throws -> Value? {
            guard let text = values[name] else { return nil }
            guard let value = Value(text) else { throw StudioError("Pass a number for \(name).") }
            return value
        }
    }
}
