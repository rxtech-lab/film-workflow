import AppKit
import ImageIO
import RxAgentSDK
import SwiftUI
import UniformTypeIdentifiers

/// The SDK's image importer is private to its stock composer. Keep the same
/// bounds for file imports, Finder drops and screenshots on the pasteboard.
nonisolated enum AgentComposerAttachment {
    private static let inputLimit = 20 * 1024 * 1024
    private static let encodedLimit = 4 * 1024 * 1024

    @MainActor
    static func pastedImages(from pasteboard: NSPasteboard) throws -> [AgentAttachment] {
        let objects = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
        if let urls = objects as? [URL], !urls.isEmpty {
            return try urls.map(load)
        }
        return try (pasteboard.pasteboardItems ?? []).compactMap { item in
            guard let data = item.data(forType: .png) ?? item.data(forType: .tiff) else { return nil }
            return try image(data, label: "Pasted image")
        }
    }

    static func load(_ url: URL) throws -> AgentAttachment {
        guard url.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let info = try url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .fileSizeKey])
        if info.isDirectory == true { return .file(url) }
        guard info.isRegularFile == true else { throw CocoaError(.fileReadUnknown) }
        guard UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) == true else { return .file(url) }
        guard (info.fileSize ?? 0) <= inputLimit else { throw ImageError.tooLarge }
        return try image(Data(contentsOf: url), label: url.lastPathComponent)
    }

    private static func image(_ data: Data, label: String) throws -> AgentAttachment {
        guard data.count <= inputLimit else { throw ImageError.tooLarge }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetStatus(source) == .statusComplete,
              let type = CGImageSourceGetType(source),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, width > 0,
              let height = properties[kCGImagePropertyPixelHeight] as? Int, height > 0
        else { throw ImageError.invalid }
        if let mime = UTType(type as String)?.preferredMIMEType,
           ["image/png", "image/jpeg", "image/webp", "image/gif"].contains(mime),
           max(width, height) <= 4096, data.count <= encodedLimit {
            return AgentAttachment(kind: .image(data, mimeType: mime), label: label)
        }

        // Preserve transparency where possible. Fall back to JPEG for large photos.
        guard let scaled = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 2048
        ] as CFDictionary) else { throw ImageError.invalid }
        let bitmap = NSBitmapImageRep(cgImage: scaled)
        for (format, mime) in [(NSBitmapImageRep.FileType.png, "image/png"), (.jpeg, "image/jpeg")] {
            if let bytes = bitmap.representation(using: format, properties: [.compressionFactor: 0.85]),
               bytes.count <= encodedLimit {
                return AgentAttachment(kind: .image(bytes, mimeType: mime), label: label)
            }
        }
        throw ImageError.tooLarge
    }

    private enum ImageError: LocalizedError {
        case invalid, tooLarge

        var errorDescription: String? {
            switch self {
            case .invalid: String(localized: "This image could not be opened. Choose another image.")
            case .tooLarge: String(localized: "This image is too large. Choose an image smaller than 20 MB.")
            }
        }
    }
}

struct AgentFileAttachmentRow: View {
    let agent: Agent
    @Environment(\.agentTheme) private var theme

    var body: some View {
        if !agent.draftAttachments.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(agent.draftAttachments) { attachment in
                        HStack(spacing: 4) {
                            AgentAttachmentPreview(attachment: attachment)
                            Button("Remove attachment", systemImage: "xmark") {
                                agent.draftAttachments.removeAll { $0.id == attachment.id }
                            }
                            .labelStyle(.iconOnly)
                            .font(.system(size: 9, weight: .bold))
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("agent-remove-attachment-\(attachment.id)")
                        }
                        .fixedSize()
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(theme.toolChrome.opacity(0.8), in: .capsule)
                        .overlay { Capsule().strokeBorder(theme.toolBorder) }
                    }
                }
            }
        }
    }
}

struct AgentQueuedTurns: View {
    let agent: Agent
    @Environment(\.agentTheme) private var theme

    var body: some View {
        let todos = agent.thread.todos
        if let active = todos.first(where: { $0.status == .inProgress }) {
            HStack {
                ProgressView().controlSize(.small)
                Text(active.activeForm).lineLimit(1)
                Spacer(minLength: 0)
                Text("\(todos.count { $0.status == .completed })/\(todos.count)").monospacedDigit()
            }
            .font(.caption)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(.regularMaterial, in: .capsule)
        }
        if !agent.queuedTurns.isEmpty {
            VStack(spacing: 4) {
                HStack {
                    Label("\(agent.queuedTurns.count) queued", systemImage: "clock")
                    Spacer()
                    if agent.queuedTurns.count > 1 {
                        Button("Merge") { agent.mergeQueuedTurns() }.foregroundStyle(theme.accent)
                    }
                }
                ForEach(agent.queuedTurns) { turn in
                    HStack {
                        if turn.text.isEmpty {
                            Text("Attachments (\(turn.attachments.count))")
                        } else {
                            Text(AgentPreset.displayText(turn.text)).lineLimit(2)
                        }
                        Spacer(minLength: 0)
                        Button("Send now", systemImage: "arrow.up.circle") { agent.sendQueuedTurnNow(id: turn.id) }
                            .foregroundStyle(theme.accent)
                            .help("Send now")
                        Button("Remove queued message", systemImage: "xmark") { agent.removeQueuedTurn(id: turn.id) }
                            .help("Remove queued message")
                    }
                    .labelStyle(.iconOnly)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(theme.toolChrome, in: .rect(cornerRadius: 7))
                }
            }
            .font(.caption)
            .buttonStyle(.plain)
            .accessibilityIdentifier("agent-composer-queue")
        }
    }
}
