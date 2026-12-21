import SwiftUI
import UniformTypeIdentifiers

struct SourceDropZone: View {
    enum Kind {
        case image, imagesOrFolders, video

        var prompt: String {
            switch self {
            case .image: "Drop an image here"
            case .imagesOrFolders: "Drop images or folders here"
            case .video: "Drop an MP4 or MOV here"
            }
        }

        var contentTypes: [UTType] {
            self == .video ? [.mpeg4Movie, .quickTimeMovie] : [.image]
        }

        func accepts(_ url: URL) -> Bool {
            guard url.isFileURL else { return false }
            if self == .video { return ["mp4", "mov"].contains(url.pathExtension.lowercased()) }
            if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                return self == .imagesOrFolders
            }
            return UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) == true
        }
    }

    let kind: Kind
    let browseTitle: String
    var selection: URL? = nil
    let onSelect: ([URL]) -> Void
    @Environment(\.isEnabled) private var isEnabled
    @State private var dropTargeted = false

    var body: some View {
        Button {
            let batch = kind == .imagesOrFolders
            _ = select(StudioPanels.choose(browseTitle, directories: batch, multiple: batch, types: kind.contentTypes))
        } label: {
            VStack(spacing: 7) {
                Image(systemName: "square.and.arrow.down").font(.title2).foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text(selection?.lastPathComponent ?? kind.prompt)
                    .fontWeight(.medium)
                    .lineLimit(selection == nil ? nil : 1)
                    .truncationMode(.middle)
                Text(selection == nil ? "Click to browse" : "Drop or click to replace")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(12)
            .background(dropTargeted ? Color.accentColor.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 8))
            .overlay {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(dropTargeted ? Color.accentColor : Color.secondary.opacity(0.5),
                                  style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(browseTitle)
        .accessibilityValue(selection?.lastPathComponent ?? "")
        .dropDestination(for: URL.self) { urls, _ in
            isEnabled && select(urls)
        } isTargeted: { dropTargeted = isEnabled && $0 }
    }

    private func select(_ urls: [URL]) -> Bool {
        let accepted = urls.filter(kind.accepts)
        guard !accepted.isEmpty else { return false }
        onSelect(kind == .imagesOrFolders ? accepted : Array(accepted.prefix(1)))
        return true
    }
}
