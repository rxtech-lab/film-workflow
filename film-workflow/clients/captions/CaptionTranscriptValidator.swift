import Foundation
import SwiftUI

nonisolated struct CaptionValidationIssue: Sendable, Identifiable, Hashable {
    enum Kind: Sendable, Hashable {
        case emptyText
        case missingSpeaker
        case negativeOffset
        case nonPositiveDuration
        case exceedsAudioDuration
        case overlapsNext
        case wordOutsideSegment
        case wordsNonMonotonic
    }

    var id: String { "\(segmentIndex)-\(wordIndex ?? -1)-\(kind)" }

    let segmentIndex: Int
    let wordIndex: Int?
    let kind: Kind

    var message: LocalizedStringKey {
        switch kind {
        case .emptyText: return "Caption text is empty."
        case .missingSpeaker: return "No speaker assigned."
        case .negativeOffset: return "Start time is negative."
        case .nonPositiveDuration: return "End time must be after the start time."
        case .exceedsAudioDuration: return "Ends after the audio ends."
        case .overlapsNext: return "Overlaps the next caption."
        case .wordOutsideSegment: return "Word timing falls outside the caption."
        case .wordsNonMonotonic: return "Word timings are out of order."
        }
    }

    /// Timing problems make a caption unusable in an exported file; the rest are
    /// advisory and must never block a save.
    var isBlocking: Bool {
        switch kind {
        case .nonPositiveDuration, .negativeOffset: return true
        default: return false
        }
    }
}

extension CaptionTranscriptValidator {
    /// Per-field findings for the editor.
    ///
    /// Returns issues rather than throwing so rows can be badged: a user who
    /// has typed an inverted range must still be able to save and fix it later,
    /// never be trapped in an unsaveable editor.
    static func issues(in snapshot: CaptionTranscriptSnapshot) -> [CaptionValidationIssue] {
        var out: [CaptionValidationIssue] = []
        let segments = snapshot.segments

        for (index, segment) in segments.enumerated() {
            if segment.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                out.append(.init(segmentIndex: index, wordIndex: nil, kind: .emptyText))
            }
            if segment.speakerId == nil, !snapshot.speakers.isEmpty {
                out.append(.init(segmentIndex: index, wordIndex: nil, kind: .missingSpeaker))
            }
            if segment.startMs < 0 {
                out.append(.init(segmentIndex: index, wordIndex: nil, kind: .negativeOffset))
            }
            if segment.endMs <= segment.startMs {
                out.append(.init(segmentIndex: index, wordIndex: nil, kind: .nonPositiveDuration))
            }
            if snapshot.audioDurationMs > 0, segment.endMs > snapshot.audioDurationMs {
                out.append(.init(segmentIndex: index, wordIndex: nil, kind: .exceedsAudioDuration))
            }
            if index + 1 < segments.count, segment.endMs > segments[index + 1].startMs {
                out.append(.init(segmentIndex: index, wordIndex: nil, kind: .overlapsNext))
            }

            var previousWordEnd = Int.min
            for (wordIndex, word) in segment.words.enumerated() {
                if word.offsetMs < segment.startMs || word.endMs > segment.endMs {
                    out.append(.init(
                        segmentIndex: index, wordIndex: wordIndex, kind: .wordOutsideSegment
                    ))
                }
                if word.offsetMs < previousWordEnd {
                    out.append(.init(
                        segmentIndex: index, wordIndex: wordIndex, kind: .wordsNonMonotonic
                    ))
                }
                previousWordEnd = word.endMs
            }
        }
        return out
    }

    /// Segment-level findings keyed by stable caption id for the editor rows.
    ///
    /// Building this once keeps row rendering O(1). Previously every visible
    /// row rebuilt and validated the full transcript snapshot before filtering
    /// down to its own findings, which made opening a long project quadratic.
    static func rowIssuesBySegmentID(
        in snapshot: CaptionTranscriptSnapshot
    ) -> [UUID: [CaptionValidationIssue]] {
        var grouped: [UUID: [CaptionValidationIssue]] = [:]
        for issue in issues(in: snapshot) where issue.wordIndex == nil {
            guard snapshot.segments.indices.contains(issue.segmentIndex) else { continue }
            grouped[snapshot.segments[issue.segmentIndex].id, default: []].append(issue)
        }
        return grouped
    }
}
