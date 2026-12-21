enum GenerationProfile: String {
    case sdxl
    case krea = "flux1-krea-dev"
    case klein = "flux2-klein-9b"
    case qwen = "qwen-image-2512"
    case qwenEdit = "qwen-image-edit-2511"
    case zImageTurbo = "z-image-turbo"

    var usesSDXLControls: Bool { self == .sdxl }
    var supportsRepair: Bool { self == .klein || self == .qwenEdit }
    var requiresReference: Bool { self == .qwenEdit }
    var supportsReference: Bool { usesSDXLControls || supportsRepair }
    var supportsNegativePrompt: Bool { self == .sdxl || self == .qwen || self == .qwenEdit }
    var supportsGuidance: Bool { self != .zImageTurbo && self != .klein }
    var dimensionMultiple: Int { self == .sdxl ? 8 : 16 }

    var defaultSampling: SamplingPreset {
        var options = GenerationOptions()
        switch self {
        case .sdxl: break
        case .krea:
            options.steps = 25
            options.guidance = 4.5
        case .klein:
            options.steps = 4
        case .qwen:
            options.steps = 40
            options.guidance = 4
        case .qwenEdit:
            options.steps = 20
            options.guidance = 4
        case .zImageTurbo:
            options.steps = 9
            options.guidance = 0
        }
        configure(&options)
        return SamplingPreset(options)
    }

    func configure(_ options: inout GenerationOptions) {
        guard !usesSDXLControls else { return }
        if !supportsReference { options.reference = nil }
        options.preserveReferenceSize = nil
        options.loras = []
        options.sampler = "Native"
        options.scheduler = "Default"
        options.predictionType = nil
        options.zeroTerminalSNR = nil
        if !supportsGuidance { options.guidance = 0 }
        if self == .klein { options.guidance = 1 }
        if !supportsNegativePrompt { options.negativePrompt = "" }
    }
}
