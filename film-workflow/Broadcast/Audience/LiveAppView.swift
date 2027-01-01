import SwiftUI

/// The code of a link, drawn as vectors.
struct LiveAppCodeView: View {
    let url: String

    var body: some View {
        if let modules = LiveAppCode.modules(url) {
            Canvas { context, size in
                // A quiet zone of four modules, as scanners expect.
                let unit = min(size.width, size.height) / CGFloat(modules.count + 8)
                var path = Path()
                for (y, row) in modules.enumerated() {
                    for (x, dark) in row.enumerated() where dark {
                        path.addRect(CGRect(x: CGFloat(x + 4) * unit, y: CGFloat(y + 4) * unit, width: unit + 0.3, height: unit + 0.3))
                    }
                }
                context.fill(path, with: .color(.black))
            }
            .aspectRatio(1, contentMode: .fit)
            .background(.white, in: .rect(cornerRadius: 12))
            .accessibilityElement().accessibilityLabel("QR code for \(url)")
        }
    }
}

/// One audience app: its link, its results, and what the audience sees of it on air.
struct LiveAppDetail: View {
    let desk: BroadcastDesk
    let app: LiveApp
    @Environment(\.openURL) private var openURL
    @State private var copied = false
    @State private var working = false
    @State private var confirm: Confirmation?
    @State private var problem: String?
    @State private var showingRows = false

    private enum Confirmation { case reset, delete }

    var body: some View {
        Form {
            Section {
                LiveAppCodeView(url: app.url).frame(width: 168, height: 168).frame(maxWidth: .infinity)
                Text(app.url).font(.callout.monospaced()).textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                    .frame(maxWidth: .infinity)
                HStack {
                    Button(copied ? "Copied" : "Copy Link", systemImage: copied ? "checkmark" : "doc.on.doc", action: copy)
                        .accessibilityIdentifier("broadcast.audience.copy")
                    Spacer()
                    if let link = app.link { Button("Open", systemImage: "safari") { openURL(link) } }
                    #if os(iOS)
                    if let link = app.link { ShareLink(item: link).labelStyle(.iconOnly) }
                    #endif
                }
                .buttonStyle(.borderless)
            }
            Section {
                preview("Preview QR code", app.artwork?.code)
                preview("Preview results", app.artwork?.results)
            }
            Section("Results") { results }
            Section {
                Button(app.status == .open ? "Close Voting" : "Reopen Voting",
                       systemImage: app.status == .open ? "stop.circle" : "play.circle") {
                    run { try await desk.setStatus(app.status == .open ? .closed : .open, of: app) }
                }
                Button("Clear Answers", systemImage: "arrow.counterclockwise") { confirm = .reset }
                Button("Delete App", systemImage: "trash", role: .destructive) { confirm = .delete }
            }
            .buttonStyle(.borderless)
        }
        .formStyle(.grouped)
        .disabled(working)
        .sheet(isPresented: $showingRows) {
            if let table = app.table {
                LiveAppTableSheet(app: app, table: table, api: desk.audience.api)
            }
        }
        .sensoryFeedback(.selection, trigger: showingRows)
        .overlay { if working { ProgressView().padding(20).background(.regularMaterial, in: .rect(cornerRadius: 14)) } }
        .navigationTitle(app.title)
        .confirmationDialog(confirm == .delete ? "Delete this app?" : "Clear every answer?", isPresented: Binding(
            get: { confirm != nil }, set: { if !$0 { confirm = nil } }
        ), titleVisibility: .visible, presenting: confirm) { action in
            switch action {
            case .reset: Button("Clear Answers", role: .destructive) { run { try await desk.resetAnswers(of: app) } }
            case .delete: Button("Delete App", role: .destructive) { run { try await desk.deleteApp(app) } }
            }
        } message: { action in
            if action == .reset && app.table != nil {
                Text("All table rows and answers will be cleared. This can’t be undone.")
            } else {
                Text(action == .delete ? "The link and its QR code stop working. Graphics that show the results keep the last numbers."
                     : "Everyone can answer again. This can’t be undone.")
            }
        }
        .alert("Audience", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("OK") { problem = nil }
        } message: { Text(problem ?? "") }
        .sensoryFeedback(.success, trigger: copied) { _, new in new }
    }

    @ViewBuilder private var results: some View {
        if let table = app.table {
            Button { showingRows = true } label: {
                HStack {
                    Label(table.name, systemImage: "tablecells").lineLimit(1)
                    Spacer()
                    Text("View Table").font(.callout)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityIdentifier("broadcast.audience.table")
        }
        if let data = desk.audience.results[app.code] {
            LabeledContent("People", value: data.total, format: .number)
            ForEach(data.fields, id: \.id) { field in
                VStack(alignment: .leading, spacing: 8) {
                    Text(field.label).font(.subheadline.weight(.medium))
                    switch field.kind {
                    case .choice:
                        ForEach(field.options, id: \.id) { option in
                            ProgressView(value: min(1, max(0, option.share))) {
                                HStack {
                                    Text(option.label).lineLimit(1)
                                    Spacer()
                                    Text(option.count, format: .number).foregroundStyle(.secondary)
                                    Text(option.share, format: .percent.precision(.fractionLength(0)))
                                }.font(.callout.monospacedDigit())
                            }
                            .animation(.snappy, value: option.share)
                        }
                    case .rating:
                        Text("\(field.average, format: .number.precision(.fractionLength(1))) of 5 from \(field.total) answers")
                            .monospacedDigit().foregroundStyle(.secondary)
                    case .text:
                        NavigationLink(value: "\(app.code)/\(field.id)") {
                            Text("\(field.total) messages").foregroundStyle(.secondary)
                        }
                        .accessibilityIdentifier("broadcast.audience.messages")
                    }
                }.padding(.vertical, 2)
            }
        }
        if let issue = desk.audience.problems[app.code] {
            Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
        }
    }

    @ViewBuilder private func preview(_ title: LocalizedStringKey, _ id: UUID?) -> some View {
        if let graphic = desk.staged(id) {
            Toggle(title, isOn: Binding(get: { desk.isPreviewing(graphic.id) }, set: {
                desk.setPreview(graphic.id, visible: $0)
            }))
        }
    }

    private func copy() {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(app.url, forType: .string)
        #else
        UIPasteboard.general.string = app.url
        #endif
        copied = true
        Task {
            try? await Task.sleep(for: .seconds(2))
            copied = false
        }
    }

    private func run(_ work: @escaping () async throws -> Void) {
        working = true
        Task {
            defer { working = false }
            do { try await work() } catch { problem = error.localizedDescription }
        }
    }
}

/// Fetch private entries only while the operator is looking at them.
struct LiveAppTableSheet: View {
    let app: LiveApp
    let table: LiveAppTable
    let api: LiveAppAPI
    @Environment(\.dismiss) private var dismiss
    @State private var page: LiveAppRows?
    @State private var offset = 0
    @State private var request = UUID()
    @State private var error: String?

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if let page, !page.rows.isEmpty {
                    GeometryReader { layout in
                        grid(page, width: layout.size.width)
                    }
                    Divider()
                    HStack {
                        Button("Previous", systemImage: "chevron.left") { load(max(0, offset - 50)) }
                            .disabled(offset == 0)
                        Spacer()
                        Text("\(offset + 1)–\(offset + page.rows.count) of \(page.total)")
                            .monospacedDigit().foregroundStyle(.secondary)
                        Spacer()
                        Button("Next", systemImage: "chevron.right") { load(offset + page.rows.count) }
                            .disabled(offset + page.rows.count >= page.total)
                    }
                    .labelStyle(.iconOnly).padding()
                } else if let error {
                    ContentUnavailableView("Couldn’t load table", systemImage: "exclamationmark.triangle", description: Text(error))
                } else if page != nil {
                    ContentUnavailableView("No entries yet", systemImage: "tablecells", description: Text("Refresh after viewers submit their entries."))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay { if page == nil && error == nil { ProgressView() } }
            .navigationTitle(table.name)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("Refresh", systemImage: "arrow.clockwise") { load(0) }
                        .accessibilityIdentifier("broadcast.table.refresh")
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 520, idealWidth: 680, minHeight: 400, idealHeight: 500)
        #endif
        .sensoryFeedback(.selection, trigger: request)
        .task(id: request) {
            do {
                let result = try await api.entries(app, offset: offset)
                guard !Task.isCancelled else { return }
                if result.rows.isEmpty && offset > 0 { load(0) }
                else { page = result }
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }

    private func load(_ start: Int) {
        page = nil
        error = nil
        offset = start
        request = UUID()
    }

    private func grid(_ page: LiveAppRows, width: CGFloat) -> some View {
        let units = table.columns.reduce(CGFloat.zero) { $0 + ($1.kind == .text ? 2 : 1) }
        let unit = max(82, (width - 32 - 42 - 18 * CGFloat(table.columns.count)) / max(1, units))
        func columnWidth(_ column: LiveAppTable.Column) -> CGFloat {
            column.kind == .text ? unit * 2 : unit
        }
        return ScrollView([.horizontal, .vertical]) {
            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 0) {
                GridRow {
                    Text("#").frame(width: 42, alignment: .leading)
                    ForEach(table.columns) { column in
                        HStack(spacing: 5) {
                            Text(column.label)
                            if column.kind == .text {
                                Image(systemName: "lock.fill").accessibilityLabel("Private")
                            } else if column.id == table.rankBy {
                                Image(systemName: "arrow.down").accessibilityLabel("Highest first")
                            }
                        }.frame(width: columnWidth(column), alignment: .leading)
                    }
                }
                .font(.subheadline.weight(.semibold)).foregroundStyle(.secondary).padding(.vertical, 12)
                ForEach(page.rows.indices, id: \.self) { index in
                    Divider().gridCellUnsizedAxes(.horizontal)
                    GridRow {
                        Text(verbatim: "\(offset + index + 1)").foregroundStyle(.secondary)
                        ForEach(table.columns) { column in
                            cell(page.rows[index][column.id])
                                .frame(width: columnWidth(column), alignment: .leading)
                        }
                    }.padding(.vertical, 10)
                }
            }
            .textSelection(.enabled).monospacedDigit().padding(.horizontal, 16)
        }
        .accessibilityIdentifier("broadcast.table.rows")
    }

    @ViewBuilder private func cell(_ value: LiveAppRows.Cell?) -> some View {
        switch value {
        case .number(let score): Text(score, format: .number)
        case .boolean(let flag): Text(flag ? "Yes" : "No")
        case .text(let text): Text(verbatim: text.isEmpty ? "—" : text).fixedSize(horizontal: false, vertical: true)
        case nil: Text("—")
        }
    }
}

/// The apps of this show. A new one opens by itself, so its link is one click away.
struct LiveAppList: View {
    let desk: BroadcastDesk
    var create: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var path: [String] = []

    private var newAppTitle: LocalizedStringKey {
        #if os(macOS)
        "New Audience App"
        #else
        "New Vote"
        #endif
    }

    var body: some View {
        NavigationStack(path: $path) {
            List(desk.show.apps?.reversed() ?? []) { app in
                NavigationLink(value: app.code) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(app.title).lineLimit(1)
                        Text(app.status == .open ? "Open · \(desk.audience.results[app.code]?.total ?? 0) people" : "Closed")
                            .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                    }
                }
            }
            .overlay {
                if desk.show.apps?.isEmpty != false {
                    ContentUnavailableView {
                        Label("No audience apps", systemImage: "qrcode")
                    } description: {
                        #if os(macOS)
                        Text("Start a vote or ask your drawing agent to design a page with a data table.")
                        #else
                        Text("Start a vote for your audience.")
                        #endif
                    } actions: { Button(newAppTitle, action: create) }
                }
            }
            .navigationTitle("Audience")
            .toolbar {
                #if os(iOS)
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                #endif
                ToolbarItem(placement: .primaryAction) {
                    Button(newAppTitle, systemImage: "plus", action: create).accessibilityIdentifier("broadcast.audience.new")
                }
            }
            .navigationDestination(for: String.self) { value in
                // A code opens an app; "code/field" opens what people wrote there.
                let parts = value.split(separator: "/", maxSplits: 1).map(String.init)
                if let app = desk.app(parts[0]) {
                    if parts.count == 2, let field = app.fields.first(where: { $0.id == parts[1] }) {
                        LiveAppMessages(desk: desk, app: app, field: field)
                    } else { LiveAppDetail(desk: desk, app: app) }
                }
                else { ContentUnavailableView("App deleted", systemImage: "trash") }
            }
        }
        .onAppear(perform: announce)
        .onChange(of: desk.announced?.id) { announce() }
        .onChange(of: desk.show.apps?.map(\.code)) { _, codes in path.removeAll { value in codes?.contains { value == $0 || value.hasPrefix($0 + "/") } != true } }
    }

    private func announce() {
        guard let app = desk.announced else { return }
        path = [app.code]
        desk.announced = nil
    }
}

/// What the audience wrote. It is never put on air by itself.
struct LiveAppMessages: View {
    let desk: BroadcastDesk
    let app: LiveApp
    let field: LiveAppField
    @State private var messages: [LiveAppMessage]?
    @State private var problem: String?

    var body: some View {
        List(Array((messages ?? []).enumerated()), id: \.offset) { _, message in
            VStack(alignment: .leading, spacing: 3) {
                Text(message.text).textSelection(.enabled)
                if let date = message.date {
                    Text(date, format: .dateTime.hour().minute()).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .overlay {
            if let problem {
                ContentUnavailableView("Couldn’t load messages", systemImage: "exclamationmark.triangle", description: Text(problem))
            } else if messages == nil {
                ProgressView()
            } else if messages?.isEmpty == true {
                ContentUnavailableView("No messages yet", systemImage: "text.bubble", description: Text("Only you can see what people write."))
            }
        }
        .navigationTitle(field.label)
        // Loads again when the count changes, so nothing is fetched while nobody writes.
        .task(id: desk.audience.results[app.code]?.fields.first { $0.id == field.id }?.total) {
            do {
                messages = try await desk.audience.api.messages(app).filter { $0.fieldId == field.id }
                problem = nil
            } catch {
                if !Task.isCancelled, messages == nil { problem = error.localizedDescription }
            }
        }
    }
}

/// The fields of a new vote, shared by the Mac and mobile sheets.
struct LiveAppFields: View {
    struct Draft {
        var question = ""
        var options = ["", ""]
        /// Describes a page for the agent to design instead.
        var brief = ""
        var custom = false

        var vote: LiveAppDraft? { LiveAppDraft.vote(question, options: options) }
        var name: String { String(question.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80)) }
        var isReady: Bool {
            custom ? !name.isEmpty && (1...2400).contains(brief.trimmingCharacters(in: .whitespacesAndNewlines).count) : vote != nil
        }
    }

    @Binding var draft: Draft
    var canDesign = false

    var body: some View {
        if canDesign {
            Picker("Page", selection: $draft.custom) {
                Text("Vote").tag(false)
                Text("Designed Page").tag(true)
            }.pickerStyle(.segmented).labelsHidden()
        }
        if draft.custom {
            Section {
                TextField("Title", text: $draft.question, prompt: Text("Guess the score"))
                TextField("Description", text: $draft.brief,
                          prompt: Text("Ask for the final score of both teams, with a big slider for each."), axis: .vertical)
                    .lineLimit(4...8)
            } footer: {
                Text("Ask for a data table, such as team scores. Each browser can save one row. Numbers, choices and yes/no values are public. Only you see written messages.")
            }
        } else {
            Section {
                TextField("Question", text: $draft.question, prompt: Text("Which map next?"))
                    .accessibilityIdentifier("broadcast.audience.question")
            }
            Section("Choices") {
                ForEach(draft.options.indices, id: \.self) { index in
                    HStack {
                        TextField("Choice \(index + 1)", text: Binding(
                            get: { draft.options.indices.contains(index) ? draft.options[index] : "" },
                            set: { if draft.options.indices.contains(index) { draft.options[index] = $0 } }
                        ))
                        if draft.options.count > 2 {
                            Button("Remove choice", systemImage: "minus.circle") { draft.options.remove(at: index) }
                                .labelStyle(.iconOnly).buttonStyle(.borderless)
                        }
                    }
                }
                if draft.options.count < LiveAppDraft.maximumOptions {
                    Button("Add Choice", systemImage: "plus") { draft.options.append("") }.buttonStyle(.borderless)
                }
            }
        }
    }
}

/// The director needs a decision. Tap an answer, write one, or skip.
struct DirectorQuestionView: View {
    let desk: BroadcastDesk
    let question: DirectorQuestion
    var done: () -> Void
    @State private var answer = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("The director asks", systemImage: "sparkles").font(.subheadline).foregroundStyle(.secondary)
            Text(question.text).font(.title3.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
            if !question.options.isEmpty {
                VStack(spacing: 6) {
                    ForEach(question.options, id: \.self) { option in
                        Button { send(option) } label: { Text(option).frame(maxWidth: .infinity).padding(.vertical, 3) }
                    }
                }
            }
            HStack {
                TextField("Your answer", text: $answer).textFieldStyle(.roundedBorder)
                    .onSubmit { send(answer) }
                    .accessibilityIdentifier("broadcast.director.answer")
                Button("Send") { send(answer) }
                    .buttonStyle(.borderedProminent)
                    .disabled(answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            HStack {
                Text("Only you can see this.").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Skip") { desk.director.skipQuestion(); done() }.buttonStyle(.borderless)
                    .accessibilityIdentifier("broadcast.director.skip")
            }
        }
        .buttonStyle(.bordered)
        .padding(18)
        .sensoryFeedback(.impact, trigger: question.id)
    }

    private func send(_ text: String) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        desk.answer(text)
        done()
    }
}
