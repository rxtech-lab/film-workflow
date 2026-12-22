import FilmCoreProtocol
import Foundation
import VideoEditorCore

/// Only replay edits whose original targets still exist and have not changed.
/// A conflicting move or a newly overlapping clip leaves the draft for review.
enum TimelineReconciliation {
    static func timeline(_ record: FilmRecord?) throws -> Timeline {
        guard let data = try record?.fields["timelineData"]?.decode(Data.self) else {
            throw RPCError.invalidParams("Missing timeline")
        }
        return try TimelineCodec.decode(data)
    }

    static func merge(base: Timeline, local: Timeline, remote: Timeline) -> Timeline? {
        if base == remote || remote == local { return local }
        if base == local { return remote }
        guard base.id == local.id, base.id == remote.id else { return nil }
        func choose<T: Equatable>(_ before: T, _ draft: T, _ saved: T) -> T? {
            if before == draft { return saved }
            return saved == before || draft == saved ? draft : nil
        }
        guard let width = choose(base.width, local.width, remote.width),
              let height = choose(base.height, local.height, remote.height),
              let fps = choose(base.fps, local.fps, remote.fps),
              let background = choose(base.backgroundHex, local.backgroundHex, remote.backgroundHex),
              let transitions = choose(base.transitions, local.transitions, remote.transitions),
              let order = choose(base.tracks.map(\.id), local.tracks.map(\.id), remote.tracks.map(\.id)) else { return nil }
        var tracks: [Track] = []
        for id in order {
            let before = base[trackID: id]
            let draft = local[trackID: id]
            let saved = remote[trackID: id]
            if before == draft, let saved { tracks.append(saved); continue }
            if before == saved || draft == saved, let draft { tracks.append(draft); continue }
            guard var before, var draft, var saved else { return nil }
            let originals = before.clips
            let edits = draft.clips
            var clips = saved.clips
            before.clips = []
            draft.clips = []
            saved.clips = []
            guard var track = choose(before, draft, saved) else { return nil }
            for clip in originals {
                let replacement = edits.first { $0.id == clip.id }
                if replacement == clip { continue }
                let current = clips.first { $0.id == clip.id }
                guard current == clip || current == replacement else { return nil }
                clips.removeAll { $0.id == clip.id }
                if let replacement { clips.append(replacement) }
            }
            for clip in edits where !originals.contains(where: { $0.id == clip.id }) {
                if let existing = clips.first(where: { $0.id == clip.id }) {
                    guard existing == clip else { return nil }
                } else { clips.append(clip) }
            }
            track.clips = clips.sorted { $0.start < $1.start }
            guard !zip(track.clips, track.clips.dropFirst()).contains(where: { $0.overlaps($1) }) else { return nil }
            tracks.append(track)
        }
        for track in base.tracks where !order.contains(track.id) {
            if let survivor = local[trackID: track.id] ?? remote[trackID: track.id], survivor != track { return nil }
        }
        let result = Timeline(id: base.id, width: width, height: height, fps: fps, tracks: tracks,
                              backgroundHex: background, transitions: transitions)
        // Moving between tracks looks like a removal and an insertion to
        // the per-track merge. A concurrent deletion must not be undone by
        // that insertion, regardless of which client moved the clip.
        let ids = Set(result.allClips.map(\.id))
        let retained = ids.intersection(base.allClips.map(\.id))
        guard ids.count == result.allClips.count,
              retained.isSubset(of: local.allClips.map(\.id)),
              retained.isSubset(of: remote.allClips.map(\.id)),
              (try? result.validateModifiers()) != nil else { return nil }
        return result
    }
}
