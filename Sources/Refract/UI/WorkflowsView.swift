import SwiftUI
import UniformTypeIdentifiers

struct WorkflowsView: View {
    @EnvironmentObject private var studio: StudioStore
    @EnvironmentObject private var models: ModelStore
    @Binding var draft: PipelineWorkflow?
    @Binding var runID: UUID?
    let showResult: (StudioResult) -> Void
    @State private var stage: Stage = .generate

    private enum Stage {
        case generate, enhance
    }

    private var job: StudioJob? { studio.jobs.first { $0.id == runID } }

    var body: some View {
        if let editor = Binding($draft) {
            VStack(spacing: 0) {
                actions(editor)
                Divider()
                HStack(spacing: 0) {
                    canvas
                    Divider()
                    settings(editor)
                        .frame(width: 320)
                }
                if let job {
                    Divider()
                    status(for: job)
                }
            }
        } else {
            Color.clear.onAppear(perform: newWorkflow)
        }
    }

    private func newWorkflow() {
        var workflow = PipelineWorkflow(name: "", generationModelID: studio.activeGenerationID,
                                        enhancementModelID: studio.activeEnhancementID)
        studio.generationProfile.defaultSampling.apply(to: &workflow.generation)
        draft = workflow
        runID = nil
        stage = .generate
    }

    private func actions(_ workflow: Binding<PipelineWorkflow>) -> some View {
        HStack(spacing: 10) {
            TextField("Workflow name", text: workflow.name)
                .accessibilityLabel("Workflow name")
                .frame(maxWidth: 220)
            Button("Save") {
                do {
                    try studio.saveWorkflow(workflow.wrappedValue)
                    if let saved = studio.workflows.first(where: { $0.id == workflow.wrappedValue.id }) {
                        draft = saved
                    }
                } catch { studio.notice = error.localizedDescription }
            }
            .disabled(workflow.wrappedValue.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

            Menu("Open") {
                ForEach(studio.workflows) { saved in
                    Button(saved.name) {
                        draft = saved
                        runID = nil
                        stage = .generate
                    }
                }
            }
            .disabled(studio.workflows.isEmpty)
            Button("New", action: newWorkflow)
            Spacer()
            Button {
                if let id = studio.runWorkflow(workflow.wrappedValue) { runID = id }
            } label: {
                Label("Run", systemImage: "play.fill")
            }
            .buttonStyle(.borderedProminent)
            .disabled(workflow.wrappedValue.generation.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            .keyboardShortcut(.return, modifiers: .command)
        }
        .padding(14)
    }

    private var canvas: some View {
        HStack(spacing: 12) {
            stageCard(.generate, title: "Generate", icon: "sparkles", tint: .blue)
            Image(systemName: "arrow.right")
                .font(.headline)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            stageCard(.enhance, title: "Enhance", icon: "wand.and.stars", tint: .purple)
        }
        .padding(22)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            Canvas { context, size in
                let spacing: CGFloat = 18
                for x in stride(from: spacing / 2, to: size.width, by: spacing) {
                    for y in stride(from: spacing / 2, to: size.height, by: spacing) {
                        context.fill(Path(ellipseIn: CGRect(x: x, y: y, width: 1.5, height: 1.5)),
                                     with: .color(.secondary.opacity(0.23)))
                    }
                }
            }
            .accessibilityHidden(true)
        }
    }

    private func stageCard(_ item: Stage, title: String, icon: String, tint: Color) -> some View {
        Button { stage = item } label: {
            VStack(spacing: 9) {
                Image(systemName: icon).font(.title2).foregroundStyle(tint)
                Text(title).font(.headline)
            }
            .frame(maxWidth: 152, minHeight: 88)
            .frame(maxWidth: .infinity)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            .overlay {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(tint.opacity(stage == item ? 0.9 : 0.25), lineWidth: stage == item ? 2 : 1)
            }
            .contentShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(stage == item ? .isSelected : [])
    }

    private func settings(_ workflow: Binding<PipelineWorkflow>) -> some View {
        let profile = models.models.first { $0.id == workflow.wrappedValue.generationModelID }
            .flatMap { GenerationProfile(rawValue: $0.variant) }
        return Form {
            switch stage {
            case .generate:
                Section("Generate") {
                    ModelPicker(title: "Generation model", kind: .generation, id: Binding(
                        get: { workflow.wrappedValue.generationModelID },
                        set: { id in
                            var changed = workflow.wrappedValue
                            guard changed.generationModelID != id else { return }
                            changed.generationModelID = id
                            if let model = models.models.first(where: { $0.id == id }),
                               let profile = GenerationProfile(rawValue: model.variant) {
                                profile.defaultSampling.apply(to: &changed.generation)
                            }
                            workflow.wrappedValue = changed
                        }
                    ))
                    TextField("Prompt", text: workflow.generation.prompt, axis: .vertical).lineLimit(3...5)
                    if profile?.requiresReference == true {
                        Button("Choose Source Image…") {
                            if let url = StudioPanels.choose("Choose source image", types: [.image]).first {
                                workflow.generation.reference.wrappedValue = url
                            }
                        }
                        if let source = workflow.generation.reference.wrappedValue {
                            Text(source.lastPathComponent).lineLimit(1).truncationMode(.middle)
                        }
                    }
                    if profile?.supportsNegativePrompt == true {
                        TextField("Negative prompt", text: workflow.generation.negativePrompt, axis: .vertical)
                            .lineLimit(4...5)
                    }
                    TextField("Width", value: workflow.generation.width, format: .number.grouping(.never))
                    TextField("Height", value: workflow.generation.height, format: .number.grouping(.never))
                    Stepper("Steps: \(workflow.wrappedValue.generation.steps)", value: workflow.generation.steps, in: 1...150)
                    if profile?.supportsGuidance == true {
                        TextField("Guidance", value: workflow.generation.guidance, format: .number)
                    }
                    Stepper("Images: \(workflow.wrappedValue.generation.count)", value: workflow.generation.count, in: 1...100)
                }
            case .enhance:
                Section("Enhance") {
                    ModelPicker(title: "Restoration model", kind: .enhancement, id: workflow.enhancementModelID)
                    Toggle("Set output long edge", isOn: Binding(
                        get: { workflow.wrappedValue.enhancement.customLongEdge != nil },
                        set: { workflow.enhancement.customLongEdge.wrappedValue = $0 ? 2048 : nil }
                    ))
                    if let edge = Binding(workflow.enhancement.customLongEdge) {
                        TextField("Long edge (px)", value: edge, format: .number.grouping(.never))
                    } else {
                        TextField("Scale", value: workflow.enhancement.scale, format: .number)
                    }
                    LabeledContent("Softness") {
                        Slider(value: workflow.enhancement.softness, in: 0...1)
                            .accessibilityLabel("Softness")
                    }
                }
            }
        }
        .formStyle(.grouped)
        .controlSize(.small)
    }

    private func status(for job: StudioJob) -> some View {
        HStack(spacing: 12) {
            Text(job.status.rawValue.capitalized).font(.callout.weight(.semibold))
            Text(job.message).foregroundStyle(.secondary).lineLimit(2)
            Spacer()
            if job.status == .running {
                if let progress = job.progress { ProgressView(value: progress).frame(width: 84) }
                else { ProgressView().controlSize(.small) }
            }
            if job.status == .running || job.status == .pending {
                Button("Cancel") { studio.cancel(job.id) }
            } else if let result = job.filmstripResults.last {
                Button("View Result") { showResult(result) }
            }
        }
        .padding(12)
        .accessibilityElement(children: .contain)
    }
}
