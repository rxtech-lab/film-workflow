import Foundation
import SwiftData

@MainActor
enum ImageGenerationService {
    @discardableResult
    static func generate(
        project: ImageGenProject,
        context: ModelContext,
        config: AppConfig
    ) async throws -> GeneratedImage {
        #if !FILM_CORE
        if let remote = RemoteGeneration(context) {
            let model = project.subscriptionModel.isEmpty ? config.subscriptionImageModel : project.subscriptionModel
            return try await remote.take("generate.image", id: project.id, model: model,
                                         type: GeneratedImage.self, key: \.id)
        }
        #endif
        try AIRoute.requireSubscription()
        let result = try await BackendImageClient.generate(project: project, config: config)

        let relativePath = try ProjectStorage.forContainer(context.container).saveImage(result.imageData, fileExtension: result.fileExtension)
        let generated = GeneratedImage(
            imageFilePath: relativePath,
            prompt: project.prompt,
            project: project
        )
        if let id = FlowcyRequest.takeID { generated.id = id }
        context.insert(generated)
        project.updatedAt = Date()
        return generated
    }
}
