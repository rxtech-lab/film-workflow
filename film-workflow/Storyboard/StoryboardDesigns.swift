import SwiftUI

extension StoryboardWorkspace {
    var designsGrid: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack {
                    Text("Designs").font(.largeTitle.bold())
                    Spacer()
                    Button("Propose Designs", systemImage: "sparkles") { plan(designs: true) }
                    Menu("New Design") {
                        ForEach(StoryboardDesign.Kind.allCases, id: \.self) { kind in
                            Button(kind.rawValue) { route = .design(.init(kind: kind, name: "")) }
                        }
                    }.fixedSize()
                }
                if !board.brief.isEmpty { Text(board.brief).foregroundStyle(.secondary).lineLimit(3) }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 265), spacing: 18, alignment: .top)], alignment: .leading, spacing: 22) {
                    ForEach(StoryboardDesign.Kind.allCases, id: \.self) { kind in
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Text(kind.rawValue).font(.title3.bold())
                                Button { route = .design(.init(kind: kind, name: "")) } label: { Image(systemName: "plus.circle") }
                                    .buttonStyle(.plain)
                            }
                            let entries = board.designs.filter { $0.kind == kind }
                            if entries.isEmpty { Divider() }
                            VStack(spacing: 15) {
                                ForEach(entries) { entry in
                                    let version = entry.approved ?? entry.versions.last
                                    VStack(alignment: .leading, spacing: 0) {
                                        BoardImage(url: version?.images.first.map(document.storage.absoluteURL(for:)))
                                            .frame(height: 210)
                                        HStack {
                                            Text(entry.name).font(.headline)
                                            Spacer()
                                            if entry.approved != nil { Image(systemName: "checkmark.seal.fill").foregroundStyle(.green) }
                                        }.padding(10)
                                        Text(version?.description ?? "").lineLimit(2).foregroundStyle(.secondary).padding([.horizontal, .bottom], 10)
                                    }
                                    .background(.white.opacity(0.06)).clipShape(.rect(cornerRadius: 10))
                                    .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(design?.id == entry.id ? Color.accentColor : .clear, lineWidth: 2) }
                                    .contentShape(Rectangle())
                                    .onTapGesture { designID = entry.id; designVersion = nil; panel = .inspector; expanded = true }
                                }
                            }
                        }
                    }
                }
            }.padding(22)
        }
    }

    func dependents(_ item: StoryboardDesign) -> String {
        let names = board.affected(by: item.id).map(\.title)
        return names.isEmpty ? "No dependent scenes." : names.joined(separator: ", ")
    }

    @ViewBuilder var designInspector: some View {
        if let design {
            Text(design.name).font(.title2.bold())
            let version = design.versions.first { $0.id == designVersion } ?? design.approved ?? design.versions.last
            Picker("Version", selection: Binding(get: { version?.id }, set: { designVersion = $0 })) {
                ForEach(Array(design.versions.enumerated()), id: \.element.id) { i, option in
                    Text("v\(i + 1)" + (design.approvedID == option.id ? " · Approved" : "")).tag(Optional(option.id))
                }
            }
            if let version {
                ForEach(version.images, id: \.self) { path in
                    BoardImage(url: document.storage.absoluteURL(for: path)).frame(height: 168).clipShape(.rect(cornerRadius: 8))
                }
                Text(version.description).textSelection(.enabled)
                Button(design.approvedID == version.id ? "Approved" : "Approve Version") {
                    edit { data in
                        if let i = data.designs.firstIndex(where: { $0.id == design.id }) { data.designs[i].approvedID = version.id }
                    }
                    if !board.affected(by: design.id).isEmpty { replacement = board.designs.first { $0.id == design.id } }
                }.disabled(design.approvedID == version.id).buttonStyle(.borderedProminent)
                Button("Generate Alternative…") { prepareDesign(design, version) }
            }
            Button("Edit Design…") { route = .design(design) }
            if design.kind == .character {
                Button("Add Appearance…") {
                    let initial = StoryboardDesign.Version(description: version?.description ?? "", images: version?.images ?? [])
                    route = .design(.init(kind: .character, name: design.name + " — ", characterID: design.characterID ?? design.id, versions: [initial]))
                }
                if let parent = design.characterID {
                    Text("Character · \(board.designs.first { $0.id == parent }?.name ?? "Removed")")
                }
            }
            Divider()
            Text("Used in").font(.headline)
            ForEach(board.affected(by: design.id)) { item in Button(item.title) { select(item) } }
            Button("Remove Design…", role: .destructive) { removingDesign = design }
                .disabled(board.designs.contains { $0.characterID == design.id })
        } else {
            Text("Design the world").font(.title2.bold())
            Text("Create a character, location, item or art direction. Approve versions to use them in your scenes.").foregroundStyle(.secondary)
        }
    }

    func regenerate(_ design: StoryboardDesign) {
        let ids = Set(board.affected(by: design.id).map(\.id))
        edit { data in
            for i in data.scenes.indices where ids.contains(data.scenes[i].id) { data.scenes[i].pins[design.id] = design.approvedID }
        }
        prepare(board.scenes.filter { ids.contains($0.id) && $0.method == .generate }, force: true)
    }

    @ViewBuilder func sheetBody(_ sheet: BoardRoute) -> some View {
        switch sheet {
        case .design(let item):
            BoardDesignEditor(item: item, selected: designVersion, storage: document.storage) { updated in
                edit { data in
                    if let index = data.designs.firstIndex(where: { $0.id == updated.id }) { data.designs[index] = updated }
                    else { data.designs.append(updated) }
                }
                designID = updated.id
                designVersion = updated.versions.last?.id
            }
        case .scene(let item):
            BoardSceneEditor(scene: item) { new in
                edit { $0.scenes.append(new) }
                select(new)
                panel = .inspector
            }
        case .defaults:
            BoardDefaults(board: board, catalog: catalog) { updated in
                edit {
                    $0.director = updated.director
                    $0.imageModel = updated.imageModel
                    $0.videoModel = updated.videoModel
                }
            }
        case .compare(let item):
            NavigationStack {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 16) {
                        ForEach(StoryboardMethod.allCases, id: \.self) { method in
                            ForEach(item.sources[method]?.takes ?? []) { take in
                                VStack {
                                    BoardComparison(asset: assets.first { $0.id == take.asset })
                                    Text("\(method.rawValue) · \(take.label)").lineLimit(1)
                                    if let note = take.request?.note { Text(note).font(.caption) }
                                    Button(item.selected?.id == take.id ? "Selected" : "Approve Version") {
                                        modify(item.id) { $0.select(take) }
                                        route = nil
                                    }.disabled(item.selected?.id == take.id)
                                }
                            }
                        }
                    }.padding()
                }.frame(maxHeight: .infinity).navigationTitle("Compare Versions")
                    .toolbar { Button("Done") { route = nil } }
            }.frame(width: 780, height: 580)
        case .history:
            NavigationStack {
                List(project.revisions) { snapshot in
                    if let data = try? JSONDecoder().decode(StoryboardBoard.self, from: snapshot.data) {
                        HStack {
                            Text(snapshot.date.formatted())
                            Text("\(data.scenes.count) scenes · \(data.designs.count) designs")
                            Spacer()
                            Button("Restore") {
                                do { try project.restore(data, undo: undo); route = nil }
                                catch { self.error = error.localizedDescription }
                            }
                        }
                    }
                }.navigationTitle("Revision History").toolbar { Button("Done") { route = nil } }
            }.frame(width: 550, height: 480)
        case .assembly:
            NavigationStack {
                List(board.scenes) { item in
                    HStack {
                        BoardThumbnail(asset: asset(item)).frame(width: 94, height: 54)
                        VStack(alignment: .leading) {
                            Text(item.title).font(.headline)
                            Text(issue(item) ?? item.selected?.label ?? "")
                            ForEach(review(item), id: \.self) { Text($0).foregroundStyle(.orange) }
                        }
                        Spacer()
                        badge(item)
                        Button("Review") { route = nil; enter(item) }
                    }
                }
                .navigationTitle("Create Video · \(time(board.timing.total))")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { route = nil } }
                    ToolbarItem(placement: .confirmationAction) {
                        let missing = board.scenes.filter { issue($0) != nil }
                        if missing.isEmpty { Button("Create Editable Sequence") { assemble(board) } }
                        else { Button("Review Production…") { prepare(missing) } }
                    }
                }
            }.frame(width: 740, height: 530)
        case .batch(let batch): batchSheet(batch)
        }
    }
}

private struct BoardDesignEditor: View {
    var item: StoryboardDesign
    var selected: UUID?
    var storage: ProjectStorage
    var save: (StoryboardDesign) -> Void
    @State private var name = ""
    @State private var draft = StoryboardDesign.Version(description: "")
    @Environment(\.dismiss) var dismiss
    var body: some View {
        NavigationStack {
            Form {
                TextField("Name", text: $name)
                TextField("Description", text: $draft.description, axis: .vertical).lineLimit(4...10)
                BoardImages(storage: storage, paths: $draft.images)
            }.formStyle(.grouped).frame(maxHeight: .infinity)
                .navigationTitle(item.kind.rawValue)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save") {
                            var next = item
                            next.name = name
                            if !next.versions.contains(draft) {
                                draft.id = UUID()
                                next.versions.append(draft)
                            }
                            save(next)
                            dismiss()
                        }.disabled(name.isEmpty)
                    }
                }
        }
        .frame(width: 500, height: 430)
        .onAppear {
            name = item.name
            draft = item.versions.first { $0.id == selected } ?? item.approved ?? item.versions.last ?? draft
        }
    }
}

private struct BoardSceneEditor: View {
    @State var scene: StoryboardScene
    var save: (StoryboardScene) -> Void
    @Environment(\.dismiss) var dismiss
    var body: some View {
        NavigationStack {
            Form {
                TextField("Title", text: $scene.title)
                TextField("Action", text: $scene.action, axis: .vertical).lineLimit(3...6)
                TextField("Camera", text: $scene.camera)
                TextField("Frames", value: $scene.frames, format: .number)
                Picker("Method", selection: $scene.method) {
                    ForEach(StoryboardMethod.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
            }.formStyle(.grouped).frame(maxHeight: .infinity).navigationTitle("New Scene")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Add Scene") {
                            scene.locks = [.title, .action, .camera, .frames, .method]
                            save(scene)
                            dismiss()
                        }.disabled(scene.frames < 1 || scene.title.isEmpty)
                    }
                }
        }.frame(width: 510, height: 420)
    }
}

private struct BoardDefaults: View {
    @State var board: StoryboardBoard
    let catalog: [PickableModel]
    var save: (StoryboardBoard) -> Void
    @Environment(\.dismiss) var dismiss
    var body: some View {
        NavigationStack {
            Form {
                BoardModelPicker(title: "Director", capability: "chat", catalog: catalog, model: $board.director)
                BoardModelPicker(title: "Image", capability: "image", catalog: catalog, model: $board.imageModel)
                BoardModelPicker(title: "Video", capability: "video", catalog: catalog, model: $board.videoModel)
                if catalog.isEmpty { Text("Sign in and connect to load available models.") }
            }.formStyle(.grouped).frame(maxHeight: .infinity).navigationTitle("Storyboard Models")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) { Button("Save") { save(board); dismiss() } }
                }
        }.frame(width: 480, height: 320)
    }
}
