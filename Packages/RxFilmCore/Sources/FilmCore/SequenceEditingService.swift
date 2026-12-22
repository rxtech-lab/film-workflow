import FilmCoreProtocol
import Foundation
import SwiftData
import VideoEditorCore

@MainActor
struct SequenceEditingService {
    let context: ModelContext
    let library: FilmLibraryService

    static func validate(_ timeline: Timeline, requireDefinitions: Bool = true) throws {
        guard (1...16384).contains(timeline.width), (1...16384).contains(timeline.height),
              (1...240).contains(timeline.fps),
              Set(timeline.tracks.map(\.id)).count == timeline.tracks.count,
              Set(timeline.allClips.map(\.id)).count == timeline.allClips.count else {
            throw RPCError.invalidParams("Invalid timeline dimensions, frame rate or duplicate IDs")
        }
        // Validate the final layout once. Re-inserting clips one at a time
        // invalidates transitions whose second endpoint has not been added yet.
        do {
            for track in timeline.tracks {
                var end: TimeInterval = 0
                for clip in track.sortedClips {
                    guard clip.start.isFinite, clip.start >= end - 0.000001,
                          clip.start >= 0, clip.duration > 0, clip.end.isFinite,
                          clip.inPoint.isFinite, clip.inPoint >= 0,
                          clip.playbackRate > 0, clip.sourceEnd.isFinite,
                          track.kind.accepts(clip.source.kind) else {
                        throw TimelineEditError.invalidDuration
                    }
                    end = clip.end
                }
            }
            try timeline.validateModifiers(requireDefinitions: requireDefinitions)
        } catch { throw RPCError.invalidParams("Invalid timeline: \(error)") }
    }

    func call(_ method: String, _ params: FilmParams, revision: Int) throws -> JSONValue {
        let sequence: SequenceProject
        if method == "sequence.create" {
            sequence = SequenceProject(name: params["name"]?.string ?? "Sequence")
            var timeline = sequence.timeline
            timeline.width = params["width"]?.int ?? timeline.width
            timeline.height = params["height"]?.int ?? timeline.height
            timeline.fps = params["fps"]?.int ?? timeline.fps
            try Self.validate(timeline)
            sequence.timeline = timeline
            context.insert(sequence)
        } else {
            let id = try params.identifier("sequenceID")
            guard let row = try context.fetch(FetchDescriptor<SequenceProject>()).first(where: { $0.id == id })
            else { throw RPCError.invalidParams("Unknown sequence") }
            sequence = row
        }
        var timeline = sequence.timeline
        let target = params["trackID"]?.string
        let track = timeline.tracks.first { $0.id.uuidString == target?.uppercased() || $0.name == target }
        if target != nil, track == nil { throw RPCError.invalidParams("Unknown track") }
        if let expected = params["expectedSequenceRevision"]?.int, expected != revision {
            throw RPCError(-32020, "sequence.conflict", data: .object([
                "sequenceRevision": .int(revision), "timeline": try .encode(timeline)
            ]))
        }
        var output: FilmParams = ["sequenceID": .string(sequence.id.uuidString)]
        switch method {
        case "sequence.applyEdit":
            guard params["expectedSequenceRevision"]?.int != nil, params["mutationID"]?.string?.isEmpty == false,
                  let input = params["timeline"], let value = try? input.decode(Timeline.self), value.id == timeline.id
            else { throw RPCError.invalidParams("Expected revision, mutationID and matching timeline") }
            try Self.validate(value)
            timeline = value
        case "sequence.addClip":
            let (source, natural) = try library.source(params.requiredString("sourceID"))
            let preferred: TrackKind = source.kind == .audio ? .audio : source.kind == .captions ? .caption : .video
            guard let lane = track ?? timeline.tracks.first(where: { $0.kind == preferred })
                    ?? timeline.tracks.first(where: { $0.kind.accepts(source.kind) }) else {
                throw RPCError.invalidParams("No compatible track")
            }
            let clip = Clip(source: source, start: params["start"]?.double ?? lane.end,
                            duration: params["duration"]?.double ?? (natural > 0 ? natural : 5),
                            inPoint: params["inPoint"]?.double ?? 0, text: source.kind == .captions ? .caption : nil)
            do { try TimelineEditor.insert(&timeline, clip: clip, on: lane.id, ripple: params["ripple"]?.bool ?? false) }
            catch { throw RPCError.invalidParams("Invalid clip: \(error)") }
            output["clipID"] = .string(clip.id.uuidString)
            output["trackID"] = .string(lane.id.uuidString)
        case "sequence.findGaps", "sequence.closeGap":
            func gaps() -> [TimelineGap] {
                TimelineGapAnalyzer.analyze(timeline).flatMap(\.gaps).filter { track == nil || track?.id == $0.trackID }
            }
            if method == "sequence.closeGap" {
                let position = params["start"]?.double
                guard let fill = TimelineEditor.GapFill(rawValue: params["fill"]?.string ?? "ripple"),
                      let gap = gaps().first(where: { gap in
                          (position.map { gap.range.contains($0) } ?? true) && (fill != .ripple || gap.nextClipID != nil)
                      }) else { throw RPCError.invalidParams("No matching gap") }
                do { _ = try TimelineEditor.closeGap(&timeline, trackID: gap.trackID, at: gap.start, fill: fill) }
                catch { throw RPCError.invalidParams("Unable to close gap: \(error)") }
            }
            output["gaps"] = .array(gaps().map { gap in
                .object(["trackID": .string(gap.trackID.uuidString), "start": .number(gap.start),
                         "end": .number(gap.end), "duration": .number(gap.duration),
                         "issues": .array(gap.issues.map { .string($0.rawValue) })])
            })
            output["blankPicture"] = .array(TimelineGapAnalyzer.blankPicture(timeline).map {
                .object(["start": .number($0.lowerBound), "end": .number($0.upperBound)])
            })
        case "sequence.get", "sequence.create": break
        default: throw RPCError(-32601, "method.notFound")
        }
        if sequence.timeline != timeline { sequence.timeline = timeline }
        output["timeline"] = try .encode(timeline)
        return .object(output)
    }
}
