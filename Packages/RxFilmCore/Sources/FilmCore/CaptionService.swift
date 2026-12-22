import FilmCoreProtocol
import Foundation
import SwiftData

@MainActor
struct CaptionService {
    let context: ModelContext

    func call(_ method: String, _ params: FilmParams) async throws -> JSONValue {
        let id = try params.identifier("captionID")
        guard let project = try context.fetch(FetchDescriptor<CaptionProject>()).first(where: { $0.projectUUID == id })
        else { throw RPCError.invalidParams("Unknown caption") }
        let language = try CaptionLanguage.normalized(params["language"]?.string ?? "")
        switch method {
        case "caption.updateSegment":
            let key = try params.identifier("segmentID")
            guard let segment = project.orderedSegments.first(where: { $0.uuid == key }) else {
                throw RPCError.invalidParams("Unknown caption segment")
            }
            let text = try params.requiredString("text")
            if language.isEmpty {
                let words = segment.words
                segment.text = text
                segment.isUserEdited = true
                segment.retokenizeWords(preservingTimingsFrom: words)
            } else {
                project.ensureVersioned()
                segment.setTranslation(text, language: language, isUserEdited: true)
                project.refreshTranslationSummary()
            }
            project.updatedAt = Date()
        case "caption.export":
            let url = URL(fileURLWithPath: try params.requiredString("path"))
            guard let format = CaptionExportFormat.allCases.first(where: { $0.fileExtension == url.pathExtension.lowercased() })
            else { throw RPCError.invalidParams("Expected .srt, .vtt, .txt or .json") }
            let options = CaptionExportOptions(format: format, translationMode: language.isEmpty ? .originalOnly : .translationOnly,
                                               translationLanguage: language)
            let data = try await CaptionExporter.render(project.snapshot(), options: options)
            try Task.checkCancellation()
            try data.write(to: url, options: .withoutOverwriting)
            return .object(["path": .string(url.path)])
        case "caption.listSegments": break
        default: throw RPCError(-32601, "method.notFound")
        }
        let segments = project.snapshot().segments.map { row -> JSONValue in
            .object(["segmentID": .string(row.id.uuidString), "startMs": .int(row.startMs),
                     "endMs": .int(row.endMs), "text": .string(row.translations[language] ?? row.text),
                     "translations": .object(row.translations.mapValues { .string($0) })])
        }
        return .object(["captionID": .string(id.uuidString), "segments": .array(segments)])
    }
}
