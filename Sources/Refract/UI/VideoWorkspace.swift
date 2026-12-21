import AVKit
import SwiftUI
import UniformTypeIdentifiers

struct VideoWorkspace: View {
    @EnvironmentObject private var studio: StudioStore
    @EnvironmentObject private var models: ModelStore
    @State private var source: URL?
    @State private var destination: URL?
    @State private var details: String?
    @State private var encodedSize: ModelImageSize?
    @State private var hasNonSquarePixels = false
    @State private var operation: VideoOperation = .restore
    @State private var restoreVariant = VideoOperation.restore.variant
    @State private var upscaleVariant = BundledMetalFX.variant
    @State private var upscaleScale = 2
    @State private var selectedJob: UUID?
    @State private var showProcessed = false
    @State private var player = AVPlayer()
    @State private var videoAlert: VideoAlert?

    private struct VideoAlert {
        let message: String
        var offerMetalFX = false
    }

    private var restoreModel: StudioModel? { models.models.first { $0.variant == restoreVariant } }
    private var upscaler: StudioModel? { models.models.first { $0.variant == upscaleVariant } }
    private var model: StudioModel? { operation.restores ? restoreModel : upscaler }
    private var usesRelayVSR: Bool { upscaleVariant == VideoOperation.upscale.variant }
    private var upscaleIssue: String? {
        guard let encodedSize else { return nil }
        let long = max(encodedSize.width, encodedSize.height)
        let short = min(encodedSize.width, encodedSize.height)
        if usesRelayVSR && (long > 480 || short > 270 || hasNonSquarePixels) {
            return "RelayVSR requires square pixels and a source within 480×270 or 270×480."
        }
        if !usesRelayVSR && !fitsMetalFX {
            return "The selected scale exceeds 3840×2160 or 2160×3840. Choose a lower scale."
        }
        return nil
    }
    private var fitsMetalFX: Bool {
        guard let encodedSize else { return false }
        return max(encodedSize.width, encodedSize.height) * upscaleScale <= 3840
            && min(encodedSize.width, encodedSize.height) * upscaleScale <= 2160
    }
    private var restoreRuntimeAvailable: Bool {
        restoreVariant == BundledBasicVSR.variant || studio.runtimeID == WorkerRuntime.bundledID
    }
    private var queueIssue: VideoAlert? {
        if operation.upscales {
            let offerMetalFX = usesRelayVSR && fitsMetalFX && models.models.contains { $0.id == BundledMetalFX.id }
            if let upscaleIssue { return VideoAlert(message: upscaleIssue, offerMetalFX: offerMetalFX) }
            if usesRelayVSR && WorkerClient.relayExecutable == nil {
                return VideoAlert(message: "Open the packaged Refract app to use the RelayVSR helper.",
                                  offerMetalFX: offerMetalFX)
            }
            if upscaler == nil {
                let message = usesRelayVSR ? "Install RelayVSR BF16 in Model Manager."
                    : "Open the packaged Refract app to use Apple MetalFX."
                return VideoAlert(message: message, offerMetalFX: offerMetalFX)
            }
        }
        if operation.restores && !restoreRuntimeAvailable {
            return VideoAlert(message: "Select the bundled runtime in Settings for restoration.")
        }
        if operation.restores && restoreModel == nil {
            return VideoAlert(message: "Choose an available restoration model.")
        }
        return nil
    }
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
                        ForEach(VideoOperation.allCases) { option in
                            Text(option.title).tag(option)
                        }
                    }
                    if operation.restores {
                        restorationControls
                    }
                    if operation.upscales {
                        Picker("Upscale model", selection: $upscaleVariant) {
                            Text(BundledMetalFX.name).tag(BundledMetalFX.variant)
                            Text("RelayVSR BF16").tag(VideoOperation.upscale.variant)
                        }
                        Picker("Output scale", selection: $upscaleScale) {
                            Text("2×").tag(2)
                            Text("4×").tag(4)
                        }
                        if let upscaleIssue {
                            Text(upscaleIssue).foregroundStyle(.secondary)
                        }
                        if usesRelayVSR && upscaler == nil {
                            OpenModelManager(kind: .video) { Text("Install RelayVSR…") }
                        }
                        if usesRelayVSR && WorkerClient.relayExecutable == nil {
                            Text("This build does not include the RelayVSR helper.").foregroundStyle(.secondary)
                        }
                    } else {
                        LabeledContent("Output size", value: "Source size")
                    }
                    Button(destination?.lastPathComponent ?? "Choose Output…", action: chooseDestination)
                        .lineLimit(1)
                        .help(destination?.path ?? "Select a new MP4 destination")
                    Button("Queue Video", action: submit)
                        .buttonStyle(.borderedProminent)
                        .disabled(source == nil)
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
                operation = recipe.operation
                if recipe.operation.restores { restoreVariant = recipe.model.variant }
                if recipe.operation.upscales {
                    upscaleScale = recipe.scale
                    if let upscaler = recipe.operation == .upscale ? recipe.model : recipe.upscaler {
                        upscaleVariant = upscaler.variant
                    }
                }
                destination = nil
                showProcessed = false
            }
        }
        .onChange(of: operation) {
            if let destination {
                self.destination = studio.availableVideoDestination(destination, operation: operation)
            }
        }
        .onDisappear { player.pause() }
        .alert("Video", isPresented: Binding(get: { videoAlert != nil }, set: { if !$0 { videoAlert = nil } }),
               presenting: videoAlert) { alert in
            if alert.offerMetalFX {
                Button("Switch to Apple MetalFX") { upscaleVariant = BundledMetalFX.variant }
            }
            Button(alert.offerMetalFX ? "Cancel" : "OK", role: .cancel) {}
        } message: { alert in
            Text(alert.message)
        }
    }

    @ViewBuilder private var restorationControls: some View {
        Picker("Restore model", selection: $restoreVariant) {
            Text(BundledBasicVSR.name).tag(BundledBasicVSR.variant)
            Text("SeedVR2 3B").tag("seedvr2-3b")
            Text("SwiftVR").tag("swiftvr")
        }
        if restoreModel == nil {
            switch restoreVariant {
            case BundledBasicVSR.variant:
                Text("BasicVSR++ requires the packaged Refract app.").foregroundStyle(.secondary)
            case "swiftvr":
                OpenModelManager(kind: .video) { Text("Install SwiftVR…") }
            default:
                OpenModelManager(kind: .enhancement) { Text("Install SeedVR2…") }
            }
        }
        if !restoreRuntimeAvailable {
            Text("Select the bundled runtime in Settings for restoration.").foregroundStyle(.secondary)
        }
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
        let proposed = studio.outputDirectory
            .appendingPathComponent(source?.deletingPathExtension().lastPathComponent ?? "Video")
            .appendingPathExtension("mp4")
        panel.nameFieldStringValue = studio.availableVideoDestination(proposed, operation: operation).lastPathComponent
        let saveName = VideoSaveName { directory, filename in
            let proposed = directory.appendingPathComponent(filename)
            let mp4 = proposed.pathExtension.lowercased() == "mp4" ? proposed : proposed.appendingPathExtension("mp4")
            return studio.availableVideoDestination(mp4, operation: operation).lastPathComponent
        }
        panel.delegate = saveName
        if withExtendedLifetime(saveName, { panel.runModal() }) == .OK {
            destination = panel.url.map { studio.availableVideoDestination($0, operation: operation) }
        }
    }

    private func submit() {
        if let queueIssue {
            videoAlert = queueIssue
            return
        }
        guard let source, let model else { return }
        if destination == nil { chooseDestination() }
        guard let destination else { return }
        let output = studio.availableVideoDestination(destination, operation: operation)
        do {
            selectedJob = try studio.queueVideo(source, output: output, operation: operation,
                                                modelID: model.id, scale: operation.upscales ? upscaleScale : 1,
                                                upscalerID: operation == .restoreUpscale ? upscaler?.id : nil)
        } catch {
            videoAlert = VideoAlert(message: error.localizedDescription)
        }
    }

    private func loadDetails() async {
        details = nil
        encodedSize = nil
        hasNonSquarePixels = false
        guard let source else { return }
        let asset = AVURLAsset(url: source)
        do {
            guard let track = try await asset.loadTracks(withMediaType: .video).first else {
                throw StudioError("The selected file has no video track.")
            }
            let (size, transform, frameRate) = try await track.load(.naturalSize, .preferredTransform, .nominalFrameRate)
            let duration = try await asset.load(.duration).seconds
            let format = try await track.load(.formatDescriptions).first
            guard duration.isFinite, !Task.isCancelled else { return }
            let display = size.applying(transform)
            guard let width = Int(exactly: abs(display.width).rounded()), width > 0,
                  let height = Int(exactly: abs(display.height).rounded()), height > 0 else {
                throw StudioError("The selected video has invalid dimensions.")
            }
            let bytes = try source.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            if let format {
                let pixels = CMVideoFormatDescriptionGetDimensions(format)
                if pixels.width > 0, pixels.height > 0 {
                    encodedSize = ModelImageSize(width: Int(pixels.width), height: Int(pixels.height))
                    let presentation = CMVideoFormatDescriptionGetPresentationDimensions(
                        format, usePixelAspectRatio: true, useCleanAperture: false
                    )
                    hasNonSquarePixels = presentation.width * Double(pixels.height)
                        != presentation.height * Double(pixels.width)
                }
            }
            details = "\(width)×\(height) · \(frameRate.formatted(.number.precision(.fractionLength(0...2)))) fps · \(Duration.seconds(duration).formatted(.time(pattern: .minuteSecond))) · \(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file))"
        } catch {
            if !Task.isCancelled { videoAlert = VideoAlert(message: "Refract could not read the source video.") }
        }
    }
}

@MainActor
private final class VideoSaveName: NSObject, NSOpenSavePanelDelegate {
    let resolve: (URL, String) -> String

    init(resolve: @escaping (URL, String) -> String) {
        self.resolve = resolve
    }

    func panel(_ sender: Any, userEnteredFilename filename: String, confirmed: Bool) -> String? {
        guard confirmed, let directory = (sender as? NSSavePanel)?.directoryURL else { return filename }
        return resolve(directory, filename)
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
