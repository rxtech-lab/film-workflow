import MotionCore
import MotionEditor
import MotionSwiftUI
import SkiaKit
import SwiftUI

/// The MotionSwift editor for a graphic of the show. Double-click text to change it,
/// drag elements, and adjust colors and timing. Program keeps the version it has.
struct GraphicEditor: View {
    let desk: BroadcastDesk
    let graphic: BroadcastSource
    @Environment(\.dismiss) private var dismiss
    @State private var model: EditorModel?
    @State private var finishing = false

    var body: some View {
        content
            .interactiveDismissDisabled()
            .task { await open() }
    }

    #if os(macOS)
    // Its own bars: under a navigation title the editor's panels lose their top edge.
    private var content: some View {
        VStack(spacing: 0) {
            Text(graphic.name).font(.headline).lineLimit(1).padding(.horizontal, 20).frame(maxWidth: .infinity, minHeight: 44)
                .background(Color(nsColor: .windowBackgroundColor))
            Divider()
            editor
            // No Return shortcut: Return confirms a value in the inspector.
            DeskFormActions { done }
        }
        .frame(width: 1120, height: 780)
    }
    #else
    private var content: some View {
        NavigationStack {
            editor.navigationTitle(graphic.name).navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { done } }
        }
    }
    #endif

    private var editor: some View {
        Group {
            if let model { MotionEditorView(model: model) }
            else { ProgressView().controlSize(.large) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var done: some View {
        Button("Done") { finish() }
            .disabled(finishing).accessibilityIdentifier("broadcast.graphic.editor.done")
    }

    private func open() async {
        guard model == nil else { return }
        let folder = BroadcastGraphics.folder(of: graphic, in: desk.document)
        // The scaffold may be missing in a project that was copied by hand.
        try? RemotionRuntime.scaffold(at: folder, includeComposition: false)
        let editor = EditorModel(project: folder, entry: BroadcastMotion.entry, configuration: .init(scale: 1, backend: .gpu))
        if let app = desk.app(graphic.liveApp) {
            // Before the first answers, made-up ones show where the bars will go.
            let results = desk.audience.results[app.code]
            let data = results.map { $0.total > 0 ? $0 : app.sample } ?? app.sample
            if let props = try? LiveAppData.props(data) { try? editor.player.setProps(props) }
        }
        model = editor
        await editor.open(compositionID: "Main")
        editor.player.loops = false
        // Many graphics start empty and animate in. Open where the design is visible.
        if let length = editor.player.composition?.durationInFrames { editor.player.seek(to: length * 2 / 3) }
    }

    private func finish() {
        finishing = true
        Task {
            // The last edit is still being written while the editor says so.
            while model?.status == .saving { try? await Task.sleep(for: .milliseconds(20)) }
            do { try desk.reloadGraphic(graphic) }
            catch { desk.error = error.localizedDescription }
            dismiss()
        }
    }
}

/// Both desks use the same units and defaults for layer transforms.
struct BroadcastLayerAppearance: View {
    @Binding var layer: BroadcastSource

    var body: some View {
        LabeledContent("Opacity") {
            HStack {
                Slider(value: $layer.layerOpacity, in: 0...1)
                    .accessibilityLabel("Opacity")
                    .accessibilityIdentifier("broadcast.layer.opacity")
                Text(layer.layerOpacity, format: .percent.precision(.fractionLength(0)))
                    .monospacedDigit().frame(width: 50, alignment: .trailing)
            }
        }
        LabeledContent("Rotation") {
            HStack {
                Slider(value: $layer.angle, in: -180...180)
                    .accessibilityLabel("Rotation")
                    .accessibilityIdentifier("broadcast.layer.rotation")
                TextField("Rotation", value: $layer.angle, format: .number.precision(.fractionLength(0...1)))
                    .labelsHidden().multilineTextAlignment(.trailing).monospacedDigit().frame(width: 52)
                    #if os(iOS)
                    .keyboardType(.numbersAndPunctuation)
                    #endif
                Text(verbatim: "°")
            }
        }
    }
}
