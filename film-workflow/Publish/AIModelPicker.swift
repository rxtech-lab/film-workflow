import SwiftUI

/// Picks an engine and model for one-shot writing or image work, and remembers it.
struct AIModelPicker: View {
    enum Purpose { case text, image }

    struct Section: Identifiable {
        let backend: AgentBackend
        let choices: [(choice: AIChoice, name: String)]
        var id: String { backend.rawValue }
    }

    let purpose: Purpose
    @Binding var selection: AIChoice?
    @State private var imageModels: [PickableModel] = []
    /// Read once: the keychain is slow, and only a custom endpoint needs it.
    @State private var config: AppConfig?

    private var memory: AIChoiceMemory { purpose == .text ? .text : .image }

    /// Engines that can answer right now. The rest are named underneath.
    private var sections: [Section] {
        let availability = AgentBackendAvailability.shared
        switch purpose {
        case .text:
            return PublishAI.textBackends.filter { availability.isConfigured($0, config: config) }.map { backend in
                let named = AgentModelCatalog.shared.options(for: backend).map { (AIChoice(backend, model: $0.id), $0.displayName) }
                // Flowcy has no default of its own once its list is known.
                return Section(backend: backend, choices: backend == .subscription && !named.isEmpty
                               ? named : [(AIChoice(backend), String(localized: "Default model"))] + named)
            }
        case .image:
            var result: [Section] = []
            if availability.executablePath(for: .codex) != nil {
                result.append(Section(backend: .codex, choices: [(AIChoice(.codex), String(localized: "Image tool"))]))
            }
            if !imageModels.isEmpty {
                result.append(Section(backend: .subscription, choices: imageModels.map { (AIChoice(.subscription, model: $0.id), $0.displayName) }))
            }
            return result
        }
    }

    private var label: String {
        guard let selection else { return String(localized: "Choose a model") }
        if purpose == .image, let name = imageModels.first(where: { $0.id == selection.model })?.displayName {
            return "\(selection.engine?.engineLabel ?? "") · \(name)"
        }
        return PublishAI.label(for: selection)
    }

    var body: some View {
        let sections = sections
        VStack(alignment: .leading, spacing: 4) {
            Menu {
                ForEach(sections) { section in
                    SwiftUI.Section(section.backend.engineLabel) {
                        ForEach(section.choices, id: \.choice) { item in
                            Toggle(item.name, isOn: Binding(get: { selection == item.choice }, set: { _ in selection = item.choice; memory.last = item.choice }))
                        }
                    }
                }
            } label: { Text(label).lineLimit(1) }
            .accessibilityIdentifier("publish.model")
            if sections.isEmpty {
                Text(purpose == .text ? "Sign in, or set up Claude Code or Codex in Settings › Agent."
                                      : "Sign in to use Flowcy’s image models, or set up Codex in Settings › Agent.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .task {
            switch purpose {
            case .text:
                await AgentModelCatalog.shared.loadCodexModels(forceRefresh: false)
                await AgentModelCatalog.shared.loadSubscriptionChatModels(forceRefresh: false)
            case .image:
                imageModels = (try? await BackendModelCatalog.shared.models(capability: .image)) ?? []
            }
            adopt()
            guard purpose == .text else { return }
            config = await Task.detached(priority: .userInitiated) { try? AppConfig.loadFromKeychain() }.value
            adopt()
        }
    }

    /// The remembered model if it still exists. Never quietly another one: a
    /// different engine can mean a different bill.
    private func adopt() {
        guard let last = memory.last, selection == nil || selection == last else { return }
        if sections.contains(where: { $0.choices.contains { $0.choice == last } }) { selection = last }
    }
}

/// The popover behind every Generate button.
struct GeneratePopover: View {
    let title: String
    let prompt: LocalizedStringKey
    let generate: (AIChoice, String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var choice: AIChoice? = AIChoiceMemory.text.last
    @State private var wish = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline)
            AIModelPicker(purpose: .text, selection: $choice)
            TextField("Instructions", text: $wish, prompt: Text(prompt), axis: .vertical)
                .lineLimit(2...5).labelsHidden().textFieldStyle(.roundedBorder)
            HStack {
                Spacer()
                Button("Generate", systemImage: "sparkles") {
                    guard let choice else { return }
                    generate(choice, wish.trimmingCharacters(in: .whitespacesAndNewlines))
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(choice == nil)
                .accessibilityIdentifier("publish.generate.confirm")
            }
        }
        .padding(16)
        .frame(width: 320)
    }
}

/// A sparkle button that opens a `GeneratePopover`.
struct FieldGenerateButton: View {
    let title: String
    let prompt: LocalizedStringKey
    var isDisabled = false
    let generate: (AIChoice, String) -> Void
    @State private var isOpen = false

    var body: some View {
        Button("Generate…", systemImage: "sparkles") { isOpen = true }
            .labelStyle(.iconOnly).buttonStyle(.borderless).disabled(isDisabled)
            .help(title)
            .accessibilityLabel(Text(title))
            .popover(isPresented: $isOpen, arrowEdge: .trailing) { GeneratePopover(title: title, prompt: prompt, generate: generate) }
    }
}
