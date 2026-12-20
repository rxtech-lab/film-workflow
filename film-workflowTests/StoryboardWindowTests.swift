import AppKit
import AVFoundation
import ScreenCaptureKit
import SwiftData
import SwiftUI
import Testing
import VideoEditorCore
@testable import film_workflow

extension StoryboardTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["STORYBOARD_SCREENSHOTS"] != nil))
    func windowLifecycle() async throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["STORYBOARD_FIXTURES"]))
        let controller = ProjectDocumentController.shared
        let url = root.appendingPathComponent(UUID().uuidString + ".rxfilmstudio")
        let document = try controller.createDocument(at: url)
        let board = try StoryboardProject(name: "Window check " + UUID().uuidString)
        document.container.mainContext.insert(board)
        try document.container.mainContext.save()
        func windows(_ title: String) -> [NSWindow] {
            NSApp.windows.filter { $0.isVisible && $0.title.contains(title) }
        }
        func waitFor(_ condition: () -> Bool) async throws {
            for _ in 0..<100 {
                if condition() { return }
                try await Task.sleep(for: .milliseconds(50))
            }
            try #require(condition(), "Visible windows: \(NSApp.windows.filter(\.isVisible).map(\.title))")
        }
        controller.requestOpen(url)
        try await waitFor { !windows(document.displayName).isEmpty }
        let editor = try #require(windows(document.displayName).first)
        defer { if editor.isVisible { editor.close() } }
        func requestReview(keepSheet: Bool = false) async throws {
            document.storyboardIntent = .init(boardID: board.id, scenes: [], refine: true)
            try await waitFor { !windows(board.name).isEmpty && document.storyboardIntent == nil }
            try await Task.sleep(for: .milliseconds(300))
            for window in windows(board.name) where !keepSheet {
                if let sheet = window.attachedSheet { window.endSheet(sheet) }
            }
        }
        try await requestReview()
        let first = try #require(windows(board.name).first)
        editor.makeKeyAndOrderFront(nil)
        try await requestReview()
        #expect(windows(board.name) == [first])
        first.close()
        try await waitFor { windows(board.name).isEmpty }
        #expect(editor.isVisible && controller.document(for: url) === document)
        try await requestReview(keepSheet: true)
        let visibleBoards = document.storyboardWindows.allObjects.filter(\.isVisible)
        #expect(visibleBoards == windows(board.name))
        editor.close()
        try await waitFor { controller.document(for: url) == nil }
        #expect(windows(board.name).isEmpty)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["STORYBOARD_SCREENSHOTS"] != nil))
    func windowReview() async throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["STORYBOARD_FIXTURES"]))
        let folder = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["STORYBOARD_SCREENSHOTS"]))
        let doc = try ProjectDocument.create(at: root.appendingPathComponent(UUID().uuidString + ".rxfilmstudio"))
        let context = doc.container.mainContext
        let media = StoryboardMediaResolver(document: doc)
        var data = StoryboardBoard()
        data.brief = "A courier races through a seaside town to deliver a mysterious red parcel before the last ferry leaves."
        data.style = "Warm colors, hand-painted scenery, cinematic lighting"
        data.width = 960
        data.height = 540
        let names = ["Courier in yellow", "Route to the harbor", "Harbor at sunset", "Ferry departure"]
        let actions = ["Race down the quay with the red parcel.", "Trace the last mile to the docks.", "The ferry sounds its horn.", "The courier reaches the ferry."]
        let directions = ["Low tracking shot", "Overhead animation", "Wide shot", "Slow push in"]
        for (index, method) in StoryboardMethod.allCases.enumerated() {
            let jpg = root.appendingPathComponent("board\(index == 0 ? 1 : index).jpg")
            let reference = try doc.storage.copyImage(from: jpg)
            if index != 1 {
                let kind: StoryboardDesign.Kind = index == 0 ? .character : index == 2 ? .background : .item
                let version = StoryboardDesign.Version(description: actions[index], images: [reference])
                data.designs.append(.init(kind: kind, name: index == 3 ? "Red parcel" : names[index], versions: [version], approvedID: version.id))
            }
            let url = index == 0 ? jpg : root.appendingPathComponent("board\(index).mp4")
            var shot = StoryboardScene(title: names[index], frames: [120, 90, 150, 180][index])
            shot.action = actions[index]
            shot.camera = directions[index]
            shot.method = method
            let take: StoryboardTake
            if method == .remotion {
                let map = RemotionProject(name: "Harbor route")
                map.compositionWidth = data.width
                map.compositionHeight = data.height
                map.compositionFps = data.fps
                map.durationSeconds = 3
                map.compositionSource = """
                import {AbsoluteFill,useCurrentFrame} from 'remotion';
                export const COMPOSITION_WIDTH=960;
                export const COMPOSITION_HEIGHT=540;
                export const COMPOSITION_FPS=30;
                export const COMPOSITION_DURATION_IN_FRAMES=90;
                export const MyComposition = () => {
                  const t = Math.min(useCurrentFrame()/76,1);
                  const stops = [[155,346],[337,346],[337,198],[601,198],[601,270],[758,270]];
                  const p = Math.min(4,Math.floor(t*5)), k = t*5-p;
                  const [a,b]=stops[p], [c,d]=stops[p+1];
                  const x=a+(c-a)*k, y=b+(d-b)*k;
                  return <AbsoluteFill style={{backgroundColor:'#f6e4be',color:'#243953',fontFamily:'Helvetica',fontWeight:700}}>
                    {Array.from({length:54},(_,i)=><div key={i} style={{position:'absolute',left:(i%9)*86-43,top:Math.floor(i/9)*93-10,width:74,height:78,backgroundColor:'#ecd4a6',borderRadius:9}}/>)}
                    <div style={{position:'absolute',left:690,width:280,height:540,backgroundColor:'#85b9c1'}}/>
                    <div style={{position:'absolute',left:680,top:238,width:100,height:66,backgroundColor:'#f6e4be'}}/>
                    <div style={{position:'absolute',left:88,top:70,fontSize:34}}>The last ferry</div>
                    <div style={{position:'absolute',left:114,top:382,fontSize:25}}>TOWN</div>
                    <div style={{position:'absolute',left:718,top:155,fontSize:25}}>HARBOR</div>
                    {stops.slice(1).map(([x,y],i)=><div key={i} style={{position:'absolute',left:Math.min(x,stops[i][0])-5,top:Math.min(y,stops[i][1])-5,width:Math.abs(x-stops[i][0])+10,height:Math.abs(y-stops[i][1])+10,borderRadius:5,backgroundColor:'#347294'}}/>)}
                    <div style={{position:'absolute',left:x-20,top:y-20,width:40,height:40,borderRadius:20,backgroundColor:'#ca4738',border:'6px solid white'}}/>
                  </AbsoluteFill>
                }
                """
                context.insert(map)
                try RemotionCodeBuilder.writeComposition(project: map, source: map.compositionSource)
                shot.source.project = map.id
                take = try await media.render(shot, board: data, owner: UUID()) { _ in }
            } else if method == .sequence {
                let movie = try await media.preserve(url, name: "At the ferry")
                let source = SequenceProject(name: "Ferry departure")
                let clip = Clip(source: .init(id: DocumentMediaResolver.sourceID(.imported, movie.asset), kind: .video, displayName: "At the ferry"), start: 0, duration: 6, volume: 0)
                source.timeline = Timeline(id: source.id, width: data.width, height: data.height, fps: 30, tracks: [Track(kind: .video, name: "V1", clips: [clip])])
                context.insert(source)
                try context.save()
                shot.source.project = source.id
                take = try await media.render(shot, board: data, owner: UUID()) { _ in }
            } else {
                take = try await media.preserve(url, name: "v1", kind: index == 0 ? .image : .video)
            }
            shot.source.takes = [take]
            shot.select(take)
            if let entry = data.designs.last { shot.pins[entry.id] = entry.approvedID }
            if index < 2 {
                data.enqueue(.init(sceneID: shot.id, note: index == 0 ? "Lower the camera to street level." : "Make the route line red.", images: [reference]))
            }
            data.scenes.append(shot)
        }
        let project = try StoryboardProject(name: "The Last Ferry", board: data)
        context.insert(project)
        try context.save()
        let sequence = try await StoryboardAssemblyService.assemble(project, in: doc, snapshot: data)
        let catalog = (try? await BackendModelCatalog.shared.models()) ?? []
        let defaults = catalog.filter { $0.isPreferred && ["chat", "image", "video"].contains($0.capability) }
        print("Storyboard test host authenticated \(AuthManager.shared.isAuthenticated), available models \(catalog.count)")
        for model in defaults {
            print("Storyboard available default \(model.id) \(model.estimate?.pointsPerUnit ?? 0) per \(model.estimate?.unit ?? "unknown")")
        }
        for name in ["Designs", "Scenes", "Preview", "Queue", "Detail", "Refine", "Sequence", "Creation"] {
            let preview = StoryboardPreviewSession()
            if name == "Detail" { preview.frame = 223; preview.detail = data.scenes[2].id }
            if ["Preview", "Queue", "Refine"].contains(name) { preview.frame = 400 }
            let tab: BoardTab = name == "Designs" ? .designs : name == "Scenes" ? .scenes : .preview
            let state = EditorWindowState()
            state.select(sequence.libraryItemID)

            let workspace = StoryboardWorkspace(document: doc, project: project, tab: tab,
                panel: ["Queue", "Refine"].contains(name) ? .assistant : .inspector, preview: preview,
                refine: name == "Refine" ? "strip" + data.scenes[0].id.uuidString : nil)
            let view = Group {
                if name == "Sequence" || name == "Creation" { EditorWindowView(document: doc, state: state) }
                else { workspace }
            }
            .modelContainer(doc.container)
            .environment(\.projectDocument, doc)
            .environment(\.projectStorage, doc.storage)
            .environment(AgentController.shared)
            .preferredColorScheme(.dark)
            let size = NSSize(width: 1330, height: 890)
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .resizable, .closable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.title = project.name
            window.contentView = NSHostingView(rootView: view)
            window.setContentSize(size)
            window.center()
            window.makeKeyAndOrderFront(nil)
            defer { window.close() }
            if name == "Creation" {
                try await Task.sleep(for: .milliseconds(350))
                state.boardSheet = BoardSheet()
            }
            try await Task.sleep(for: .milliseconds(1000))
            try await captureBoard(window.attachedSheet ?? window, folder: folder, name: name)
            if name == "Refine" || name == "Creation" {
                for child in window.childWindows ?? [] where child.isVisible && child.frame.width > 260 {
                    try await captureBoard(child, folder: folder, name: name + "Panel")
                }
            }
        }
        let export = try await SequenceRenderService.render(sequence: sequence, document: doc, preset: .h264) { _ in }
        #expect(export.durationSeconds == 18)
        print("Storyboard review movie \(export.videoURL.path)")
        print("Storyboard review package \(doc.packageURL.path)")
        await doc.close()
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["STORYBOARD_LIBRARY_SAMPLE"] != nil))
    func libraryReview() async throws {
        NSApp.accessibilitySetValue(true, forAttribute: .init(rawValue: "AXEnhancedUserInterface"))
        let env = ProcessInfo.processInfo.environment
        let sample = URL(fileURLWithPath: try #require(env["STORYBOARD_LIBRARY_SAMPLE"]))
        let folder = URL(fileURLWithPath: try #require(env["STORYBOARD_LIBRARY_SHOTS"]))
        let doc = try ProjectDocument.open(sample)
        let context = doc.container.mainContext
        let project = try #require(context.fetch(FetchDescriptor<StoryboardProject>()).first)
        let index = LibraryIndex(imported: try context.fetch(FetchDescriptor<ImportedAsset>()), storyboards: [project])
        let cell = try #require(index.footage(for: project.libraryItemID).first)
        let state = EditorWindowState()
        state.select(project.libraryItemID)
        let view = EditorWindowView(document: doc, state: state)
            .modelContainer(doc.container)
            .environment(\.projectDocument, doc)
            .environment(\.projectStorage, doc.storage)
            .environment(AgentController.shared)
        let size = NSSize(width: 1380, height: 910)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .resizable, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = project.name
        window.contentView = NSHostingView(rootView: view)
        window.setContentSize(size)
        window.center()
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        try await Task.sleep(for: .seconds(2))
        #expect(state.footagePlayer.stageTimeline == cell.storyboard?.timeline)
        try await captureBoard(window, folder: folder, name: "Library")
        let content = try #require(window.contentView)
        let card = try #require(hostedAccessibilityDescendants(content).first {
            $0.accessibilityIdentifier() == "library.item.\(project.id.uuidString)"
        })
        let rect = card.accessibilityFrame()
        let point = CGPoint(x: rect.midX, y: rect.maxY - 32)
        let event = LibrarySwipeEvent()
        event.target = window
        event.position = window.convertPoint(fromScreen: point)
        NSApp.sendEvent(event)
        try await Task.sleep(for: .milliseconds(700))
        let skim = try #require(state.librarySkim)
        #expect(skim.cell.id == project.id)
        #expect(skim.time > 0 && skim.time <= project.board.seconds)
        try await captureBoard(window, folder: folder, name: "Skim")
        state.endFootageSkim()
        await doc.close()
    }

    private func captureBoard(_ window: NSWindow, folder: URL, name: String) async throws {
        let content = try await SCShareableContent.currentProcess
        let scWindow = try #require(content.windows.first { $0.windowID == window.windowNumber })
        let filter = SCContentFilter(desktopIndependentWindow: scWindow)
        let config = SCStreamConfiguration()
        config.width = Int(window.frame.width)
        config.height = Int(window.frame.height)
        config.ignoreShadowsSingleWindow = true
        config.showsCursor = false
        let rep: NSBitmapImageRep
        do {
            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            rep = NSBitmapImageRep(cgImage: image)
        } catch {
            let view = try #require(window.contentView)
            view.layoutSubtreeIfNeeded()
            rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: rep)
        }
        let data = try #require(rep.representation(using: .png, properties: [:]))
        try data.write(to: folder.appending(path: name + ".png"))
    }
}

/// A synthetic scroll event delivered only to the hosted test window.
private final class LibrarySwipeEvent: NSEvent, @unchecked Sendable {
    var target: NSWindow?
    var position: NSPoint = .zero
    override var type: NSEvent.EventType { .scrollWheel }
    override var window: NSWindow? { target }
    override var locationInWindow: NSPoint { position }
    override var scrollingDeltaX: CGFloat { 115 }
    override var scrollingDeltaY: CGFloat { 0 }
}
