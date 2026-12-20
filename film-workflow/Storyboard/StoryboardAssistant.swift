import SwiftData
import SwiftUI

extension StoryboardWorkspace {
    func batch(_ items: [StoryboardScene], requests: [StoryboardRefinement] = [], force: Bool = false) -> BoardBatch {
        var value = BoardBatch(snapshot: board, catalog: catalog)
        for item in items {
            value.add(item, request: requests.first { $0.sceneID == item.id }, force: force, storage: document.storage)
        }
        return value
    }

    func prepare(_ items: [StoryboardScene], requests: [StoryboardRefinement] = [], force: Bool = false) {
        route = .batch(batch(items, requests: requests, force: force))
    }

    func prepareDesign(_ design: StoryboardDesign, _ version: StoryboardDesign.Version) {
        route = .batch(BoardBatch(snapshot: board, design: design, version: version, catalog: catalog))
    }

    func plan(designs: Bool) {
        if !designs && (board.designs.isEmpty || board.designs.contains { $0.approved == nil }) {
            error = "Approve the world designs before planning scenes."
            return
        }
        route = .batch(BoardBatch(snapshot: board, instruction: message, isPlanningDesigns: designs, catalog: catalog))
    }

    var coordinator: StoryboardCoordinator { .init(document: document, project: project) }

    @ViewBuilder var assistant: some View {
        HStack {
            Label("Assistant", systemImage: "sparkles").font(.title2.bold())
            Spacer()
            Button("Open Agent") { open(id: AgentWindowID.value) }
        }
        if !AuthManager.shared.isAuthenticated {
            Text("Sign in to run AI requests. You can still edit the queue.").foregroundStyle(.secondary)
        }
        if !reply.isEmpty { Text(reply).textSelection(.enabled) }
        TextField("Describe changes to this film…", text: $message, axis: .vertical)
            .lineLimit(3...6).textFieldStyle(.roundedBorder)
        HStack {
            Button("Propose Designs") { plan(designs: true) }
            Button("Plan Scenes") { plan(designs: false) }
        }.controlSize(.small)
        Divider()
        Text("Refine Queue · \(board.queue.count)").font(.headline)
        if board.queue.isEmpty { Text("Right-click a scene and choose Refine…").foregroundStyle(.secondary) }
        ForEach(board.queue) { request in
            if let item = board.scenes.first(where: { $0.id == request.sceneID }) {
                VStack(alignment: .leading, spacing: 7) {
                    HStack {
                        BoardThumbnail(asset: asset(item)).frame(width: 54, height: 35)
                        Text(item.title).bold()
                        Spacer()
                        badge(item)
                    }
                    Text(request.note)
                    if let reason = batch([item], requests: [request]).blocked[item.id] { Text(reason).foregroundStyle(.orange).font(.caption) }
                    HStack {
                        Button("Edit…") { refine = request.id.uuidString }
                            .popover(isPresented: Binding(get: { refine == request.id.uuidString }, set: { if !$0 { refine = nil } })) {
                                BoardRefinePopover(scene: item, asset: asset(item), storage: document.storage, catalog: catalog, existing: request) { updated in
                                    edit { $0.enqueue(updated) }
                                }
                            }
                        Button("Remove", role: .destructive) { edit { $0.queue.removeAll { $0.id == request.id } } }
                    }.controlSize(.small)
                }.padding(10).background(.purple.opacity(0.12), in: .rect(cornerRadius: 8))
            }
        }
        Button("Send to Agent…", systemImage: "paperplane") {
            prepare(board.scenes.filter { queued($0) != nil }, requests: board.queue)
        }.disabled(board.queue.isEmpty || work != nil).buttonStyle(.borderedProminent)
        Divider()
        ForEach(board.jobs.suffix(12).reversed()) { job in
            if let item = board.scenes.first(where: { $0.id == job.sceneID }) {
                HStack {
                    Button(item.title) { select(item); panel = .inspector }
                    Spacer()
                    Text(job.state.rawValue.capitalized)
                }
                if let error = job.error { Text(error).font(.caption).foregroundStyle(.orange) }
                if job.state == .uncertain || job.state == .running {
                    Button("Check Existing Work") { recover(job) }.disabled(work != nil)
                    if work == nil {
                        Button("Resolve Interrupted Request…") { resolving = job }
                    }
                }
            }
        }
    }

    func recover(_ job: StoryboardJob) {
        run("Checking existing work") { try await coordinator.recover(job) { progress = $0 } }
    }

    func batchSheet(_ batch: BoardBatch) -> some View {
        let planModel = try? batch.model(batch.snapshot.director, capability: "chat")
        let imageModel = try? batch.model(batch.snapshot.imageModel, capability: "image")
        let planning = batch.instruction != nil
        let artwork = batch.design != nil
        let paid = planning || artwork || batch.entries.contains { !$0.model.isEmpty && $0.cached == nil }
        let eligible = planning ? planModel != nil : artwork ? imageModel != nil && planModel != nil : !batch.entries.isEmpty
        let enabled = eligible && (!paid || AuthManager.shared.isAuthenticated)
        let groups = Dictionary(grouping: batch.entries, by: \.group)
        return NavigationStack {
            List {
                if planning || artwork {
                    Section(artwork ? "Design alternative" : batch.isPlanningDesigns ? "Propose world designs" : "Plan scenes") {
                        Text(planModel ?? "Director unavailable. Check sign-in and Models.")
                        if let planModel { Text(batch.estimate(planModel)) }
                        if artwork {
                            Text(imageModel ?? "Image model unavailable.")
                            if let imageModel { Text(batch.estimate(imageModel)) }
                        }
                        Text(batch.instruction ?? batch.version?.description ?? "")
                    }
                }
                ForEach(groups.keys.sorted(), id: \.self) { key in
                    Section(key) {
                        ForEach(groups[key] ?? []) { entry in
                            Text(entry.scene.title).bold()
                            if entry.cached != nil { Text("Reuse previous take · no generation") }
                            else {
                                if !entry.model.isEmpty { Text(batch.estimate(entry.model)) }
                                if !entry.director.isEmpty && entry.director != entry.model {
                                    Text("Director · \(entry.director) · \(batch.estimate(entry.director))")
                                }
                                if entry.scene.method == .generate && entry.scene.source.video { Text("720p · \(entry.images.count) references") }
                                if let request = entry.request { Text(request.note) }
                            }
                        }
                    }
                }
                if !batch.blocked.isEmpty {
                    Section("Blocked · requests stay queued") {
                        ForEach(board.scenes.filter { batch.blocked[$0.id] != nil }) { item in
                            Text(item.title).bold()
                            Text(batch.blocked[item.id] ?? "").foregroundStyle(.orange)
                        }
                    }
                }
                if paid && !AuthManager.shared.isAuthenticated {
                    Text("Sign in to submit paid work.").foregroundStyle(.orange)
                }
                Text("AI work may consume credits. Results will be saved for review.").foregroundStyle(.secondary)
            }
            .navigationTitle("Review Production")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { route = nil } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Approve & Run") {
                        route = nil
                        run("Preparing production") {
                            guard board.revision == batch.snapshot.revision else { throw BoardError("The board changed. Review your requests again.") }
                            if planning || artwork {
                                reply = try await coordinator.plan(batch)
                                message = ""
                                tab = batch.isPlanningDesigns || artwork ? .designs : .scenes
                                if let design = batch.design {
                                    designID = design.id
                                    designVersion = board.designs.first { $0.id == design.id }?.versions.last?.id
                                }
                            } else {
                                try await coordinator.run(batch) { title, fraction in
                                    status = title
                                    progress = fraction
                                }
                            }
                        }
                    }.disabled(!enabled || work != nil)
                }
            }
        }.frame(width: 595, height: 490)
    }
}
