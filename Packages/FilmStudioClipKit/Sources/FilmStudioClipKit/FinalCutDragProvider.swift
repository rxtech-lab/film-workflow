import AppKit
import SwiftUI

/// Overlay a non-interactive preview or drag label for a validated movie.
public struct FinalCutDragSource: NSViewRepresentable {
    private let url: URL
    private let name: String
    private let metadata: MovieMetadata
    private let onError: @MainActor @Sendable (Error) -> Void

    public init(
        url: URL, name: String, metadata: MovieMetadata,
        onError: @escaping @MainActor @Sendable (Error) -> Void
    ) {
        self.url = url
        self.name = name
        self.metadata = metadata
        self.onError = onError
    }

    public func makeNSView(context: Context) -> NSView {
        Handle(frame: .zero)
    }

    public func updateNSView(_ nsView: NSView, context: Context) {
        (nsView as? Handle)?.source = self
    }

    private final class Handle: NSView, NSDraggingSource {
        var source: FinalCutDragSource?
        private var origin: NSPoint?

        override func resetCursorRects() {
            addCursorRect(bounds, cursor: .openHand)
        }

        override func mouseDown(with event: NSEvent) {
            origin = event.locationInWindow
        }

        override func mouseDragged(with event: NSEvent) {
            guard let source, let start = origin else { return }
            let point = event.locationInWindow
            guard hypot(point.x - start.x, point.y - start.y) >= 3 else { return }
            origin = nil
            do {
                let item = try FinalCutDragProvider.item(
                    url: source.url, name: source.name, metadata: source.metadata, onError: source.onError
                )
                let drag = NSDraggingItem(pasteboardWriter: item)
                let anchor = convert(point, from: nil)
                let image = NSImage(systemSymbolName: "film.stack", accessibilityDescription: source.name)
                drag.setDraggingFrame(NSRect(x: anchor.x - 20, y: anchor.y - 16, width: 40, height: 32), contents: image)
                beginDraggingSession(with: [drag], event: event, source: self)
            } catch {
                source.onError(error)
            }
        }

        func draggingSession(
            _ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext
        ) -> NSDragOperation {
            .copy
        }
    }
}

final class FinalCutDragProvider: NSObject, NSPasteboardItemDataProvider {
    // Advertise version-specific types only after validating each release in Final Cut Pro.
    static let type = NSPasteboard.PasteboardType("com.apple.finalcutpro.xml")
    private let provide: () throws -> Data
    private let onError: @MainActor @Sendable (Error) -> Void

    static func item(
        url: URL, name: String, metadata: MovieMetadata,
        onError: @escaping @MainActor @Sendable (Error) -> Void
    ) throws -> NSPasteboardItem {
        try FCPXMLWriter.checkMedia(url)
        let provider = FinalCutDragProvider(onError: onError) {
            try FCPXMLWriter.data(url: url, name: name, metadata: metadata)
        }
        let item = NSPasteboardItem()
        guard item.setDataProvider(provider, forTypes: [type]) else { throw CocoaError(.fileWriteUnknown) }
        return item
    }

    private init(onError: @escaping @MainActor @Sendable (Error) -> Void, provide: @escaping () throws -> Data) {
        self.onError = onError
        self.provide = provide
    }

    func pasteboard(
        _ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType
    ) {
        guard type == Self.type else { return }
        do {
            guard item.setData(try provide(), forType: type) else { throw CocoaError(.fileWriteUnknown) }
        } catch {
            Task { @MainActor [onError] in onError(error) }
        }
    }
}
