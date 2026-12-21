import AVKit
import SwiftUI
import UniformTypeIdentifiers

struct VideoWorkspace: View {
    @EnvironmentObject private var studio: StudioStore
    @EnvironmentObject private var models: ModelStore
    @State private var source: URL?
    @State private var destination: URL?
    @State private var details: String?
    @State private var operation: VideoOperation = .restore
    @State private var restoreVariant = VideoOperation.restore.variant
    @State private var upscaleScale = 2
    @State private var selectedJob: UUID?
    @State private var showProcessed = false
    @State private var player = AVPlayer()
    @State private var errorMessage: String?

    private var model: StudioModel? { models.models.first { $0.variant == restoreVariant } }
    private var upscaler: StudioModel? { models.models.first { $0.variant == VideoOperation.upscale.variant } }
    private var videoJobs: [StudioJob] { studio.jobs.filter { $0.recipe.video != nil } }
    private var job: StudioJob? { videoJobs.first { $0.id == selectedJob } }
    private var previewURL: URL? { showProcessed ? job?.videoOutput ?? source : source }

    private var videoJobLabels: [UUID: String] {
        let jobsByTitle = Dictionary(grouping: videoJobs, by: \.title)
        var labels: [UUID: String] = [:]
        for jobs in jobsByTitle.values {
            for (index, job) in jobs.reversed().enumerated() {
                let status = job.status == .pending ? "Queued" : job.status.rawValue.capitalized
                let number = jobs.count > 1 ? " · Job \(index + 1)" : ""
                let scale = job.recipe.video.map { $0.scale > 1 ? " · \($0.scale)×" : "" } ?? ""
                labels[job.id] = "\(status)\(number)\(scale) · \(job.title)"
            }
        }
        return labels
    }

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 12) {
                if source != nil {
                    VideoPreview(player: player)
                    if job?.videoOutput != nil {
                        Picker("Preview", selection: $showProcessed) {
                            Text("Original").tag(false)
                            Text("Processed").tag(true)
                        }
                        .pickerStyle(.segmented)
                        .frame(maxWidth: 220)
                    }
                } else {
                    ContentUnavailableView {
                        Label("Select a video", systemImage: "film")
                    } description: {
                        Text("Drop an MP4 or MOV here.")
                    } actions: {
                        Button("Choose Video…", action: chooseSource)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(12)
            .dropDestination(for: URL.self) { urls, _ in
                guard let url = urls.first, url.isFileURL, ["mp4", "mov"].contains(url.pathExtension.lowercased()) else { return false }
                selectSource(url)
                return true
            }
            Divider()
            Form {
                Section("Source") {
                    Button(source?.lastPathComponent ?? "Choose Video…", action: chooseSource)
                        .lineLimit(1)
                    if let details { Text(details).foregroundStyle(.secondary) }
                }
                Section("Processing") {
                    Picker("Operation", selection: $operation) {
                        Text(VideoOperation.restore.title).tag(VideoOperation.restore)
                        Text(VideoOperation.restoreUpscale.title).tag(VideoOperation.restoreUpscale)
                    }
                    Picker("Restore model", selection: $restoreVariant) {
                        Text(BundledBasicVSR.name).tag(BundledBasicVSR.variant)
                        Text("SeedVR2 3B").tag("seedvr2-3b")
                        Text("SwiftVR").tag("swiftvr")
                    }
                    if operation == .restoreUpscale {
                        LabeledContent("Upscale model", value: upscaler?.name ?? "RelayVSR BF16")
                        Picker("Output scale", selection: $upscaleScale) {
                            Text("2×").tag(2)
                            Text("4×").tag(4)
                        }
                        Text("Source must fit within 480×270 or 270×480.").foregroundStyle(.secondary)
                        if upscaler == nil {
                            OpenModelManager(kind: .video) { Text("Install RelayVSR…") }
                        }
                    } else {
                        LabeledContent("Output size", value: "Source size")
                    }
                    if model == nil && restoreVariant == BundledBasicVSR.variant {
                        Text("BasicVSR++ requires the packaged Refract app.").foregroundStyle(.secondary)
                    } else if model == nil && restoreVariant == "swiftvr" {
                        OpenModelManager(kind: .video) { Text("Install SwiftVR…") }
                    } else if model == nil {
                        OpenModelManager(kind: .enhancement) {
                            Text("Install SeedVR2…")
                        }
                    }
                    if operation == .restoreUpscale && WorkerClient.relayExecutable == nil {
                        Text("This build does not include the RelayVSR helper.").foregroundStyle(.secondary)
                    }
                    if restoreVariant != BundledBasicVSR.variant && studio.runtimeID != WorkerRuntime.bundledID {
                        Text("Select the bundled runtime in Settings for restoration.").foregroundStyle(.secondary)
                    }
                    Button(destination?.lastPathComponent ?? "Choose Output…", action: chooseDestination)
                        .lineLimit(1)
                        .help(destination?.path ?? "Select a new MP4 destination")
                    Button("Queue Video", action: submit)
                        .buttonStyle(.borderedProminent)
                        .disabled(source == nil || model == nil
                                  || (restoreVariant != BundledBasicVSR.variant && studio.runtimeID != WorkerRuntime.bundledID)
                                  || (operation == .restoreUpscale && (upscaler == nil || WorkerClient.relayExecutable == nil)))
                }
                if !videoJobs.isEmpty {
                    let labels = videoJobLabels
                    Section("Video jobs") {
                        Picker("Job", selection: $selectedJob) {
                            Text("Select a job").tag(UUID?.none)
                            ForEach(videoJobs) { job in Text(labels[job.id] ?? job.title).tag(Optional(job.id)) }
                        }
                        if let job {
                            if job.status == .pending || job.status == .running {
                                if let fraction = job.progress { ProgressView(value: fraction) }
                                else { ProgressView() }
                            }
                            Text(job.message)
                            LabeledContent("Elapsed", value: Duration.seconds(job.elapsed).formatted(.time(pattern: .minuteSecond)))
                            if job.status == .pending || job.status == .running {
                                Button("Cancel Job") { studio.cancel(job.id) }
                            } else if job.status == .failed || job.status == .cancelled {
                                Button("Retry Job") { studio.retry(job.id) }
                            }
                            if let output = job.videoOutput {
                                Button("Show Export in Finder") { NSWorkspace.shared.activateFileViewerSelecting([output]) }
                            }
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .frame(width: 330)
        }
        .task(id: source) { await loadDetails() }
        .onChange(of: previewURL, initial: true) {
            let position = player.currentTime()
            player.replaceCurrentItem(with: previewURL.map { AVPlayerItem(url: $0) })
            if showProcessed { player.seek(to: position) }
        }
        .onChange(of: selectedJob) {
            if let recipe = job?.recipe.video {
                source = recipe.source.url
                operation = recipe.operation == .upscale ? .restoreUpscale : recipe.operation
                if recipe.operation != .upscale { restoreVariant = recipe.model.variant }
                if recipe.scale != 1 { upscaleScale = recipe.scale }
                destination = nil
                showProcessed = false
            }
        }
        .onDisappear { player.pause() }
        .alert("Video", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("OK") { errorMessage = nil }
        } message: { Text(errorMessage ?? "") }
    }

    private func selectSource(_ url: URL) {
        selectedJob = nil
        source = url
        destination = nil
        showProcessed = false
    }

    private func chooseSource() {
        if let url = StudioPanels.choose("Choose Video", directories: false, files: true, types: [.mpeg4Movie, .quickTimeMovie]).first {
            selectSource(url)
        }
    }

    private func chooseDestination() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.mpeg4Movie]
        panel.directoryURL = studio.outputDirectory
        panel.nameFieldStringValue = (source?.deletingPathExtension().lastPathComponent ?? "Video") + "-refract.mp4"
        if panel.runModal() == .OK { destination = panel.url }
    }

    private func submit() {
        guard let source, let model else { return }
        if destination == nil { chooseDestination() }
        guard let destination else { return }
        do {
            selectedJob = try studio.queueVideo(source, output: destination, operation: operation,
                                                modelID: model.id, scale: operation == .restore ? 1 : upscaleScale)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func loadDetails() async {
        details = nil
        guard let source else { return }
        let asset = AVURLAsset(url: source)
        do {
            guard let track = try await asset.loadTracks(withMediaType: .video).first else {
                throw StudioError("The selected file has no video track.")
            }
            let (size, transform, frameRate) = try await track.load(.naturalSize, .preferredTransform, .nominalFrameRate)
            let duration = try await asset.load(.duration).seconds
            guard duration.isFinite, !Task.isCancelled else { return }
            let display = size.applying(transform)
            guard let width = Int(exactly: abs(display.width).rounded()), width > 0,
                  let height = Int(exactly: abs(display.height).rounded()), height > 0 else {
                throw StudioError("The selected video has invalid dimensions.")
            }
            let bytes = try source.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            details = "\(width)×\(height) · \(frameRate.formatted(.number.precision(.fractionLength(0...2)))) fps · \(Duration.seconds(duration).formatted(.time(pattern: .minuteSecond))) · \(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file))"
        } catch {
            if !Task.isCancelled { errorMessage = "Refract could not read the source video." }
        }
    }
}

private struct VideoPreview: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        // SwiftUI's VideoPlayer aborts while mounting its macOS view on 27.3.
        let view = AVPlayerView()
        view.controlsStyle = .inline
        view.player = player
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        if view.player !== player { view.player = player }
    }
}
