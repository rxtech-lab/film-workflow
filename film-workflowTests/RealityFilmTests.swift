import AppKit
import SwiftUI
import XCTest
@testable import film_workflow

@MainActor
final class RealityFilmTests: XCTestCase {
    func testCreationSheet() async throws {
        for engine in [BlenderCreationSheet.Engine.blender, .realityKit] {
            let sheet = BlenderCreationSheet(sequence: nil, groupID: nil, engine: engine) { _ in }
            let host = NSHostingView(rootView: sheet.background(Color(nsColor: .windowBackgroundColor)))
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { window.close() }
            window.orderBack(nil)
            try await Task.sleep(for: .seconds(1))
            host.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(host.bounds.height, 450)
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let attachment = XCTAttachment(data: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])),
                                          uniformTypeIdentifier: "public.png")
            attachment.name = String(describing: engine)
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }
}
