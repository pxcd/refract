import XCTest
import ImageIO
import UniformTypeIdentifiers
@testable import Refract

private func writeImage(_ destination: URL, width: Int, height: Int) throws {
    let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
    context.setFillColor(CGColor(red: 0.42, green: 0.52, blue: 0.72, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(destination as CFURL, UTType.png.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(dest, context.makeImage()!, nil)
    XCTAssertTrue(CGImageDestinationFinalize(dest))
}

@MainActor private final class TestClient: InferenceClient {
    var requests: [InferenceRequest] = []
    var failAt: Int?
    var reportedFraction: Double? = 0.7
    var onRender: ((InferenceRequest) throws -> Void)?
    var onStop: (() -> Void)?
    func render(_ request: InferenceRequest, progress: @escaping (Double?, String) -> Void) async throws {
        requests.append(request)
        try onRender?(request)
        if failAt == requests.count { throw StudioError("Intentional test interruption") }
        try await Task.sleep(nanoseconds: 10_000_000)
        progress(reportedFraction, "Rendering")
        try writeImage(URL(fileURLWithPath: request.outputPath), width: request.width, height: request.height)
    }
    func stop() { onStop?() }
}

final class StudioTests: XCTestCase {
    @MainActor func testVideoDestinationLabelsTheOperationAndSkipsOccupiedNames() throws {
        let root = try temporary()
        let runtime = root.appendingPathComponent("BasicVSR")
        let python = runtime.appendingPathComponent("bin/python3.15")
        let fm = FileManager.default
        try fm.createDirectory(at: python.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: python)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: python.path)
        try Data().write(to: runtime.appendingPathComponent(BundledBasicVSR.checkpoint.path))
        let catalog = ModelStore(directory: root, resources: root)
        let studio = StudioStore(models: catalog, worker: TestClient(), directory: nil, defaults: isolatedDefaults())
        defer { studio.shutdown() }

        let source = root.appendingPathComponent("Match.mp4")
        let original = Data([1])
        try original.write(to: source)
        let existing = root.appendingPathComponent("Match-restore.mp4")
        try original.write(to: existing)
        try original.write(to: root.appendingPathComponent("Match-restore (1).mp4.json"))
        let pending = studio.availableVideoDestination(source, operation: .restore)
        XCTAssertEqual(pending.lastPathComponent, "Match-restore (2).mp4")
        _ = try studio.queueVideo(source, output: pending, operation: .restore, modelID: BundledBasicVSR.id, scale: 1)
        XCTAssertEqual(studio.availableVideoDestination(pending, operation: .restore).lastPathComponent,
                       "Match-restore (3).mp4")
        XCTAssertEqual(studio.availableVideoDestination(pending, operation: .upscale).lastPathComponent,
                       "Match-upscale.mp4")
        XCTAssertEqual(studio.availableVideoDestination(root.appendingPathComponent("My edit.mp4"),
                                                       operation: .restoreUpscale).lastPathComponent,
                       "My edit-restore-upscale.mp4")
        XCTAssertEqual(try Data(contentsOf: existing), original)
    }

    private func temporary() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func checkpoint(_ root: URL) throws -> URL {
        let url = root.appendingPathComponent("fixture.safetensors")
        let tensors: [(String,[Int])] = [
            ("model.diffusion_model.input_blocks.0.0.weight",[320,4,3,3]),
            ("model.diffusion_model.label_emb.0.0.weight",[1280,2816]),
            ("conditioner.embedders.0.test",[1]), ("conditioner.embedders.1.test",[1]), ("first_stage_model.test",[1])
        ]
        var index: [String:Any] = [:], bytes = 0
        for (key, shape) in tensors {
            let end = bytes + shape.reduce(2,*)
            index[key] = ["dtype":"F16","shape":shape,"data_offsets":[bytes,end]] as [String:Any]
            bytes = end
        }
        let header = try JSONSerialization.data(withJSONObject:index)
        var length = UInt64(header.count).littleEndian
        var data = withUnsafeBytes(of:&length) { Data($0) }
        data.append(header)
        data.append(Data(count:bytes))
        try data.write(to:url)
        return url
    }

    @MainActor func testWorkflowSaveAndReopen() async throws {
        let root = try temporary(), models = ModelStore(directory: root)
        let defaults = isolatedDefaults()
        let store = StudioStore(models: models, worker: TestClient(), directory: root, defaults: defaults)
        XCTAssertTrue(store.workflows.isEmpty)
        XCTAssertNil(store.notice)

        var workflow = PipelineWorkflow(name: "  Poster  ", generationModelID: "gen-model", enhancementModelID: "enh-model")
        workflow.generation.prompt = "A poster"
        workflow.generation.width = 128
        workflow.generation.height = 128
        workflow.enhancement.scale = 3.0
        try store.saveWorkflow(workflow)
        XCTAssertEqual(store.workflows.count, 1)
        XCTAssertEqual(store.workflows.first?.name, "Poster")
        let id = try XCTUnwrap(store.workflows.first?.id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("workflows.json").path))

        var renamed = workflow
        renamed.id = id
        renamed.name = "Poster v2"
        renamed.generation.prompt = "A revised poster"
        renamed.enhancement.softness = 0.25
        try store.saveWorkflow(renamed)
        XCTAssertEqual(store.workflows.count, 1)
        XCTAssertEqual(store.workflows.first?.id, id)
        XCTAssertEqual(store.workflows.first?.name, "Poster v2")
        XCTAssertEqual(store.workflows.first?.generation.prompt, "A revised poster")
        XCTAssertEqual(store.workflows.first?.enhancement.scale, 3.0)
        XCTAssertEqual(store.workflows.first?.enhancement.softness, 0.25)

        let reopened = StudioStore(models: models, worker: TestClient(), directory: root, defaults: defaults)
        XCTAssertEqual(reopened.workflows.count, 1)
        XCTAssertEqual(reopened.workflows.first?.id, id)
        XCTAssertEqual(reopened.workflows.first?.name, "Poster v2")
        XCTAssertEqual(reopened.workflows.first?.generationModelID, "gen-model")
        XCTAssertEqual(reopened.workflows.first?.enhancementModelID, "enh-model")
        XCTAssertEqual(reopened.workflows.first?.generation.prompt, "A revised poster")
        XCTAssertEqual(reopened.workflows.first?.generation.width, 128)
        XCTAssertEqual(reopened.workflows.first?.enhancement.scale, 3.0)
        XCTAssertEqual(reopened.workflows.first?.enhancement.softness, 0.25)
        XCTAssertNil(reopened.notice)
    }

    @MainActor private func workflowFixture(profile: GenerationProfile = .sdxl) throws -> (URL, StudioStore, TestClient, PipelineWorkflow) {
        struct Index: Encodable {
            let models: [StudioModel]
            let modelDirectory: URL
            let dismissedPaths: Set<String> = []
        }
        let root = try temporary()
        let models = [
            StudioModel(id: "generation-fixture", name: "Fixture generator", kind: .generation, path: root.path,
                        variant: profile.rawValue, configPath: nil, precision: "", license: "", bytes: 0, managed: false),
            StudioModel(id: "enhancement-fixture", name: "Fixture enhancer", kind: .enhancement, path: root.path,
                        variant: "seedvr2-3b", configPath: nil, precision: "", license: "", bytes: 0, managed: false),
        ]
        try JSONEncoder().encode(Index(models: models, modelDirectory: root))
            .write(to: root.appendingPathComponent("model-index.json"))
        let client = TestClient()
        let studio = workflowStore(root, client: client)
        var workflow = PipelineWorkflow(name: "Fixture", generationModelID: models[0].id, enhancementModelID: models[1].id)
        workflow.generation.prompt = "Fixture prompt"
        workflow.generation.negativePrompt = "Fixture negative"
        workflow.generation.width = 64
        workflow.generation.height = 64
        workflow.generation.seed = 28
        workflow.generation.predictionType = "epsilon"
        workflow.generation.zeroTerminalSNR = false
        workflow.enhancement.scale = 2
        workflow.enhancement.softness = 0.25
        return (root, studio, client, workflow)
    }

    @MainActor private func workflowStore(_ root: URL, client: TestClient) -> StudioStore {
        // Substitute model resolution and snapshots while running the real queue,
        // image publication, settings validation and stage handoff.
        let studio = StudioStore(models: ModelStore(directory: root), worker: client, directory: root,
                                 defaults: isolatedDefaults(), resolveModel: { $0 }, snapshotModel: { _, directory in directory })
        studio.outputDirectory = root.appendingPathComponent("outputs")
        return studio
    }

    @MainActor func testWorkflowRunsGeneratedImageThroughEnhancement() async throws {
        let (root, original, client, draft) = try workflowFixture()
        try original.saveWorkflow(draft)
        let studio = workflowStore(root, client: client)
        let reopened = try XCTUnwrap(studio.workflows.first)
        XCTAssertEqual(reopened, draft)
        let id = try XCTUnwrap(studio.runWorkflow(reopened))
        XCTAssertEqual(studio.jobs.map(\.id), [id])
        try await wait(studio)

        let finished = try XCTUnwrap(studio.jobs.first)
        XCTAssertEqual(finished.status, .completed, finished.message)
        XCTAssertEqual(client.requests.map(\.operation), ["generate", "enhance"])
        XCTAssertEqual(client.requests.map(\.seed), [28, 28])
        XCTAssertEqual(client.requests.first?.negativePrompt, "Fixture negative")
        let result = try XCTUnwrap(finished.results.first)
        XCTAssertEqual(client.requests.last?.inputPath, result.original.path)
        XCTAssertEqual(client.requests.last?.width, 128)
        XCTAssertEqual(client.requests.last?.height, 128)
        XCTAssertEqual(client.requests.last?.softness, 0.25)
        XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(result.enhanced).path))
    }

    @MainActor func testWorkflowDoesNotEnhanceAfterGenerationFailure() async throws {
        let (_, studio, client, workflow) = try workflowFixture()
        client.failAt = 1
        let id = try XCTUnwrap(studio.runWorkflow(workflow))
        try await wait(studio)
        XCTAssertEqual(studio.jobs.first?.id, id)
        XCTAssertEqual(studio.jobs.first?.status, .failed)
        XCTAssertEqual(client.requests.map(\.operation), ["generate"])
    }

    @MainActor func testQwenRepairRequiresApprovalBeforeSeedVR2() async throws {
        let (root, studio, client, workflow) = try workflowFixture(profile: .qwenEdit)
        let source = root.appendingPathComponent("source.png")
        try writeImage(source, width: 128, height: 96)
        let repairID = try XCTUnwrap(studio.queueRepair(source: source, prompt: "Repair the glare.",
                                                        modelID: workflow.generationModelID))
        XCTAssertNil(studio.upscaleReviewedRepair(jobID: repairID, modelID: workflow.enhancementModelID, scale: 2))
        try await wait(studio)
        XCTAssertEqual(studio.jobs.count, 1)
        let repair = try XCTUnwrap(studio.jobs.first)
        XCTAssertEqual(repair.status, .completed)
        XCTAssertEqual(repair.recipe.reference?.url, source)
        XCTAssertEqual(client.requests.map(\.modelVariant), [GenerationProfile.qwenEdit.rawValue])
        XCTAssertEqual(client.requests.first?.steps, 20)
        let repairedImage = try XCTUnwrap(repair.results.first?.original)
        XCTAssertNotNil(studio.upscaleReviewedRepair(jobID: repairID, modelID: workflow.enhancementModelID, scale: 2))
        try await wait(studio)
        XCTAssertEqual(client.requests.map(\.operation), ["generate", "enhance"])
        XCTAssertEqual(client.requests.last?.inputPath, repairedImage.path)
    }

    @MainActor func testStandaloneEnhancementFailureShowsNotice() async throws {
        let (root, studio, client, _) = try workflowFixture()
        let input = root.appendingPathComponent("source.png")
        try writeImage(input, width: 64, height: 64)
        client.failAt = 1
        studio.enhance([input])
        let deadline = Date().addingTimeInterval(5)
        while studio.jobs.isEmpty, Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        try await wait(studio)
        XCTAssertEqual(studio.jobs.first?.status, .failed)
        XCTAssertEqual(studio.notice, "Intentional test interruption")
    }

    @MainActor func testWorkflowDoesNotEnhanceAfterGenerationCancellation() async throws {
        let (_, studio, client, workflow) = try workflowFixture()
        let drained = expectation(description: "Cancelled worker stopped")
        client.onStop = { [weak client] in
            client?.onStop = nil
            drained.fulfill()
        }
        let id = try XCTUnwrap(studio.runWorkflow(workflow))
        client.onRender = { [weak studio] _ in studio?.cancel(id) }
        await fulfillment(of: [drained], timeout: 5)
        try await wait(studio)
        XCTAssertEqual(studio.jobs.first?.status, .cancelled)
        XCTAssertEqual(client.requests.map(\.operation), ["generate"])
    }

    func testMLXProfilesApplyOnlySupportedGenerationSettings() {
        let reference = URL(fileURLWithPath: "/unused/reference.png")
        var draft = GenerationOptions()
        draft.reference = reference
        draft.preserveReferenceSize = true
        draft.loras = [LoRAChoice(modelID: "sdxl-adapter")]
        draft.negativePrompt = "text and watermark"
        draft.predictionType = "epsilon"
        draft.zeroTerminalSNR = true
        draft.autoEnhance = true

        for profile in [GenerationProfile.krea, .qwen, .zImageTurbo] {
            var queued = draft
            profile.defaultSampling.apply(to: &queued)
            profile.configure(&queued)
            XCTAssertNil(queued.reference)
            XCTAssertNil(queued.preserveReferenceSize)
            XCTAssertTrue(queued.loras.isEmpty)
            XCTAssertNil(queued.predictionType)
            XCTAssertNil(queued.zeroTerminalSNR)
            XCTAssertEqual(queued.sampler, "Native")
            XCTAssertTrue(queued.autoEnhance)
            XCTAssertEqual(profile.dimensionMultiple, 16)
            XCTAssertEqual(queued.negativePrompt, profile == .qwen ? draft.negativePrompt : "")
            if profile == .zImageTurbo { XCTAssertEqual(queued.guidance, 0) }
        }
        var sdxl = draft
        GenerationProfile.sdxl.configure(&sdxl)
        XCTAssertEqual(sdxl, draft)
    }

    @MainActor func testUseSettingsFromAnIndividualGeneratedImage() async throws {
        let root = try temporary()
        let models = ModelStore(directory: root)
        let source = try checkpoint(root)
        let generator = try await models.importModel(at: source)
        let alternateURL = root.appendingPathComponent("alternate.safetensors")
        var alternateData = try Data(contentsOf: source)
        alternateData[alternateData.index(before: alternateData.endIndex)] = 1
        try alternateData.write(to: alternateURL)
        let alternate = try await models.importModel(at: alternateURL)

        let adapterURL = root.appendingPathComponent("test-adapter.safetensors")
        let header = Data(#"{"lora_unet_x.lora_down.weight":{"dtype":"F16","shape":[1,1],"data_offsets":[0,2]},"lora_unet_x.lora_up.weight":{"dtype":"F16","shape":[1,1],"data_offsets":[2,4]}}"#.utf8)
        var headerSize = UInt64(header.count).littleEndian
        let adapterData = withUnsafeBytes(of: &headerSize) { Data($0) } + header + Data(count: 4)
        try adapterData.write(to: adapterURL)
        let adapter = try await models.importModel(at: adapterURL)
        let choice = LoRAChoice(modelID: adapter.id, scale: 0.65)

        let defaults = isolatedDefaults()
        let store = StudioStore(models: models, worker: TestClient(), directory: root, defaults: defaults)
        store.outputDirectory = root.appendingPathComponent("images")
        store.activeGenerationID = generator.id
        store.generation.prompt = "An enamel teapot"
        store.generation.negativePrompt = "Lettering"
        store.generation.seed = 91
        store.generation.loras = [choice]
        store.generation.count = 2
        store.generation.width = 64
        store.generation.height = 64
        store.generate()
        try await wait(store)
        let job = try XCTUnwrap(store.jobs.first)
        let second = try XCTUnwrap(job.results.last)
        XCTAssertEqual(job.results.count, 2)
        try FileManager.default.removeItem(at: second.original.appendingPathExtension("json"))

        let client = TestClient()
        let reopened = StudioStore(models: models, worker: client, directory: root, defaults: defaults)
        reopened.activeGenerationID = alternate.id
        reopened.generation.prompt = "A newer draft"
        reopened.generation.width = 768
        try reopened.useGenerationSettings(from: second.id, in: job.id)
        XCTAssertEqual(reopened.activeGenerationID, generator.id)
        XCTAssertEqual(reopened.generation.prompt, "An enamel teapot")
        XCTAssertEqual(reopened.generation.negativePrompt, "Lettering")
        XCTAssertEqual(reopened.generation.seed, 92)
        XCTAssertEqual(reopened.generation.loras, [choice])
        XCTAssertEqual(reopened.generation.width, 768)
        XCTAssertEqual(reopened.jobs.count, 1)
        XCTAssertTrue(client.requests.isEmpty)

        try models.unlink(adapter)
        reopened.activeGenerationID = alternate.id
        reopened.generation.prompt = "Keep this draft"
        let draft = reopened.generation
        XCTAssertThrowsError(try reopened.useGenerationSettings(from: second.id, in: job.id)) { error in
            XCTAssertTrue(error.localizedDescription.contains(adapter.name))
        }
        XCTAssertEqual(reopened.activeGenerationID, alternate.id)
        XCTAssertEqual(reopened.generation, draft)
    }

    @MainActor func testSnapshotPartialFailureRetryAndPreserveSource() async throws {
        let root = try temporary(), models = ModelStore(directory:root), client = TestClient()
        let source = try checkpoint(root)
        let checkpoint = try await models.importModel(at: source)
        XCTAssertEqual(checkpoint.kind, .generation)
        XCTAssertEqual(checkpoint.path, source.path)
        XCTAssertFalse(checkpoint.managed)
        let defaults = isolatedDefaults()
        let studio = StudioStore(models: models, worker: client, directory: root, defaults: defaults)
        studio.outputDirectory = root.appendingPathComponent("outputs")
        studio.generation.prompt = "First recipe"
        studio.generation.count = 3
        studio.generation.seed = 57
        studio.generation.width = 64
        studio.generation.height = 64
        client.failAt = 2
        studio.generate()
        studio.generation.prompt = "Another recipe"
        try await wait(studio)
        let failed = try XCTUnwrap(studio.jobs.first)
        XCTAssertEqual(failed.status,.failed)
        XCTAssertEqual(failed.results.count,1)
        let firstFile = try Data(contentsOf: failed.results[0].original)
        studio.retry(failed.id)
        try await wait(studio)
        let final = try XCTUnwrap(studio.jobs.first)
        XCTAssertEqual(final.status,.completed, final.message)
        XCTAssertEqual(final.results.count,3)
        XCTAssertEqual(client.requests.map(\.seed),[57,58,58,59])
        XCTAssertTrue(client.requests.allSatisfy { $0.prompt == "First recipe" })
        XCTAssertEqual(try Data(contentsOf: final.results[0].original),firstFile)
        XCTAssertTrue(final.results.allSatisfy { FileManager.default.fileExists(atPath:$0.original.appendingPathExtension("json").path) })
        let restored = StudioStore(models:models,worker:TestClient(),directory:root,defaults:defaults)
        XCTAssertEqual(restored.jobs.first?.results.count,3)
    }

    @MainActor func testRetryAfterQueueCheckpointWasInterrupted() async throws {
        let root = try temporary(), models = ModelStore(directory:root)
        try await models.importModel(at:checkpoint(root),kind:.generation)
        let defaults = isolatedDefaults()
        let first = StudioStore(models:models,worker:TestClient(),directory:root,defaults:defaults)
        first.outputDirectory = root.appendingPathComponent("images")
        first.generation.prompt = "Recover this image"
        first.generation.width = 64
        first.generation.height = 64
        first.generate()
        try await wait(first)
        let queue = root.appendingPathComponent("jobs.json")
        var journal = try JSONDecoder().decode([StudioJob].self,from:Data(contentsOf:queue))
        let published = try XCTUnwrap(journal.first?.results.first?.original)
        journal[0].status = .running
        journal[0].results = []
        try JSONEncoder().encode(journal).write(to:queue,options:.atomic)
        let client = TestClient()
        let restored = StudioStore(models:models,worker:client,directory:root,defaults:defaults)
        XCTAssertEqual(restored.jobs.first?.status,.failed)
        restored.retry(journal[0].id)
        try await wait(restored)
        XCTAssertTrue(client.requests.isEmpty)
        XCTAssertEqual(restored.jobs.first?.results.first?.original,published)
        // A process may also exit after publishing just the companion receipt.
        try FileManager.default.removeItem(at:published)
        try JSONEncoder().encode(journal).write(to:queue,options:.atomic)
        let secondClient = TestClient()
        let second = StudioStore(models:models,worker:secondClient,directory:root,defaults:defaults)
        second.retry(journal[0].id)
        try await wait(second)
        XCTAssertEqual(second.jobs.first?.status,.completed)
        XCTAssertEqual(secondClient.requests.count,1)
    }

    @MainActor func testTrashGeneratedResultRollsBackAndStaysTrashedOnRetry() async throws {
        let root = try temporary(), models = ModelStore(directory: root)
        try await models.importModel(at: checkpoint(root))
        let client = TestClient()
        client.failAt = 2
        let defaults = isolatedDefaults()
        let store = StudioStore(models: models, worker: client, directory: root, defaults: defaults)
        store.outputDirectory = root.appendingPathComponent("images")
        store.generation.prompt = "Trash the first image"
        store.generation.width = 64
        store.generation.height = 64
        store.generation.seed = 51
        store.generation.count = 2
        store.generate()
        try await wait(store)
        let job = try XCTUnwrap(store.jobs.first)
        let discarded = try XCTUnwrap(job.results.first)
        let originalReceipt = discarded.original.appendingPathExtension("json")
        XCTAssertThrowsError(try store.trashGeneratedResult(discarded.id) { _ in throw StudioError("Trash unavailable") })
        XCTAssertTrue(FileManager.default.fileExists(atPath: discarded.original.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: originalReceipt.path))
        XCTAssertEqual(store.jobs.first?.results.count, 1)
        let trash = root.appendingPathComponent("test-trash")
        try store.trashGeneratedResult(discarded.id) { try FileManager.default.moveItem(at: $0, to: trash) }
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: trash.path)),
                       [discarded.original.lastPathComponent, originalReceipt.lastPathComponent])
        let retryClient = TestClient()
        let reopened = StudioStore(models: models, worker: retryClient, directory: root, defaults: defaults)
        reopened.retry(job.id)
        try await wait(reopened)
        XCTAssertEqual(retryClient.requests.map(\.seed), [52])
        XCTAssertEqual(reopened.jobs.first?.results.map(\.seed), [52])
        XCTAssertFalse(FileManager.default.fileExists(atPath: discarded.original.path))
    }

    @MainActor func testRenderHistorySurvivesFilmstripClearAndCanBeCleared() async throws {
        let root = try temporary(), models = ModelStore(directory: root)
        let model = try await models.importModel(at: checkpoint(root))
        let defaults = isolatedDefaults()
        let store = StudioStore(models: models, worker: TestClient(), directory: root, defaults: defaults)
        store.outputDirectory = root.appendingPathComponent("images")
        store.generation.prompt = "Keep the source image"
        store.generation.width = 64
        store.generation.height = 64
        store.generate()
        try await wait(store)
        let first = try XCTUnwrap(store.jobs.first?.results.first)
        let recordedDate = try XCTUnwrap(first.createdAt)
        XCTAssertTrue(Calendar.current.isDateInToday(recordedDate))
        let bytes = try Data(contentsOf: first.original)
        store.clearFilmstrip(generated: true)
        XCTAssertTrue(try XCTUnwrap(store.jobs.first).filmstripResults.isEmpty)
        XCTAssertNil(store.selectedResult)

        let client = TestClient()
        let reopened = StudioStore(models: models, worker: client, directory: root, defaults: defaults)
        XCTAssertTrue(try XCTUnwrap(reopened.jobs.first).filmstripResults.isEmpty)
        let entry = try XCTUnwrap(reopened.generationHistory.first)
        XCTAssertEqual(entry.id, first.id)
        let date = try XCTUnwrap(Calendar.current.date(from: DateComponents(year: 2026, month: 11, day: 27)))
        XCTAssertTrue(entry.matches(["source", model.name, "2026-11-27"], date: date))
        XCTAssertTrue(entry.matches(["source"], date: nil))
        XCTAssertFalse(entry.matches(["2025-11-27"], date: date))
        try reopened.useGenerationSettings(from: entry.id, in: entry.jobID)
        XCTAssertEqual(reopened.generation.prompt, "Keep the source image")
        XCTAssertEqual(reopened.generation.seed, first.seed)
        XCTAssertEqual(try Data(contentsOf: first.original), bytes)
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.original.appendingPathExtension("json").path))

        reopened.generation.width = 64
        reopened.generation.height = 64
        reopened.generation.prompt = "A newer render"
        client.onRender = { _ in try reopened.clearGenerationHistory() }
        defer { client.onRender = nil }
        reopened.generate()
        try await wait(reopened)
        XCTAssertEqual(reopened.generationHistory.map(\.prompt), ["A newer render"])
        XCTAssertEqual(reopened.jobs.flatMap(\.filmstripResults).count, 1)
        XCTAssertEqual(reopened.jobs.flatMap(\.results).count, 2)

        try reopened.clearGenerationHistory()
        let afterClear = StudioStore(models: models, worker: TestClient(), directory: root, defaults: defaults)
        XCTAssertTrue(afterClear.generationHistory.isEmpty)
        XCTAssertEqual(afterClear.jobs.flatMap(\.filmstripResults).count, 1)
        XCTAssertEqual(afterClear.jobs.flatMap(\.results).count, 2)
        XCTAssertEqual(try Data(contentsOf: first.original), bytes)
    }

    @MainActor func testUnreadableQueueSurvivesQuit() throws {
        let root = try temporary(), file = root.appendingPathComponent("jobs.json"), damaged = Data("damaged".utf8)
        try damaged.write(to:file)
        let store = StudioStore(models:ModelStore(directory:root),worker:TestClient(),directory:root,defaults:isolatedDefaults())
        XCTAssertNotNil(store.notice)
        store.shutdown()
        XCTAssertEqual(try Data(contentsOf:file),damaged)
    }

    @MainActor func testSaveAsPreservesExistingSidecar() throws {
        let root = try temporary()
        let studio = StudioStore(models: ModelStore(directory: root), worker: TestClient(), directory: root, defaults: isolatedDefaults())
        let source = root.appendingPathComponent("original.png")
        try writeImage(source, width: 80, height: 64)
        let output = root.appendingPathComponent("manual-name.jpg")
        let sidecar = output.appendingPathExtension("json")
        let existing = Data("other image settings".utf8)
        try existing.write(to: sidecar)
        XCTAssertThrowsError(try studio.save(source, to: output))
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        XCTAssertEqual(try Data(contentsOf: sidecar), existing)
        try FileManager.default.removeItem(at: sidecar)
        try studio.save(source, to: output)
        XCTAssertEqual(try ImageFiles.dimensions(of: output).0, 80)
    }

    @MainActor func testReferenceSnapshotSurvivesEditDuringBatch() async throws {
        let root = try temporary(), catalog = ModelStore(directory: root), client = TestClient()
        try await catalog.importModel(at: checkpoint(root), kind: .generation)
        let original = root.appendingPathComponent("reference.png")
        try writeImage(original, width: 81, height: 65)
        let bytes = try Data(contentsOf: original)
        client.onRender = { request in
            let workerInput = URL(fileURLWithPath: try XCTUnwrap(request.inputPath))
            XCTAssertNotEqual(workerInput, original)
            XCTAssertEqual(try Data(contentsOf: workerInput), bytes)
            XCTAssertEqual(request.width, 81)
            XCTAssertEqual(request.height, 65)
            XCTAssertEqual(request.preserveReferenceSize, true)
            if client.requests.count == 1 { try writeImage(original, width: 96, height: 64) }
        }
        defer { client.onRender = nil }
        let studio = StudioStore(models: catalog, worker: client, directory: root, defaults: isolatedDefaults())
        studio.outputDirectory = root.appendingPathComponent("images")
        studio.generation.prompt = "Test the same reference twice"
        studio.generation.reference = original
        studio.generation.preserveReferenceSize = true
        studio.generation.count = 2
        studio.generate()
        try await wait(studio)
        XCTAssertEqual(studio.jobs.first?.status, .completed)
        XCTAssertEqual(client.requests.count, 2)
        let result = try XCTUnwrap(studio.jobs.first?.results.first?.original)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: result.appendingPathExtension("json"))) as? [String: Any])
        XCTAssertNil((json["request"] as? [String: Any])?["inputPath"])
        let receipt = try Data(contentsOf: result.appendingPathExtension("json"))
        XCTAssertFalse(String(decoding: receipt, as: UTF8.self).contains(root.path))
        XCTAssertFalse(String(decoding: receipt, as: UTF8.self).contains(studio.generation.prompt))
    }

    @MainActor func testExportsIgnoreSourceSidecarsAndShareOnlyExplicitSettings() async throws {
        let root = try temporary()
        let models = ModelStore(directory: root)
        let checkpointFile = try checkpoint(root)
        let model = try await models.importModel(at: checkpointFile)
        let store = StudioStore(models: models, worker: TestClient(), directory: root, defaults: isolatedDefaults())
        store.outputDirectory = root.appendingPathComponent("images")
        store.generation.prompt = "A quiet seaside"
        store.generation.seed = 543
        store.generation.width = 64
        store.generation.height = 64
        store.generate()
        try await wait(store)
        let job = try XCTUnwrap(store.jobs.first)
        let result = try XCTUnwrap(job.results.first)

        let sidecar = result.original.appendingPathExtension("json")
        try Data("unrelated companion".utf8).write(to: sidecar)
        let plain = root.appendingPathComponent("plain.png")
        try store.save(result.original, to: plain)
        XCTAssertFalse(FileManager.default.fileExists(atPath: plain.appendingPathExtension("json").path))
        let shared = root.appendingPathComponent("shared.jpg")
        let settings = try XCTUnwrap(SharedGenerationSettings(job: job, result: result, image: result.original))
        try store.save(result.original, to: shared, settings: settings)
        let data = try Data(contentsOf: shared.appendingPathExtension("json"))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["model"] as? String, model.id)
        XCTAssertEqual(json["prompt"] as? String, "A quiet seaside")
        XCTAssertEqual(json["seed"] as? Int, 543)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains(root.path))
        XCTAssertNil(SharedGenerationSettings(job: job, result: result, image: checkpointFile))
    }

    @MainActor func testErasingFinishedJobsKeepsActiveWorkAndImageFiles() async throws {
        let root = try temporary(), catalog = ModelStore(directory: root), client = TestClient()
        try await catalog.importModel(at: checkpoint(root))
        let store = StudioStore(models: catalog, worker: client, directory: root, defaults: isolatedDefaults())
        store.outputDirectory = root.appendingPathComponent("images")
        store.generation.width = 64
        store.generation.height = 64
        store.generation.prompt = "A forgotten prompt"
        store.generate()
        try await wait(store)
        let image = try XCTUnwrap(store.jobs.first?.results.first?.original)
        try store.clearGenerationHistory()
        store.generation.prompt = "Keep this job"
        client.onRender = { _ in try store.eraseFinishedGenerationJobs() }
        defer { client.onRender = nil }
        store.generate()
        try await wait(store)
        XCTAssertEqual(store.jobs.map { $0.recipe.generation.prompt }, ["Keep this job"])
        let queue = try Data(contentsOf: root.appendingPathComponent("jobs.json"))
        XCTAssertFalse(String(decoding: queue, as: UTF8.self).contains("A forgotten prompt"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: image.path))
    }

    func testPixelBudgetAppliesToImagesAndEnhancementOutputs() throws {
        XCTAssertNoThrow(try ImageFiles.validateDimensions(width: 8192, height: 8192))
        XCTAssertThrowsError(try ImageFiles.validateDimensions(width: 8192, height: 8193))
        XCTAssertThrowsError(try ImageFiles.validateDimensions(width: Int.max, height: Int.max))
        XCTAssertThrowsError(try ImageFiles.outputDimensions(width: 6000, height: 6000, options: EnhancementOptions()))
    }

    @MainActor func testRemoveQueuedJobsKeepsRunningJobAndPersists() async throws {
        let root = try temporary(), models = ModelStore(directory: root), client = TestClient()
        try await models.importModel(at: checkpoint(root))
        let defaults = isolatedDefaults()
        let store = StudioStore(models: models, worker: client, directory: root, defaults: defaults)
        store.outputDirectory = root.appendingPathComponent("images")
        store.generation.prompt = "Keep the running job"
        store.generation.width = 64
        store.generation.height = 64
        client.onRender = { _ in
            XCTAssertEqual(store.jobs.filter { $0.status == .pending }.count, 2)
            store.removeQueuedJobs()
            XCTAssertEqual(store.jobs.map(\.status), [.running])
        }
        defer { client.onRender = nil }
        store.generate()
        store.generate()
        store.generate()
        try await wait(store)
        XCTAssertEqual(store.jobs.map(\.status), [.completed])
        XCTAssertEqual(client.requests.count, 1)

        let reopened = StudioStore(models: models, worker: TestClient(), directory: root, defaults: defaults)
        XCTAssertEqual(reopened.jobs.map(\.status), [.completed])
    }

    @MainActor func testRemoveQueuedJobsCancelsReservedJobBeforeItStarts() async throws {
        let root = try temporary(), models = ModelStore(directory: root), client = TestClient()
        try await models.importModel(at: checkpoint(root))
        let store = StudioStore(models: models, worker: client, directory: root, defaults: isolatedDefaults())
        store.outputDirectory = root.appendingPathComponent("images")
        store.generation.width = 64
        store.generation.height = 64
        store.generation.prompt = "Remove before starting"
        store.generate()
        store.removeQueuedJobs()
        XCTAssertTrue(store.jobs.isEmpty)
        store.generation.prompt = "Run the next job"
        store.generate()
        try await wait(store)
        XCTAssertEqual(store.jobs.map(\.status), [.completed])
        XCTAssertEqual(client.requests.map(\.prompt), ["Run the next job"])
    }

    @MainActor func testCancelPendingAndRunningJob() async throws {
        let root = try temporary(), catalog = ModelStore(directory:root), client = TestClient()
        try await catalog.importModel(at:checkpoint(root),kind:.generation)
        let store = StudioStore(models:catalog,worker:client,directory:root,defaults:isolatedDefaults())
        store.outputDirectory = root.appendingPathComponent("images")
        store.generation.prompt = "Cancel this batch"
        store.generation.width = 64
        store.generation.height = 64
        store.generation.count = 5
        store.generate()
        let first = try XCTUnwrap(store.jobs.first?.id)
        store.generate()
        let second = try XCTUnwrap(store.jobs.first?.id)
        store.cancel(second)
        let deadline = Date().addingTimeInterval(5)
        while client.requests.count < 2 && Date() < deadline { try await Task.sleep(nanoseconds:1_000_000) }
        XCTAssertEqual(store.jobs.first(where: { $0.id == first })?.status, .running)
        store.cancel(first)
        try await Task.sleep(nanoseconds:60_000_000)
        XCTAssertTrue(store.jobs.allSatisfy { $0.status == .cancelled })
        XCTAssertEqual(store.jobs.first(where: { $0.id == first })?.results.count,1)
        XCTAssertEqual(store.jobs.first(where: { $0.id == second })?.results.count,0)
        store.retry(second)
        try await wait(store)
        XCTAssertEqual(store.jobs.first?.results.count,5)
    }

    @MainActor func testProgressCountsQueuedGenerationBatches() async throws {
        let root = try temporary(), models = ModelStore(directory: root), client = TestClient()
        try await models.importModel(at: checkpoint(root))
        let store = StudioStore(models: models, worker: client, directory: root, defaults: isolatedDefaults())
        store.outputDirectory = root.appendingPathComponent("images")
        store.generation.prompt = "Queue counter"
        store.generation.width = 64
        store.generation.height = 64
        var progress: [String] = []
        client.onRender = { _ in
            let job = try XCTUnwrap(store.jobs.first { $0.status == .running })
            let position = try XCTUnwrap(store.generationBatchPosition(for: job))
            XCTAssertTrue(job.message.hasPrefix("Generating ·"))
            progress.append("\(position.current)/\(position.total)")
        }
        for _ in 1...3 { store.generate() }
        try await wait(store)
        XCTAssertEqual(progress, ["1/3", "2/3", "3/3"])

        client.onRender = { _ in
            let job = try XCTUnwrap(store.jobs.first { $0.status == .running })
            XCTAssertNil(store.generationBatchPosition(for: job))
        }
        defer { client.onRender = nil }
        store.generate()
        try await wait(store)
        XCTAssertEqual(store.jobs.first?.status, .completed)
    }

    @MainActor func testBatchProgressAdvancesWithoutNumericWorkerUpdates() async throws {
        let root = try temporary(), models = ModelStore(directory: root), client = TestClient()
        try await models.importModel(at: checkpoint(root))
        let store = StudioStore(models: models, worker: client, directory: root, defaults: isolatedDefaults())
        store.outputDirectory = root.appendingPathComponent("images")
        store.generation.prompt = "Progress without step fractions"
        store.generation.width = 64
        store.generation.height = 64
        store.generation.count = 2
        client.reportedFraction = nil
        var observed: [Double?] = []
        client.onRender = { _ in
            observed.append(store.jobs.first?.progress)
        }
        defer { client.onRender = nil }
        store.generate()
        try await wait(store)
        XCTAssertEqual(observed, [nil, 0.5])
        XCTAssertEqual(store.jobs.first?.progress, 1)
    }

    func testImageGeometryAndExports() throws {
        let root = try temporary(), input = root.appendingPathComponent("original.png")
        try writeImage(input,width:13,height:17)
        var options = EnhancementOptions()
        XCTAssertEqual(try ImageFiles.outputDimensions(for:input,options:options).0,26)
        options.customLongEdge = 51
        XCTAssertEqual(try ImageFiles.outputDimensions(for:input,options:options).0,39)
        for format in [ExportFormat.jpeg,.tiff,.png] {
            let file = root.appendingPathComponent("output." + format.fileExtension)
            try ImageFiles.publish(raw:input,output:file,format:format,quality:0.85,source:input,receipt:Data("{}".utf8))
            XCTAssertEqual(try ImageFiles.dimensions(of:file).1,17)
            XCTAssertThrowsError(try ImageFiles.publish(raw:input,output:file,format:format,quality:0.85,source:input,receipt:Data()))
        }
        XCTAssertEqual(try ImageFiles.expand([input,root]).count,4)
    }

    @MainActor private func wait(_ store: StudioStore) async throws {
        let deadline = Date().addingTimeInterval(12)
        while store.jobs.contains(where:{ [.pending,.running].contains($0.status) }) {
            guard Date() < deadline else { throw StudioError("Queue timed out.") }
            try await Task.sleep(nanoseconds:20_000_000)
        }
    }
}
