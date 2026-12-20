import SwiftUI
import UniformTypeIdentifiers

struct RepairWorkflowDraft {
    var source: URL?
    var prompt = "Repair visible damage while preserving faces, lettering, grain, and composition."
    var repairModelID = ""
    var seedVRModelID = ""
    var scale = 2.0
    var repairID: UUID?
}

struct RepairWorkflowView: View {
    @EnvironmentObject private var studio: StudioStore
    @EnvironmentObject private var models: ModelStore
    @Binding var draft: RepairWorkflowDraft
    @State private var showUpscaled = false

    private var repairModels: [StudioModel] {
        models.models.filter { $0.kind == .generation && GenerationProfile(rawValue: $0.variant)?.supportsRepair == true }
    }
    private var repairModel: StudioModel? {
        repairModels.first(where: { $0.id == draft.repairModelID })
            ?? repairModels.first(where: { $0.variant == GenerationProfile.klein.rawValue })
            ?? repairModels.first
    }
    private var seedVRModels: [StudioModel] {
        models.models.filter { $0.kind == .enhancement && $0.variant.hasPrefix("seedvr2-") }
    }
    private var seedVR: String {
        if seedVRModels.contains(where: { $0.id == draft.seedVRModelID }) { return draft.seedVRModelID }
        return seedVRModels.first(where: { $0.variant == "seedvr2-3b" })?.id ?? seedVRModels.first?.id ?? ""
    }
    private var repair: StudioJob? { studio.jobs.first { $0.id == draft.repairID } }
    private var reviewedRepairs: [StudioJob] {
        guard let source = draft.source?.standardizedFileURL else { return [] }
        return studio.jobs.filter {
            $0.recipe.awaitsRepairReview == true && $0.status == .completed && !$0.results.isEmpty &&
                $0.recipe.reference?.url.standardizedFileURL == source
        }
    }
    private var upscale: StudioJob? {
        guard let id = draft.repairID else { return nil }
        return studio.jobs.first { $0.recipe.approvedRepairJobID == id }
    }
    private var repaired: StudioResult? { repair?.status == .completed ? repair?.results.first : nil }
    private var busy: Bool { isActive(repair) || isActive(upscale) }

    var body: some View {
        HStack(spacing: 0) {
            preview.frame(minWidth: 360, maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            Form {
                Section("Repair") {
                    if repairModels.isEmpty {
                        Text("Install FLUX.2 Klein 9B or Qwen Image Edit 2511 in Models.").foregroundStyle(.secondary)
                    } else {
                        Picker("Repair model", selection: Binding(
                            get: { repairModel?.id ?? "" }, set: { draft.repairModelID = $0 }
                        )) {
                            ForEach(repairModels) { Text($0.name).tag($0.id) }
                        }
                        .disabled(busy)
                    }
                    Button("Choose Source Image…") {
                        if let url = StudioPanels.choose("Choose source image", types: [.image]).first {
                            draft.source = url
                            draft.repairID = nil
                            showUpscaled = false
                        }
                    }
                    .disabled(busy)
                    if let source = draft.source {
                        Text(source.lastPathComponent).lineLimit(1).truncationMode(.middle)
                    }
                    TextField("Repair instruction", text: $draft.prompt, axis: .vertical)
                        .lineLimit(3...6)
                    Button("Repair Image") {
                        guard let source = draft.source, let repairModel else { return }
                        if let id = studio.queueRepair(source: source, prompt: draft.prompt, modelID: repairModel.id) {
                            draft.repairID = id
                            showUpscaled = false
                        }
                    }
                    .disabled(busy || draft.source == nil || repairModel == nil ||
                              draft.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    jobStatus(repair)
                }

                Section("Review and Upscale") {
                    if !reviewedRepairs.isEmpty {
                        Picker("Repair to review", selection: Binding(
                            get: { reviewedRepairs.contains(where: { $0.id == draft.repairID }) ? draft.repairID : nil },
                            set: {
                                draft.repairID = $0
                                showUpscaled = false
                            }
                        )) {
                            if repaired == nil { Text("Choose a repair").tag(nil as UUID?) }
                            ForEach(reviewedRepairs) { job in
                                let name = job.recipe.generator?.name ?? "Repair"
                                let time = job.results.first?.createdAt?.formatted(date: .abbreviated, time: .standard)
                                Text(time.map { "\(name) · \($0)" } ?? name).tag(Optional(job.id))
                            }
                        }
                        .disabled(busy)
                    }
                    Text(repaired == nil ? "The repair will appear here for review before upscaling." :
                            "Compare the repair with its source, then approve the repair to start SeedVR2.")
                        .foregroundStyle(.secondary)
                    if seedVRModels.isEmpty {
                        Text("Install a SeedVR2 model in Models.").foregroundStyle(.secondary)
                    } else {
                        Picker("Restoration model", selection: Binding(get: { seedVR }, set: { draft.seedVRModelID = $0 })) {
                            ForEach(seedVRModels) { Text($0.name).tag($0.id) }
                        }
                    }
                    Picker("Upscale", selection: $draft.scale) {
                        Text("2×").tag(2.0)
                        Text("3×").tag(3.0)
                        Text("4×").tag(4.0)
                    }
                    Button("Approve & Upscale") {
                        if let id = draft.repairID,
                           studio.upscaleReviewedRepair(jobID: id, modelID: seedVR, scale: draft.scale) != nil {
                            showUpscaled = true
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(busy || repaired == nil || seedVR.isEmpty)
                    jobStatus(upscale)
                    if upscale?.status == .completed, upscale?.results.first?.enhanced != nil {
                        Toggle("Compare upscale", isOn: $showUpscaled)
                    }
                }
            }
            .formStyle(.grouped)
            .frame(width: 320)
        }
        .onAppear {
            guard draft.source == nil, draft.repairID == nil,
                  let prior = studio.jobs.first(where: { $0.recipe.awaitsRepairReview == true }) else { return }
            draft.source = prior.recipe.reference?.url
            draft.prompt = prior.recipe.generation.prompt
            draft.repairID = prior.id
            draft.repairModelID = prior.recipe.generator?.id ?? ""
        }
    }

    @ViewBuilder private var preview: some View {
        if let repaired, showUpscaled, let image = upscale?.results.first?.enhanced {
            ImageViewport(original: repaired.original, enhanced: image, showsInteractionHelp: true)
        } else if let source = draft.source {
            ImageViewport(original: source, enhanced: repaired?.original, showsInteractionHelp: true)
        } else {
            ContentUnavailableView("Choose a source image", systemImage: "photo.badge.plus")
        }
    }

    private func isActive(_ job: StudioJob?) -> Bool {
        job?.status == .running || job?.status == .pending
    }

    @ViewBuilder private func jobStatus(_ job: StudioJob?) -> some View {
        if let job {
            Text(job.message).foregroundStyle(.secondary)
            if isActive(job) {
                ProgressView(value: job.progress)
                Button("Cancel") { studio.cancel(job.id) }
            }
        }
    }
}
