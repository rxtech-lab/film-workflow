import Foundation
import Testing

@testable import film_workflow

@MainActor
struct FlowcyMusicTests {
    @Test func existingProjectsKeepTheirImagesAndUseLyria35() {
        let project = MusicProject(name: "Opening")
        project.referenceImagePaths = ["frame.jpg"]
        let input = project.musicInput(defaultModel: "")
        #expect(input.model == "lyria-3.5")
        #expect(input.imagePaths == ["frame.jpg"])
        #expect(input.audioPath == nil)
    }

    @Test func projectSelectionOverridesSettingsWithoutDeletingInactiveReferences() {
        let project = MusicProject(name: "Opening")
        project.referenceImagePaths = ["frame.jpg"]
        project.referenceAudioPath = "theme.mp3"

        let inherited = project.musicInput(defaultModel: "lyria-4")
        #expect(inherited.model == "lyria-4")
        #expect(inherited.imagePaths.isEmpty)
        #expect(inherited.audioPath == "theme.mp3")

        project.subscriptionModel = "lyria-3.5"
        let override = project.musicInput(defaultModel: "lyria-4")
        #expect(override.model == "lyria-3.5")
        #expect(override.imagePaths == ["frame.jpg"])
        #expect(override.audioPath == nil)
        #expect(project.referenceAudioPath == "theme.mp3")
    }

    @Test func musicRequestEncodesPresignedReferences() throws {
        let reference = BackendMediaUpload.Reference(mimeType: "audio/mpeg", objectKey: "music-inputs/key")
        let request = BackendMusicClient.Request(
            model: "lyria-4", audioReference: reference, prompt: "Piano",
            responseMimeType: "audio/wav", images: []
        )
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let json = try #require(JSONSerialization.jsonObject(with: encoder.encode(request)) as? [String: Any])
        #expect(json["model"] as? String == "lyria-4")
        #expect(json["response_mime_type"] as? String == "audio/wav")
        #expect(json["audio_reference"] as? [String: String] == [
            "mime_type": "audio/mpeg", "object_key": "music-inputs/key"
        ])
        #expect((json["images"] as? [Any])?.isEmpty == true)

        let imageRequest = BackendMusicClient.Request(
            model: "lyria-3.5", audioReference: nil, prompt: "Piano",
            responseMimeType: nil, images: [.init(mimeType: "image/jpeg", objectKey: "image-key")]
        )
        let imageJSON = try #require(JSONSerialization.jsonObject(with: encoder.encode(imageRequest)) as? [String: Any])
        #expect(imageJSON["audio_reference"] == nil)
        #expect(imageJSON["images"] as? [[String: String]] == [["mime_type": "image/jpeg", "object_key": "image-key"]])
    }
}
