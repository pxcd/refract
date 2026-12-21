import Foundation

struct WorkerRuntime: Equatable, Identifiable {
    let id: String
    let directory: String
    let label: String
    let identity: String

    static let bundledID = "bundled"

    static func available(in resources: URL?) -> [Self] {
        guard let resources else { return [] }
        func manifest(_ name: String) -> String? {
            try? String(contentsOf: resources.appendingPathComponent(name), encoding: .utf8)
        }
        guard let identity = manifest("runtime-versions.txt"),
              let version = identity.split(separator: "\n")
                  .first(where: { $0.hasPrefix("mlx-gen==") })?.dropFirst("mlx-gen==".count),
              version.split(separator: ".", omittingEmptySubsequences: false).count == 3,
              version.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({ Int($0) != nil })
        else { return [] }
        var available = [Self(id: bundledID, directory: "runtime",
                              label: "MLX-Gen \(version) (Bundled)", identity: identity)]
        if version != "0.40.1", let rollback = manifest("runtime-0.40.1-versions.txt"),
           FileManager.default.isExecutableFile(atPath: resources.appendingPathComponent("runtime-0.40.1/bin/python3.12").path) {
            available.append(Self(id: "0.40.1", directory: "runtime-0.40.1",
                                  label: "MLX-Gen 0.40.1", identity: rollback))
        }
        return available
    }
}

@MainActor
final class WorkerClient: InferenceClient {
    private let resources: URL?
    let runtimes: [WorkerRuntime]
    private(set) var runtime: WorkerRuntime?
    init(resources: URL? = Bundle.main.resourceURL) {
        self.resources = resources
        runtimes = WorkerRuntime.available(in: resources)
        runtime = runtimes.first
    }
    var runtimeIdentity: String { runtime?.identity ?? "development" }

    func selectRuntime(_ id: String) {
        guard let selected = runtimes.first(where: { $0.id == id }), selected != runtime else { return }
        stop()
        runtime = selected
    }
    private var uniformSize: (Int,Int)?
    private(set) var measuredPeakBytes: UInt64?
    private(set) var processingSize: ModelImageSize?
    private var process: Process?
    private var input: FileHandle?
    private var exiting: Task<Void, Never>?
    private var session = UUID()
    private var route: [String] = []
    private var requestID: String?
    private var completion: CheckedContinuation<Void, Error>?
    private var onProgress: ((Double?, String) -> Void)?
    private var recentError = ""

    func render(_ request: InferenceRequest, progress: @escaping (Double?, String) -> Void) async throws {
        if request.operation == "video-upscale" && request.modelVariant == VideoOperation.upscale.variant {
            try await upscaleVideo(request, progress: progress)
            return
        }
        let videoScratch = request.operation.hasPrefix("video-")
            ? URL(fileURLWithPath: request.outputPath).deletingLastPathComponent() : nil
        let newRoute = [request.operation, request.modelID ?? "", request.modelPath, request.modelVariant,
                        request.configPath ?? "", videoScratch?.path ?? ""]
        if process?.isRunning != true || route != newRoute {
            stop()
            await exiting?.value
            try Task.checkCancellation()
            let usesKino = (request.operation == "video-restore" && request.modelVariant == BundledBasicVSR.variant)
                || (request.operation == "video-upscale" && request.modelVariant == BundledMetalFX.variant)
            try start(videoScratch: videoScratch, usesKino: usesKino)
            route = newRoute
            uniformSize = (request.width,request.height)
        } else if let size = uniformSize, size != (request.width,request.height) {
            // A process-lifetime peak cannot be attributed to a single size after mixing geometries.
            uniformSize = nil
        }
        measuredPeakBytes = nil
        processingSize = nil
        guard let input, completion == nil else { throw StudioError("Inference worker is busy or unavailable.") }
        var data = try JSONEncoder().encode(request)
        data.append(10)
        try Task.checkCancellation()
        try await withCheckedThrowingContinuation { continuation in
            requestID = request.id
            completion = continuation
            onProgress = progress
            do { try input.write(contentsOf: data) }
            catch { finish(.failure(error)) }
        }
    }

    static var relayExecutable: URL? {
        guard let executable = Bundle.main.resourceURL?.appendingPathComponent("RelayVSR/relayvsr-smoke"),
              FileManager.default.isExecutableFile(atPath: executable.path) else { return nil }
        return executable
    }

    private func upscaleVideo(_ request: InferenceRequest, progress: @escaping (Double?, String) -> Void) async throws {
        guard let executable = Self.relayExecutable, let source = request.inputPath else {
            throw StudioError("The verified RelayVSR helper is unavailable in this build.")
        }
        var validation = request
        validation.operation = "video-upscale-preflight"
        progress(nil, "Checking source video")
        try await render(validation, progress: progress)
        stop()
        await exiting?.value
        try Task.checkCancellation()
        progress(nil, "Upscaling temporal frames with RelayVSR")
        let helper = Process()
        configureOffline(helper, executable: executable, arguments: [
            "engine", source, request.outputPath, request.modelPath, "--scale", String(request.width), "--seed", String(request.seed)
        ])
        helper.environment = workerEnvironment(temporaryDirectory: URL(fileURLWithPath: request.outputPath).deletingLastPathComponent())
        let stdout = Pipe()
        helper.standardOutput = stdout
        helper.standardError = FileHandle.nullDevice
        let token = session
        onProgress = progress
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            helper.terminationHandler = { child in
                if child.terminationStatus == 0 { continuation.resume() }
                else { continuation.resume(throwing: StudioError("RelayVSR failed to finish the video.")) }
            }
            do {
                try helper.run()
                process = helper
                consume(stdout.fileHandleForReading, token: token, events: true, reportExit: false)
            } catch {
                continuation.resume(throwing: error)
            }
        }
        try Task.checkCancellation()
        validation.operation = "video-upscale-verify"
        progress(nil, "Verifying MP4 timing and audio")
        try await render(validation, progress: progress)
    }

    func stop() {
        session = UUID()
        let child = process
        process = nil
        try? input?.close()
        input = nil
        if let child, child.isRunning {
            child.terminate()
            // Wait for Metal contexts to leave the old process before starting a new one.
            // A stuck driver call may ignore Python's signal handler.
            if child.isRunning { kill(child.processIdentifier, SIGKILL) }
            exiting = Task.detached { child.waitUntilExit() }
        }
        finish(.failure(CancellationError()))
        route = []
    }

    func waitForExit() async { await exiting?.value }

    private func configureOffline(_ child: Process, executable: URL, arguments: [String]) {
        child.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
        child.arguments = [
            "-p", "(version 1) (allow default) (deny network*)",
            "/bin/sh", "-c", "ulimit -f 1048576 && exec \"$@\"", "refract-video", executable.path
        ] + arguments
    }

    private func workerEnvironment(temporaryDirectory: URL) -> [String: String] {
        [
            "HOME": FileManager.default.homeDirectoryForCurrentUser.path,
            "TMPDIR": temporaryDirectory.path,
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "LANG": "en_US.UTF-8",
            "HF_HUB_OFFLINE": "1",
            "HF_HUB_DISABLE_TELEMETRY": "1",
            "TRANSFORMERS_OFFLINE": "1",
            // MLX-Gen's health and memory probes spawn Python without the worker's -B flag.
            "PYTHONDONTWRITEBYTECODE": "1",
            "TOKENIZERS_PARALLELISM": "false"
        ]
    }

    private func start(videoScratch: URL?, usesKino: Bool) throws {
        guard let resources else { throw StudioError("The app resources are unavailable.") }
        let python = usesKino ? resources.appendingPathComponent("BasicVSR/bin/python3.15")
            : resources.appendingPathComponent(runtime?.directory ?? "runtime").appendingPathComponent("bin/python3.12")
        let script = resources.appendingPathComponent("Worker/worker.py")
        guard FileManager.default.isExecutableFile(atPath: python.path),
              FileManager.default.fileExists(atPath: script.path) else {
            throw StudioError("Open the packaged Refract.app to use its private inference runtime.")
        }
        let child = Process()
        let arguments = ["-I", "-B", "-u", script.path]
        if videoScratch != nil {
            configureOffline(child, executable: python, arguments: arguments)
        } else {
            child.executableURL = python
            child.arguments = arguments
        }
        child.environment = workerEnvironment(temporaryDirectory: videoScratch ?? FileManager.default.temporaryDirectory)
        let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        child.standardInput = stdin
        child.standardOutput = stdout
        child.standardError = stderr
        let token = UUID()
        session = token
        recentError = ""
        try child.run()
        process = child
        input = stdin.fileHandleForWriting
        consume(stderr.fileHandleForReading, token: token, events: false)
        consume(stdout.fileHandleForReading, token: token, events: true)
    }

    private func consume(_ handle: FileHandle, token: UUID, events: Bool, reportExit: Bool = true) {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            var pending = Data()
            while true {
                let bytes = handle.availableData
                if bytes.isEmpty { break }
                pending.append(bytes)
                while let newline = pending.firstIndex(of: 10) {
                    let line = Data(pending[..<newline])
                    pending.removeSubrange(...newline)
                    DispatchQueue.main.async { [weak self] in self?.receive(line, token: token, events: events) }
                }
                if pending.count > 1_048_576 { pending.removeAll() }
            }
            if events && reportExit {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.session == token else { return }
                    self.finish(.failure(StudioError(self.recentError.isEmpty ? "The inference worker exited unexpectedly." : self.recentError)))
                }
            }
        }
    }

    private struct Event: Decodable {
        let id: String?
        let type: String
        let message: String?
        let fraction: Double?
        let processingWidth: Int?
        let processingHeight: Int?
    }

    private func receive(_ data: Data, token: UUID, events: Bool) {
        guard session == token else { return }
        if !events {
            if let line = String(data: data.suffix(1200), encoding: .utf8), !line.isEmpty { recentError = line }
            return
        }
        guard let event = try? JSONDecoder().decode(Event.self, from: data), event.id == requestID else { return }
        switch event.type {
        case "progress": onProgress?(event.fraction, event.message ?? "Processing")
        case "done":
            if let w = event.processingWidth, let h = event.processingHeight {
                processingSize = ModelImageSize(width: w, height: h)
            }
            if uniformSize != nil, let process {
                var usage = rusage_info_v4()
                let status = withUnsafeMutablePointer(to: &usage) { pointer in
                    pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                        proc_pid_rusage(process.processIdentifier, RUSAGE_INFO_V4, $0)
                    }
                }
                if status == 0 { measuredPeakBytes = usage.ri_lifetime_max_phys_footprint }
            }
            finish(.success(()))
        case "error": finish(.failure(StudioError(event.message ?? "Inference failed.")))
        default: break
        }
    }

    private func finish(_ result: Result<Void, Error>) {
        let continuation = completion
        completion = nil
        requestID = nil
        onProgress = nil
        continuation?.resume(with: result)
    }
}
