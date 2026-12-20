import SwiftUI
import UniformTypeIdentifiers

struct RepairWorkflowDraft {
    var source: URL?
    var prompt = "Repair visible damage while preserving faces, lettering, grain, and composition."
    var seedVRModelID = ""
    var scale = 2.0
    var repairID: UUID?
}

struct RepairWorkflowView: View {
    @EnvironmentObject private var studio: StudioStore
    @EnvironmentObject private var models: ModelStore
    @Binding var draft: RepairWorkflowDraft
    @State private var showUpscaled = false

    private var klein: StudioModel? {
        models.models.first { $0.kind == .generation && $0.variant == GenerationProfile.klein.rawValue }
    }
    private var seedVRModels: [StudioModel] {
        models.models.filter { $0.kind == .enhancement && $0.variant.hasPrefix("seedvr2-") }
    }
    private var seedVR: String {
        if seedVRModels.contains(where: { $0.id == draft.seedVRModelID }) { return draft.seedVRModelID }
        return seedVRModels.first(where: { $0.variant == "seedvr2-3b" })?.id ?? seedVRModels.first?.id ?? ""
    }
    private var repair: StudioJob? { studio.jobs.first { $0.id == draft.repairID } }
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
                Section("Repair with FLUX.2 Klein 9B") {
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
                    if klein == nil {
                        Text("Install FLUX.2 Klein 9B in Models.").foregroundStyle(.secondary)
                    }
                    Button("Repair Image") {
                        guard let source = draft.source, let klein else { return }
                        if let id = studio.queueRepair(source: source, prompt: draft.prompt, modelID: klein.id) {
                            draft.repairID = id
                            showUpscaled = false
                        }
                    }
                    .disabled(busy || draft.source == nil || klein == nil ||
                              draft.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    jobStatus(repair)
                }

                Section("Review and Upscale") {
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
