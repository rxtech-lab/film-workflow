import SwiftUI
import VideoEditorCore

/// The details form, drawn from the schema the server describes.
struct PublishDetailsView: View {
    @Bindable var draft: PublishDraft
    let editThumbnail: () -> Void
    let changeChannel: () -> Void
    @State private var fillingAll = false
    @State private var makingThumbnail = false

    var body: some View {
        Group {
            if let schema = draft.schema {
                form(schema)
            } else if let error = draft.loadError {
                PublishLoadError(message: error) { Task { await draft.load() } }
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task { await draft.load() }
        .statusOverlay(draft.status ?? draft.studio?.status, cancel: draft.cancelWork)
        .alert("That didn’t work", isPresented: Binding(get: { message != nil }, set: { if !$0 { draft.error = nil; draft.studio?.error = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(message ?? "") }
    }

    private var message: String? { draft.error ?? draft.studio?.error }

    private func form(_ schema: PublishFormSchema) -> some View {
        Form {
            Section {
                LabeledContent {
                    Button("Change…", action: changeChannel).disabled(draft.isBusy)
                } label: {
                    Label(draft.account.title, systemImage: SocialPlatform.symbol(for: draft.account.platform))
                }
                if !draft.writableFields.isEmpty {
                    LabeledContent {
                        Button("Autofill…", systemImage: "sparkles") { fillingAll = true }
                            .disabled(draft.isBusy)
                            .accessibilityIdentifier("publish.autofill")
                            .popover(isPresented: $fillingAll, arrowEdge: .trailing) {
                                GeneratePopover(title: String(localized: "Autofill the details"), prompt: "Anything it should mention? (optional)") {
                                    draft.generateAll(choice: $0, wish: $1)
                                }
                            }
                    } label: {
                        Text("Let AI fill in the details")
                        Text("Written from what happens in the video and how your earlier ones did.")
                    }
                }
            }
            ForEach(schema.fields, id: \.id) { field in
                Section { row(field.id, field.schema, required: schema.required.contains(field.id)) }
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Fields

    @ViewBuilder
    private func row(_ id: String, _ field: PublishFieldSchema, required: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            switch field.control {
            case .image:
                heading(id, field)
                thumbnail
            case .text:
                heading(id, field)
                TextField(field.title, text: text(id), axis: .vertical).lineLimit(1...3).labelsHidden().textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.leading)
            case .multiline:
                heading(id, field)
                TextEditor(text: text(id)).font(.body).frame(minHeight: 110, maxHeight: 220).scrollContentBackground(.hidden)
                    .padding(6).background(.background, in: RoundedRectangle(cornerRadius: 6))
                    .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(.separator) }
                    .accessibilityLabel(field.title)
            case .tags:
                heading(id, field)
                TagField(tags: Binding(get: { if case .list(let list)? = draft.values[id] { list } else { [] } }, set: { draft.edit(id, .list($0)) }))
                    .accessibilityLabel(field.title)
            case .select:
                HStack {
                    Picker(field.title, selection: text(id)) {
                        ForEach(field.options ?? [], id: \.value) { Text($0.title).tag($0.value) }
                    }
                    tools(id, field)
                }
            case .toggle:
                HStack {
                    Toggle(isOn: Binding(get: { draft.values[id] == .flag(true) }, set: { draft.edit(id, .flag($0)) })) {
                        Text(field.title)
                        if let help = field.description { Text(help) }
                    }
                    tools(id, field)
                }
            }
            if draft.showsProblems || draft.values[id] != nil, let problem = field.problem(with: draft.values[id], required: required && draft.showsProblems),
               field.control != .image {
                Label(problem, systemImage: "exclamationmark.circle").font(.caption).foregroundStyle(.red)
            }
        }
        .disabled(draft.status != nil)
        .accessibilityIdentifier("publish.field.\(id)")
    }

    private func heading(_ id: String, _ field: PublishFieldSchema) -> some View {
        HStack(spacing: 8) {
            Text(field.title).fontWeight(.medium)
            if let limit = field.maxLength, field.control == .text {
                Text("\((draft.values[id]?.text ?? "").utf16.count)/\(limit)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            Spacer()
            tools(id, field)
        }
    }

    @ViewBuilder
    private func tools(_ id: String, _ field: PublishFieldSchema) -> some View {
        if draft.replaced[id] != nil {
            Button("Undo", systemImage: "arrow.uturn.backward") { draft.restore(id) }
                .labelStyle(.iconOnly).buttonStyle(.borderless).help("Go back to what this said before")
        }
        if field.generate == "text" {
            FieldGenerateButton(title: String(localized: "Generate \(field.title)"), prompt: "Anything to keep in mind? (optional)", isDisabled: draft.isBusy) {
                draft.generate([id], choice: $0, wish: $1)
            }
        } else if field.generate == "image", let studio = draft.studio {
            Button("Generate…", systemImage: "sparkles") { makingThumbnail = true }
                .labelStyle(.iconOnly).buttonStyle(.borderless).disabled(draft.isBusy).help("Make a thumbnail")
                .accessibilityIdentifier("publish.thumbnail.generate")
                .popover(isPresented: $makingThumbnail, arrowEdge: .trailing) { ThumbnailPopover(draft: draft, studio: studio) }
        }
    }

    private func text(_ id: String) -> Binding<String> {
        Binding(get: { draft.values[id]?.text ?? "" }, set: { draft.edit(id, .text($0)) })
    }

    @ViewBuilder
    private var thumbnail: some View {
        if let studio = draft.studio {
            HStack(alignment: .bottom, spacing: 14) {
                Color.secondary.opacity(0.12)
                    .aspectRatio(16 / 9, contentMode: .fit)
                    .frame(width: 280)
                    .overlay {
                        if let image = studio.image {
                            Image(decorative: image, scale: 1).resizable().scaledToFill()
                        } else {
                            VStack(spacing: 6) {
                                Image(systemName: "photo").font(.title2)
                                Text("A frame is picked for you if you leave this empty.").font(.caption).multilineTextAlignment(.center)
                            }
                            .foregroundStyle(.secondary).padding(12)
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                VStack(alignment: .leading, spacing: 8) {
                    Button(studio.image == nil ? "Choose a Frame…" : "Edit Thumbnail…", action: editThumbnail)
                        .accessibilityIdentifier("publish.thumbnail.edit")
                    if studio.image != nil { Button("Remove", role: .destructive) { studio.clear() } }
                }
                .disabled(draft.isBusy)
            }
        }
    }
}

/// Tags as text separated by commas. The list follows what is typed, and the
/// text is only rewritten when the list changes from outside.
struct TagField: View {
    @Binding var tags: [String]
    @State private var text = ""

    static func parse(_ text: String) -> [String] {
        text.split(whereSeparator: { ",，、\n".contains($0) }).map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "# \t")) }.filter { !$0.isEmpty }
    }

    var body: some View {
        TextField("Tags", text: $text, prompt: Text("Separate tags with commas"), axis: .vertical)
            .labelsHidden().lineLimit(1...4).textFieldStyle(.roundedBorder).multilineTextAlignment(.leading)
            .onAppear { text = tags.joined(separator: ", ") }
            .onChange(of: text) { let parsed = Self.parse(text); if parsed != tags { tags = parsed } }
            .onChange(of: tags) { if Self.parse(text) != tags { text = tags.joined(separator: ", ") } }
    }
}

/// Make a thumbnail in one go: pick where the picture comes from, and whether
/// a model lays a title over it.
struct ThumbnailPopover: View {
    enum Origin: Hashable { case video, model }

    let draft: PublishDraft
    let studio: ThumbnailStudio
    @Environment(\.dismiss) private var dismiss
    @State private var origin: Origin = .video
    @State private var text: AIChoice? = AIChoiceMemory.text.last
    @State private var image: AIChoice? = AIChoiceMemory.image.last
    @State private var prompt = ""
    @State private var designs = true

    private var isReady: Bool {
        switch origin {
        case .video: text != nil
        case .model: image != nil && !prompt.trimmingCharacters(in: .whitespaces).isEmpty && (!designs || text != nil)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Make a Thumbnail").font(.headline)
            Picker("Picture", selection: $origin) {
                Text("Best Frame").tag(Origin.video)
                Text("Generated Image").tag(Origin.model)
            }
            .pickerStyle(.segmented).labelsHidden()
            if origin == .model {
                AIModelPicker(purpose: .image, selection: $image)
                TextField("Prompt", text: $prompt, prompt: Text("Describe the picture"), axis: .vertical).lineLimit(2...5).labelsHidden().textFieldStyle(.roundedBorder)
            }
            Toggle("Add a designed title", isOn: $designs)
            if origin == .video || designs {
                LabeledContent(origin == .video ? "Chosen by" : "Designed by") { AIModelPicker(purpose: .text, selection: $text) }
            }
            HStack {
                Spacer()
                Button("Generate", systemImage: "sparkles") { run(); dismiss() }
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(!isReady)
            }
        }
        .padding(16)
        .frame(width: 340)
    }

    private func run() {
        let origin = origin, text = text, image = image, prompt = prompt, designs = designs
        Task {
            let context = await draft.context()
            switch origin {
            case .video: if let text { studio.useBestFrame(text, context: context) }
            case .model: if let image { studio.generate(image, prompt: prompt, usingCurrentImage: false) }
            }
            await studio.finish()
            guard designs, let text, studio.error == nil, studio.image != nil else { return }
            studio.design(text, instruction: "", context: context)
        }
    }
}
