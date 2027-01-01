import AppKit
import ScreenCaptureKit
import SwiftUI
import Testing
@testable import film_workflow

@MainActor
struct BroadcastTableTests {
    private let definition = #"""
        {"name":"Round standings","rankBy":"points","columns":[
          {"id":"team","label":"Team","kind":"choice","options":["Harbor","Canyon","Glacier"]},
          {"id":"points","label":"Points","kind":"number"},
          {"id":"finished","label":"Finished","kind":"boolean"},
          {"id":"note","label":"Host note","kind":"text"}
        ]}
        """#

    private func design(_ table: String, call: String = "live.table.save") throws -> LiveAppDraft {
        try LiveAppDesign.read("""
            ```json
            {"title":"Summit Cup","table":\(table)}
            ```
            ```html
            <button onclick='\(call)({team:"Harbor",points:80,finished:true,note:""})'>Save</button>
            ```
            """)
    }

    private func app() throws -> LiveApp {
        let draft = try design(definition)
        return LiveApp(id: "11111111-2222-3333", code: "abcd2345", url: "https://cut.flowcy.dev/live/abcd2345",
                       title: draft.title, status: .open, fields: draft.fields, table: draft.table)
    }

    @Test func validatesTableDesigns() throws {
        let draft = try design(definition)
        #expect(draft.fields.isEmpty && draft.table?.columns.count == 4)
        #expect(throws: LiveAppDesign.Invalid.self) { try design(definition, call: "live.submit") }
        for invalid in [
            definition.replacingOccurrences(of: #""rankBy":"points""#, with: #""rankBy":"note""#),
            definition.replacingOccurrences(of: #""id":"team""#, with: #""id":"points""#),
            definition.replacingOccurrences(of: "Glacier", with: "Harbor"),
            definition.replacingOccurrences(of: "finished", with: "__proto__"),
            #"{"name":"Empty","columns":[]}"#
        ] {
            #expect(throws: LiveAppDesign.Invalid.self) { try design(invalid) }
        }
        let entry = try app()
        #expect(try JSONDecoder().decode(LiveApp.self, from: JSONEncoder().encode(entry)) == entry)
        #expect(entry.isValid)
        let vote = try #require(LiveAppDraft.vote("Team?", options: ["A", "B"]))
        #expect(!String(decoding: try JSONEncoder().encode(vote), as: UTF8.self).contains(#""table""#))
    }

    @Test func graphicsReadOnlyPublicColumns() throws {
        let app = try app()
        let prompt = DirectorComposition.instructions(size: CGSize(width: 1280, height: 720), app: app)
        #expect(prompt.contains("points (number)") && !prompt.contains("Host note"))
        #expect(DirectorComposition(source: "live?.table?.rows", frames: 30).followsData)
        #expect(app.empty.table?.rows == [])
        let props = try LiveAppData.props(app.sample)
        #expect(props.contains(#""points":42"#) && props.contains(#""finished":true"#))
        #expect(!props.contains("note"))
    }

    @Test func ownerCanInspectPrivateEntries() async throws {
        let app = try app()
        let table = try #require(app.table)
        let api = LiveAppAPI(send: { method, path, body in
            #expect(method == "GET" && path == "apps/11111111-2222-3333/table/0" && body == nil)
            return Data(#"""
                {"total":5,"rows":[
                  {"team":"Glacier","points":98,"finished":true,"note":"Ready for the final"},
                  {"team":"Harbor","points":91,"finished":true,"note":"Second attempt"},
                  {"team":"Canyon","points":87.5,"finished":true,"note":""},
                  {"team":"Glacier","points":74,"finished":false,"note":"Two rounds left"},
                  {"team":"Canyon","points":65,"finished":false,"note":"One round left"}
                ]}
                """#.utf8)
        }, fetch: { _ in Issue.record("Private data requested through public results"); return Data() })
        let page = try await api.entries(app, offset: 0)
        #expect(page.rows.first?["note"] == .text("Ready for the final"))
        #expect(page.rows.last?["finished"] == .boolean(false))
        #expect(page.rows[2]["points"] == .number(87.5))

        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 800, height: 600),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Color.clear.sheet(isPresented: .constant(true)) {
            LiveAppTableSheet(app: app, table: table, api: api)
        })
        window.orderBack(nil)
        defer { window.close() }
        try await Task.sleep(for: .seconds(1))
        let sheet = try #require(window.attachedSheet)
        #expect(sheet.contentView != nil)
        guard ProcessInfo.processInfo.environment["RX_BROADCAST_CAPTURE"] != nil else { return }
        // The toolbar and its glass controls aren't drawn into a view bitmap.
        let content = try await SCShareableContent.currentProcess
        let target = try #require(content.windows.first { $0.windowID == sheet.windowNumber })
        let config = SCStreamConfiguration()
        config.width = Int(sheet.frame.width * sheet.backingScaleFactor)
        config.height = Int(sheet.frame.height * sheet.backingScaleFactor)
        config.ignoreShadowsSingleWindow = true
        config.showsCursor = false
        let image = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: target),
                                                               configuration: config)
        let data = try #require(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
        Attachment.record(data, named: "AudienceTable.png")
    }
}
