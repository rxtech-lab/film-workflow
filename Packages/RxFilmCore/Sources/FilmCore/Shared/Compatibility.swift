import Foundation
import VideoEditorCore

/// Blender frame numbers are inclusive. Each encoded sample spans `step` ticks
/// of the scene clock, including the final sample of a non-divisible range.
nonisolated struct BlenderTiming: Codable, Equatable, Sendable {
    var scene: String
    var first: Int
    var last: Int
    var step: Int
    var fpsNumerator: Int
    var fpsDenominator: Int
    var frameCount: Int

    var duration: Double {
        Double(frameCount) * Double(step) * Double(fpsDenominator) / Double(fpsNumerator)
    }

    fileprivate var isComplete: Bool {
        let (span, overflow) = last.subtractingReportingOverflow(first)
        return !scene.isEmpty && !overflow && span >= 0 && step > 0
            && fpsNumerator > 0 && fpsDenominator > 0 && frameCount > 0
            && span / step == frameCount - 1
    }

    fileprivate func hasSameMapping(as other: Self) -> Bool {
        scene == other.scene && first == other.first && step == other.step
            && fpsNumerator.multipliedFullWidth(by: other.fpsDenominator)
                == other.fpsNumerator.multipliedFullWidth(by: fpsDenominator)
    }

    fileprivate var mappingLabel: String {
        "“\(scene)” · start \(first) · step \(step) · \(fpsNumerator)/\(fpsDenominator) fps"
    }

    /// Clip clocks are Doubles. Snap a floating-point rounding error at a
    /// frame boundary, never round a partial source frame to the nearest one.
    private func sample(_ seconds: Double, rounding: FloatingPointRoundingRule) -> Int? {
        let value = seconds * Double(fpsNumerator) / (Double(step) * Double(fpsDenominator))
        let nearest = value.rounded()
        return Int(exactly: abs(value - nearest) <= max(1e-9, 16 * value.ulp) ? nearest : value.rounded(rounding))
    }

    fileprivate func missingFrames(from lower: Double, to upper: Double) throws -> String? {
        guard let start = sample(lower, rounding: .down), let end = sample(upper, rounding: .up),
              start >= 0, end > start else { throw BlenderCompatibilityError.invalidTiming }
        guard end > frameCount else { return nil }

        func number(_ index: Int) throws -> Int {
            let (offset, multiplyOverflow) = index.multipliedReportingOverflow(by: step)
            let (frame, addOverflow) = first.addingReportingOverflow(offset)
            guard !multiplyOverflow, !addOverflow else { throw BlenderCompatibilityError.invalidTiming }
            return frame
        }
        let a = try number(max(start, frameCount)), b = try number(end - 1)
        if a == b { return "frame \(a)" }
        return "frames \(a)–\(b)" + (step > 1 ? " (step \(step))" : "")
    }

    /// Another editor can still hold a cut from before a shorter render
    /// was published. Check its actual source range against the pinned movie.
    func validateForExport(_ clip: Clip) throws {
        guard isComplete, clip.duration > 0, clip.playbackRate > 0, clip.inPoint >= 0,
              clip.sourceEnd.isFinite else { throw BlenderCompatibilityError.invalidTiming }
        if let missing = try missingFrames(from: clip.inPoint, to: clip.sourceEnd) {
            throw BlenderFailure("“\(clip.source.displayName)” at \(clip.start.formatted())s needs \(missing). Check the edit or render a wider range before exporting.")
        }
    }
}

nonisolated enum BlenderCompatibilityError: LocalizedError {
    case invalidTiming
    case timingChanged(previous: BlenderTiming, proposed: BlenderTiming)
    case affectedEdits([String])

    var errorDescription: String? {
        switch self {
        case .invalidTiming:
            return "The rendered frames do not match the scene timing. Check the range, step and frame rate."
        case .timingChanged(let previous, let proposed):
            return "Scene timing changed from \(previous.mappingLabel) to \(proposed.mappingLabel). Restore the previous settings or import the new timing separately."
        case .affectedEdits(let issues):
            return "The new render cannot preserve these edits. Check the sequences or render a wider range.\n" + issues.joined(separator: "\n")
        }
    }
}

@MainActor
enum BlenderCompatibility {
    /// Prepare the whole film without mutating SwiftData. Call on the main
    /// actor immediately before committing both these bytes and the new movie.
    static func updates(for id: UUID, previous: BlenderTiming?, proposed: BlenderTiming,
                        sequences: [SequenceProject]) throws -> [(SequenceProject, Data)] {
        guard proposed.isComplete, previous?.isComplete != false else { throw BlenderCompatibilityError.invalidTiming }
        if let previous, !previous.hasSameMapping(as: proposed) {
            throw BlenderCompatibilityError.timingChanged(previous: previous, proposed: proposed)
        }
        var changes: [(SequenceProject, Data)] = []
        var issues: [String] = []
        for sequence in sequences {
            do {
                // SequenceProject.timeline substitutes an empty edit on failure.
                // Such a fallback would silently exempt unknown cuts from checks.
                var timeline = try TimelineCodec.decode(sequence.timelineData)
                if try update(&timeline, id: id, previous: previous, proposed: proposed) {
                    changes.append((sequence, try TimelineCodec.encode(timeline)))
                }
            } catch BlenderCompatibilityError.affectedEdits(let edits) {
                issues += edits.map { "\(sequence.name) · \($0)" }
            } catch {
                issues.append("\(sequence.name) · Could not validate the timeline. \(error.localizedDescription)")
            }
        }
        guard issues.isEmpty else { throw BlenderCompatibilityError.affectedEdits(issues) }
        return changes
    }

    /// Only after a successful save. Even a sequence with no linked cuts now
    /// can have an undo entry that would restore one.
    static func refreshUndo(for id: UUID, previous: BlenderTiming?, proposed: BlenderTiming,
                            sequences: [SequenceProject]) {
        for sequence in sequences {
            sequence.refreshTimelineUndo { snapshot in
                var timeline = snapshot
                do {
                    _ = try update(&timeline, id: id, previous: previous, proposed: proposed)
                    return timeline
                } catch {
                    return nil
                }
            }
        }
    }

    private static func update(_ timeline: inout Timeline, id: UUID, previous: BlenderTiming?,
                               proposed: BlenderTiming) throws -> Bool {
        var issues: [String] = []
        var changed = false
        var checkedTransitions = false
        for t in timeline.tracks.indices {
            for c in timeline.tracks[t].clips.indices {
                let clip = timeline.tracks[t].clips[c]
                guard let (prefix, assetID) = DocumentMediaResolver.parse(clip.source.id),
                      prefix == .imported, assetID == id else { continue }
                if !checkedTransitions && !timeline.transitions.isEmpty {
                    try timeline.validateModifiers()
                    checkedTransitions = true
                }
                let label = "\(timeline.tracks[t].displayName) · \(clip.source.displayName) at \(clip.start.formatted())s (\(clip.id.uuidString.prefix(8)))"
                do {
                    let bounds = try sourceWindow(for: clip, in: timeline, previous: previous)
                    if let missing = try proposed.missingFrames(from: bounds.lowerBound, to: bounds.upperBound) {
                        issues.append("\(label) needs \(missing)")
                    }
                } catch {
                    issues.append("\(label) has invalid source timing.")
                }
                if clip.sourceDuration != proposed.duration {
                    timeline.tracks[t].clips[c].sourceDuration = proposed.duration
                    changed = true
                }
            }
        }
        guard issues.isEmpty else { throw BlenderCompatibilityError.affectedEdits(issues) }
        return changed
    }

    private static func sourceWindow(for clip: Clip, in timeline: Timeline,
                                     previous: BlenderTiming?) throws -> Range<Double> {
        guard clip.duration > 0, clip.inPoint >= 0, clip.sourceEnd.isFinite, clip.end.isFinite else {
            throw BlenderCompatibilityError.invalidTiming
        }
        var lead = 0.0, tail = 0.0
        // Include disabled tracks, cuts and joins. A start/end fade stays
        // within the clip. Joined transitions also sample across its cut.
        for transition in timeline.transitions where transition.attachment.isPair && transition.attachment.clipIDs.contains(clip.id) {
            guard let window = transition.range(in: timeline) else { throw ModifierEditError.brokenJoin }
            lead = max(lead, clip.start - window.lowerBound)
            tail = max(tail, window.upperBound - clip.end)
        }
        if clip.isReversed { swap(&lead, &tail) }
        // The compositor holds the edge outside the old movie. Only require
        // transition handles that actually existed, but never shorten the cut.
        let lower = max(0, clip.inPoint - lead * clip.playbackRate)
        let upper = min(previous?.duration ?? .infinity, clip.sourceEnd + tail * clip.playbackRate)
        return lower..<max(clip.sourceEnd, upper)
    }
}
