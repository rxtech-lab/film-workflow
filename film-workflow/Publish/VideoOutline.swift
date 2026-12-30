import CoreGraphics
import Foundation
import ImageIO
import SwiftData
import UniformTypeIdentifiers
import VideoEditorCore

/// What happens in a sequence, as text with times.
///
/// It is what the models read when they write a title or review a cut, and it
/// is stored with the publication, so a dip in retention can later be matched to
/// what was on screen even after the film has been edited.
enum VideoOutline {
    static let maximumLength = 24_000

    static func text(for sequence: SequenceProject, language: String, filmName: String, context: ModelContext) -> String {
        let timeline = SequenceCaptionSources.timeline(sequence.timeline, applyingSequenceLanguage: language)
        let clock = ReportContent.Suggestion.clock
        var head = ["Film: \(filmName)", "Sequence: \(sequence.name)",
                    "Length: \(clock(timeline.duration)) (\(Int(timeline.duration.rounded())) seconds), \(timeline.width)x\(timeline.height)"]
        if !language.isEmpty { head.append("Language version: \(language)") }

        var shots: [(TimeInterval, String)] = []
        var sound: [(TimeInterval, String)] = []
        for track in timeline.tracks where track.isEnabled {
            for clip in track.renderedClips where clip.source.kind != .captions && clip.source.kind != .zoom {
                let row = "\(clock(clip.start))–\(clock(clip.end)) \(clip.source.displayName)"
                if track.kind == .audio { sound.append((clip.start, row)) } else { shots.append((clip.start, "\(row) (\(clip.source.kind.rawValue))")) }
            }
        }

        // The words viewers hear or read: captions when there are any, else the narration script.
        var words: [String] = []
        let available = SequenceCaptionSources.availableLanguages(in: sequence, context: context)
        let tracks = SequenceCaptionSources.preparedTracks(in: sequence, context: context, languages: [available.contains(language) ? language : ""])
        words = tracks.first?.cues.map { "\(clock($0.start)) \($0.text.replacingOccurrences(of: "\n", with: " "))" } ?? []
        if words.isEmpty {
            words = sequence.referencedNarrativeProjects(in: context).flatMap { project in
                project.paragraphs.map(\.content).filter { !$0.isEmpty }
            }
        }
        func section(_ title: String, _ rows: [String]) -> String? { rows.isEmpty ? nil : title + ":\n" + rows.joined(separator: "\n") }
        let ordered = { (rows: [(TimeInterval, String)]) in rows.sorted { $0.0 < $1.0 }.map(\.1) }
        let text = [head.joined(separator: "\n"), section("What is said", words), section("Shots", ordered(shots)), section("Sound", ordered(sound))]
            .compactMap(\.self).joined(separator: "\n\n")
        return String(text.prefix(maximumLength))
    }

    /// The part of an outline around one moment, for explaining a dip there.
    static func excerpt(_ outline: String, around seconds: Double, window: Double = 6) -> String? {
        let rows = outline.split(separator: "\n").filter { row in
            guard let time = leadingTime(String(row)) else { return false }
            return abs(time - seconds) <= window
        }
        return rows.isEmpty ? nil : rows.prefix(6).joined(separator: "; ")
    }

    static func leadingTime(_ row: String) -> Double? {
        let stamp = row.prefix { $0.isNumber || $0 == ":" }
        guard stamp.contains(":") else { return nil }
        let parts = stamp.split(separator: ":").compactMap { Double($0) }
        guard (2...3).contains(parts.count) else { return nil }
        return parts.reduce(0) { $0 * 60 + $1 }
    }
}

/// Stills from a sequence, for the models to look at and for thumbnails.
enum SequenceStills {
    struct Still { let time: TimeInterval; let image: CGImage }

    /// Evenly spread, and away from the very ends, which are often black.
    static func times(count: Int, duration: TimeInterval) -> [TimeInterval] {
        guard duration > 0, count > 0 else { return [] }
        return (0..<count).map { duration * (Double($0) + 0.5) / Double(count) }
    }

    static func sample(_ source: LibPreviewSource, duration: TimeInterval, count: Int, size: CGSize) async -> [Still] {
        var stills: [Still] = []
        for time in times(count: count, duration: duration) {
            guard !Task.isCancelled else { break }
            if let image = await source.thumbnail(at: time, maximumSize: size) { stills.append(Still(time: time, image: image)) }
        }
        return stills
    }

    static func write(_ stills: [Still], to folder: URL) throws -> [URL] {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return try stills.enumerated().map { index, still in
            let url = folder.appendingPathComponent(String(format: "frame-%02d.jpg", index + 1))
            try ThumbnailImage.jpeg(still.image, maxBytes: 400_000).write(to: url)
            return url
        }
    }
}
