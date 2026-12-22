import AppKit
import FilmCoreProtocol
import Foundation
import RxAuthSwift
import SwiftData
import VideoEditorCore

@MainActor
protocol FilmDocumentSession: AnyObject {
    func call(_ method: String, params: [String: JSONValue]) async throws -> JSONValue
    func previewRevision(for id: UUID) -> Int
    func submitTimeline(sequenceID: UUID, previous: Timeline, next: Timeline,
                        accepted: @escaping @MainActor (Timeline) -> Void)
    func observeRender(sequenceID: UUID, onProgress: @escaping @MainActor (Double) -> Void) -> () -> Void
    func observeJob(footageID: UUID, onProgress: @escaping @MainActor (Double) -> Void) -> () -> Void
}

/// The editor retains observable model identities in memory. Only the
/// subprocess has a persistent container. External changes do not call
/// editTimeline, so they never create entries on the native undo stack.
@MainActor @Observable
final class RemoteFilmDocumentSession: FilmDocumentSession {
    typealias Params = [String: JSONValue]
    private let client: FilmCoreClient
    private let context: ModelContext
    private let film: URL
    @ObservationIgnored private var staging: FilmMediaStaging
    @ObservationIgnored private var baseline: DocumentSnapshot
    @ObservationIgnored private var clientID: String
    @ObservationIgnored private var events: Task<Void, Never>?
    @ObservationIgnored private var saves: NSObjectProtocol?
    @ObservationIgnored private var applying = false
    @ObservationIgnored private var closed = false
    @ObservationIgnored private var writes: Task<Void, Never>?
    @ObservationIgnored private var progress: [UUID: (String, UUID, @MainActor (Double) -> Void)] = [:]
    @ObservationIgnored private var queuedLayout: JSONValue?
    @ObservationIgnored private var drafts: FilmRecords = [:]
    @ObservationIgnored private var pendingTimelines: [String: [Timeline]] = [:]
    private var previews: [String: Int]
    private var generation = 0
    private(set) var error: String?
    private(set) var changeCount = 0
    var hasConflict: Bool { !drafts.isEmpty || !staging.conflicts.isEmpty }

    static func parameters() -> Params {
        ["auth": .object(["mode": .string("host")]), "flowcyBaseURL": .string(BackendConfig.flowcyBaseURL.absoluteString),
         "models": .object(AppConfig.modelPreferences.coreModels.mapValues(JSONValue.string))]
    }

    init(client: FilmCoreClient, initial: FilmCoreClient.InitialState, staging: FilmMediaStaging,
         context: ModelContext) throws {
        self.client = client
        self.film = staging.package
        self.staging = staging
        self.context = context
        baseline = initial.snapshot
        previews = initial.snapshot.previewRevisions
        clientID = initial.clientID
        try FilmTable.reconcile(.init(from: [:], to: initial.snapshot.records), in: context)
        try context.save()
        context.autosaveEnabled = true
        saves = NotificationCenter.default.addObserver(forName: ModelContext.didSave, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, !self.applying, let source = note.object as? ModelContext,
                      source.container === self.context.container else { return }
                self.changeCount += 1
                self.scheduleSave()
            }
        }
        listen(initial.events)
    }

    deinit {
        events?.cancel()
        if let saves { NotificationCenter.default.removeObserver(saves) }
        let client = client
        Task { try? await client.close() }
    }

    func previewRevision(for id: UUID) -> Int {
        (previews[id.uuidString] ?? 0) &+ generation
    }

    private func listen(_ stream: AsyncStream<RPCNotification>) {
        events = Task { [weak self] in
            for await event in stream {
                guard let self, !self.closed, !Task.isCancelled else { return }
                let payload = event.params
                switch event.method {
                case "document.changed":
                    guard let change = try? payload.decode(DocumentChange.self) else { continue }
                    self.enqueue { session in
                        guard change.sessionID != session.baseline.sessionID || change.revision > session.baseline.revision else { return }
                        try await session.refresh(change)
                    }
                case "render.progress", "job.progress":
                    LocalVideoGenerationQueue.shared.receiveProgress(payload, documentID: self.baseline.filmID)
                    let key = payload["sequenceID"] == nil ? "footageID" : "sequenceID"
                    guard let id = payload[key]?.string.flatMap(UUID.init(uuidString:)), let value = payload["fraction"]?.double else { continue }
                    for (method, target, report) in self.progress.values where method == event.method && target == id { report(value) }
                case "session.closing":
                    self.enqueue { session in try await session.reconnect() }
                    return
                default: break
                }
            }
        }
    }

    private func reconnect() async throws {
        for n in 1...5 {
            guard !closed else { return }
            try await Task.sleep(for: .milliseconds(150 * n))
            do {
                let state = try await client.connect(create: false, params: Self.parameters())
                guard state.snapshot.filmID == baseline.filmID else { throw RPCError.incompatible }
                clientID = state.clientID
                listen(state.events)
                generation &+= 1_000_000
                try install(state.snapshot)
                try await commit()
                return
            } catch where n < 5 { continue }
        }
    }

    private func enqueue(_ operation: @escaping @MainActor (RemoteFilmDocumentSession) async throws -> Void) {
        guard !closed else { return }
        let previous = writes
        writes = Task { [weak self] in
            await previous?.value
            guard let self, !self.closed else { return }
            do { try await operation(self) }
            catch { self.error = error.localizedDescription }
        }
    }

    func submitTimeline(sequenceID: UUID, previous: Timeline, next: Timeline,
                        accepted: @escaping @MainActor (Timeline) -> Void) {
        guard !closed else { return }
        let key = sequenceID.uuidString
        pendingTimelines[key, default: []].append(next)
        enqueue { session in
            defer {
                session.pendingTimelines[key]?.removeFirst()
                if session.pendingTimelines[key]?.isEmpty == true { session.pendingTimelines[key] = nil }
            }
            accepted(try await session.applyTimeline(sequenceID: sequenceID, previous: previous, next: next))
        }
    }

    private func applyTimeline(sequenceID: UUID, previous: Timeline, next: Timeline,
                               retry: Bool = true) async throws -> Timeline {
        let key = sequenceID.uuidString
        guard let record = baseline.records[key] else {
            // First edit of a newly created sequence also inserts the row.
            try await commit()
            return previous
        }
        guard drafts[key] == nil else { throw RPCError(-32020, "sequence.conflict") }
        let authoritative = try TimelineReconciliation.timeline(record)
        if authoritative == next { return previous }
        guard let edit = TimelineReconciliation.merge(base: previous, local: next, remote: authoritative) else {
            // An intervening external edit may have removed a target.
            drafts[key] = try FilmTable.records(context)[key]
            throw RPCError(-32020, "Another client changed this sequence. Your draft is still open.")
        }
        do {
            let reply = try await client.call("sequence.applyEdit", [
                "mutationID": .string(UUID().uuidString), "sequenceID": .string(key),
                "expectedSequenceRevision": .int(baseline.sequenceRevisions[key] ?? 0),
                "timeline": try .encode(edit)
            ])
            guard let revision = reply["sequenceRevision"]?.int,
                  let documentRevision = reply["revision"]?.int,
                  let canonical = try reply["timeline"]?.decode(Timeline.self) else { throw RPCError.incompatible }
            let old = baseline
            var updated = old.records
            updated[key]?.fields["timelineData"] = try .encode(TimelineCodec.encode(canonical))
            updated[key]?.fields["width"] = .int(canonical.width)
            updated[key]?.fields["height"] = .int(canonical.height)
            updated[key]?.fields["fps"] = .int(canonical.fps)
            updated[key]?.fields["updatedAt"] = reply["updatedAt"]
            var revisions = old.sequenceRevisions
            revisions[key] = revision
            var previews = old.previewRevisions
            previews[key] = reply["previewRevision"]?.int
            if documentRevision == old.revision + 1 {
                baseline = DocumentSnapshot(filmID: old.filmID, sessionID: old.sessionID,
                    revision: documentRevision, records: updated, sequenceRevisions: revisions, previewRevisions: previews)
                self.previews = previews
                if let sequence = try context.fetch(FetchDescriptor<SequenceProject>()).first(where: { $0.id == sequenceID }),
                   (sequence.timeline == next || sequence.timeline == edit), let date = try reply["updatedAt"]?.decode(Date.self) {
                    if sequence.timeline != canonical { sequence.timeline = canonical }
                    sequence.updatedAt = date
                }
            } else {
                try await refresh(nil, submitted: updated)
            }
            return authoritative
        } catch let failure as RPCError where failure.code == -32020 {
            try await refresh(nil)
            guard retry, !hasConflict else { throw failure }
            return try await applyTimeline(sequenceID: sequenceID, previous: previous, next: next, retry: false)
        }
    }

    func scheduleSave() {
        enqueue { session in
            if session.error != nil, !session.hasConflict {
                // A no-op save alone cannot verify a failed connection or
                // recover a missed change. Reconcile before retrying writes.
                do { try await session.refresh(nil) }
                catch let failure as RPCError where failure == .disconnected { return try await session.reconnect() }
            }
            try await session.commit()
        }
    }

    func workspace(_ layout: JSONValue) {
        queuedLayout = layout
        enqueue { try await $0.flushLayout() }
    }

    private func flushLayout() async throws {
        guard let layout = queuedLayout else { return }
        _ = try await client.call("workspace.save", ["layout": layout])
        if layout == queuedLayout { queuedLayout = nil }
    }

    private func pendingMedia() -> [FilmMediaStaging.File] {
        let capture = RecordingSession.shared
        let activeDirectory = capture.isActive && capture.document?.container === context.container
            ? capture.project.map { "Media/ScreenRecordings/\($0.id)/\(capture.operationID)/" } : nil
        return staging.changes(excluding: activeDirectory)
    }

    private func commit(retry: Bool = true) async throws {
        guard !hasConflict else { throw RPCError(-32020, "Resolve the conflicting edits before saving.") }
        applying = true
        defer { applying = false }
        if context.hasChanges { try context.save(); changeCount += 1 }
        applying = false
        var state = try FilmTable.records(context)
        // Autosaves read the live projection, which may already show several
        // later gestures. Leave their timeline writes to the queued RPCs.
        // For a new sequence, insert the first edit with its new row.
        for (key, pending) in pendingTimelines where state[key] != nil {
            if let saved = baseline.records[key] {
                for field in ["timelineData", "width", "height", "fps", "updatedAt"] {
                    state[key]?.fields[field] = saved.fields[field]
                }
            } else if let first = pending.first {
                state[key]?.fields["timelineData"] = try .encode(TimelineCodec.encode(first))
                state[key]?.fields["width"] = .int(first.width)
                state[key]?.fields["height"] = .int(first.height)
                state[key]?.fields["fps"] = .int(first.fps)
            }
        }
        let changes = RecordChanges(from: baseline.records, to: state)
        let files = pendingMedia()
        guard !changes.isEmpty || !files.isEmpty else {
            if queuedLayout != nil { try await flushLayout() }
            return
        }
        let mutation = UUID().uuidString
        do {
            if changes.updated.count == 1, changes.deleted.isEmpty, files.isEmpty,
               let (key, row) = changes.updated.first, row.kind == "sequence", let old = baseline.records[key],
               old.fields["timelineData"] != row.fields["timelineData"],
               row.fields.allSatisfy({ ["timelineData", "width", "height", "fps", "updatedAt"].contains($0.key) || old.fields[$0.key] == $0.value }),
               let data = try row.fields["timelineData"]?.decode(Data.self) {
                _ = try await client.call("sequence.applyEdit", [
                    "mutationID": .string(mutation), "sequenceID": .string(key),
                    "expectedSequenceRevision": .int(baseline.sequenceRevisions[key] ?? 0),
                    "timeline": try .encode(TimelineCodec.decode(data))
                ])
            } else {
                _ = try await client.call("document.applyChanges", [
                    "expectedRevision": .int(baseline.revision), "mutationID": .string(mutation),
                    "changes": try .encode(changes), "files": try .encode(files)
                ])
            }
            staging.accept(files)
            try await refresh(nil, submitted: state)
        } catch let failure as RPCError where failure.code == -32020 {
            try await refresh(nil)
            guard retry, !hasConflict else { throw failure }
            try await commit(retry: false)
        }
    }

    private func refresh(_ change: DocumentChange?, submitted: FilmRecords? = nil) async throws {
        var params: Params = [:]
        if let change, change.sessionID == baseline.sessionID, change.previousRevision == baseline.revision {
            params["entityIDs"] = .array(change.changedEntityIDs.map { .string($0) })
        }
        let next = try await client.call("document.snapshot", params).decode(DocumentSnapshot.self)
        if let change, !params.isEmpty {
            guard next.revision == change.revision else { return try await refresh(nil) }
            var records = baseline.records
            for key in change.deletedEntityIDs { records.removeValue(forKey: key) }
            records.merge(next.records) { _, new in new }
            try install(DocumentSnapshot(filmID: next.filmID, sessionID: next.sessionID, revision: next.revision,
                records: records, sequenceRevisions: next.sequenceRevisions, previewRevisions: next.previewRevisions))
        } else {
            try install(next, submitted: submitted)
        }
    }

    /// Three-way merge independent field edits. If both sides touched a field
    /// keep the user's draft visible until they explicitly resolve it.
    private func install(_ snapshot: DocumentSnapshot, submitted: FilmRecords? = nil) throws {
        guard snapshot.filmID == baseline.filmID else { throw RPCError.incompatible }
        let local = try FilmTable.records(context)
        let base = submitted ?? baseline.records
        var merged = snapshot.records
        let delta = RecordChanges(from: base, to: local)
        for (id, row) in delta.updated {
            if snapshot.records[id] == base[id] { merged[id] = row; continue }
            if row == snapshot.records[id] { continue }
            guard let original = base[id], var remote = snapshot.records[id] else {
                drafts[id] = row
                merged[id] = row
                continue
            }
            for (field, value) in row.fields where original.fields[field] != value {
                if field != "updatedAt", remote.fields[field] != original.fields[field], remote.fields[field] != value {
                    if field == "timelineData",
                       let combined = TimelineReconciliation.merge(
                           base: try TimelineReconciliation.timeline(original),
                           local: try TimelineReconciliation.timeline(row),
                           remote: try TimelineReconciliation.timeline(remote)) {
                        remote.fields[field] = try .encode(TimelineCodec.encode(combined))
                        continue
                    }
                    drafts[id] = row
                }
                remote.fields[field] = value
            }
            merged[id] = remote
        }
        for id in delta.deleted {
            if base[id] == snapshot.records[id] { merged[id] = nil }
            else if let original = base[id], snapshot.records[id] != nil {
                drafts[id] = original
                merged[id] = nil
            }
        }
        applying = true
        defer { applying = false }
        try staging.refresh()
        let updates = RecordChanges(from: local, to: merged)
        if !updates.isEmpty {
            // Keep native history scoped to local work. Rebase each inverse on
            // unrelated external changes and retire invalidated targets only.
            if submitted == nil {
                let removed = Set(updates.deleted)
                for sequence in try context.fetch(FetchDescriptor<SequenceProject>()) {
                    let key = sequence.id.uuidString
                    if removed.contains(key) { sequence.discardTimelineUndo(); continue }
                    let old = try? TimelineReconciliation.timeline(base[key])
                    let saved = try? TimelineReconciliation.timeline(snapshot.records[key])
                    guard old != saved || !removed.isEmpty else { continue }
                    sequence.refreshTimelineUndo { entry in
                        let next: Timeline?
                        if let old, let saved {
                            next = TimelineReconciliation.merge(base: old, local: entry, remote: saved)
                        } else { next = entry }
                        guard let next, !next.allClips.contains(where: {
                            guard let id = DocumentMediaResolver.parse($0.source.id)?.1 else { return false }
                            return removed.contains(id.uuidString)
                        }) else { return nil }
                        return next
                    }
                }
            }
            let hadUnsavedEdits = context.hasChanges
            try FilmTable.reconcile(updates, in: context)
            try context.save()
            changeCount += 1
            // Saving the projection also clears any edits made while waiting
            // for the snapshot. Its didSave observer is suppressed, so enqueue
            // those edits explicitly if the daemon hasn't received them.
            if hadUnsavedEdits, !hasConflict, merged != snapshot.records {
                scheduleSave()
            }
        }
        baseline = snapshot
        if previews != snapshot.previewRevisions { previews = snapshot.previewRevisions }
        error = hasConflict ? "Another client changed this edit. Your draft is still open." : nil
    }

    func resolve(keepDraft: Bool) {
        enqueue { session in
            if !keepDraft {
                let local = try FilmTable.records(session.context)
                var next = local
                for key in session.drafts.keys { next[key] = session.baseline.records[key] }
                session.applying = true
                defer { session.applying = false }
                try FilmTable.reconcile(.init(from: local, to: next), in: session.context)
                try session.context.save()
                session.changeCount += 1
            }
            try session.staging.resolve(keepDraft: keepDraft)
            session.drafts.removeAll()
            session.error = nil
            try await session.commit()
        }
    }

    func flush() async throws {
        // Callers such as recording recovery delete their durable copy only
        // after this acknowledgement. A closed queue cannot accept a save.
        guard !closed else { throw RPCError.disconnected }
        scheduleSave()
        await writes?.value
        guard !closed else { throw RPCError.disconnected }
        if let error { throw RPCError(-32020, error) }
    }

    func call(_ method: String, params: Params = [:]) async throws -> JSONValue {
        try await flush()
        var params = params
        if method == "sequence.render", params["expectedSequenceRevision"] == nil,
           let id = params["sequenceID"]?.string {
            params["expectedSequenceRevision"] = .int(baseline.sequenceRevisions[id.uppercased()] ?? 0)
        }
        if method.hasPrefix("generate.") || ["models.list", "caption.transcribe", "caption.translate"].contains(method) {
            _ = try await client.call("auth.setToken", ["accessToken": .string(AuthManager.shared.accessToken ?? "")])
        }
        let result: JSONValue
        do { result = try await client.call(method, params) }
        catch let failure as RPCError where failure.code == -32010 || failure.code == -32011 {
            let auth = AuthManager.shared
            if failure.code == -32010 {
                if auth.isAuthenticated { try? await auth.refreshAccessToken() }
                if !auth.isAuthenticated {
                    AppNavigation.shared.requestSignIn()
                    for _ in 0..<120 where !auth.isAuthenticated { try await Task.sleep(for: .seconds(1)) }
                }
            } else {
                guard let recovery = BillingRecovery(failure, method: method, params: params),
                      let account = auth.currentUser?.id else { throw failure }
                try await recovery.waitForCheckout(failure)
                guard auth.currentUser?.id == account else { throw failure }
            }
            try Task.checkCancellation()
            guard let token = auth.accessToken else { throw failure }
            _ = try await client.call("auth.setToken", ["accessToken": .string(token)])
            // Retry once with the identical request, including its original job key.
            result = try await client.call(method, params)
        }
        if FilmMethod.named(method)?.mutating == true {
            enqueue { session in try await session.refresh(nil) }
            await writes?.value
            if let error { throw RPCError(-32020, error) }
        }
        return result
    }

    enum BillingRecovery: Equatable {
        case topUp(required: Int)
        case subscription

        init?(_ failure: RPCError, method: String, params: Params) {
            // A request limit is the caller's instruction. Unknown 402s and
            // writes without a stable key cannot safely be replayed either.
            guard failure.code == -32011,
                  FilmMethod.named(method)?.mutating == false || method == "generate.resume" ||
                  params["estimate"]?.bool == true || params["idempotencyKey"]?.string?.isEmpty == false
            else { return nil }
            switch failure.data?["reason"]?.string {
            case "flowcy_subscription_required": self = .subscription
            case "insufficient_credits":
                guard let required = failure.data?["requiredCredits"]?.int, required > 0 else { return nil }
                self = .topUp(required: required)
            default: return nil
            }
        }

        @MainActor
        func waitForCheckout(_ failure: RPCError) async throws {
            switch self {
            case .topUp(let required):
                let balance = CreditBalanceStore.shared
                let requested = Date()
                AppNavigation.shared.requestTopUp()
                for _ in 0..<120 {
                    try await Task.sleep(for: .seconds(1))
                    if let refreshed = balance.lastUpdated, refreshed >= requested,
                       balance.availablePoints >= required { return }
                }
            case .subscription:
                // Flowcy plans are managed in the browser. Returning from
                // checkout can unlock generation without a credit change.
                var leftApp = !NSApp.isActive
                FlowcySubscriptionNavigation.shared.showPlans()
                for _ in 0..<240 {
                    try await Task.sleep(for: .milliseconds(500))
                    if !NSApp.isActive { leftApp = true }
                    else if leftApp { return }
                }
            }
            throw failure
        }
    }

    func observeRender(sequenceID: UUID, onProgress: @escaping @MainActor (Double) -> Void) -> () -> Void {
        observe("render.progress", id: sequenceID, report: onProgress)
    }

    func observeJob(footageID: UUID, onProgress: @escaping @MainActor (Double) -> Void) -> () -> Void {
        observe("job.progress", id: footageID, report: onProgress)
    }

    private func observe(_ name: String, id: UUID, report: @escaping @MainActor (Double) -> Void) -> () -> Void {
        let key = UUID()
        progress[key] = (name, id, report)
        return { [weak self] in self?.progress[key] = nil }
    }

    func close() async throws {
        guard !closed else { return }
        scheduleSave()
        // A save or gesture can join the queue while the daemon acknowledges
        // an earlier write. Only disconnect once the queue is stable. Check
        // the projection too, since SwiftData may not have autosaved it yet.
        while let pending = writes {
            await pending.value
            guard !closed else { return }
            guard pending == writes else { continue }
            if let error { throw RPCError(-32020, error) }
            // File-only edits never trigger a SwiftData save. Check them
            // before removing the projection after the last acknowledgement.
            if context.hasChanges || queuedLayout != nil || !pendingMedia().isEmpty {
                scheduleSave()
                continue
            }
            break
        }
        closed = true
        events?.cancel()
        do { try await client.close() }
        catch {
            // The daemon may have failed its final WAL checkpoint. Keep the
            // document usable and require a successful disconnect on retry.
            closed = false
            self.error = error.localizedDescription
            enqueue { try await $0.reconnect() }
            throw error
        }
        try? FileManager.default.removeItem(at: staging.directory)
    }
}
