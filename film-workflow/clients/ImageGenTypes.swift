import Foundation

enum ImageGenError: LocalizedError {
    case noImageInResponse

    var errorDescription: String? { "Flowcy returned no image data." }
}

struct ImageGenResult {
    /// The decoded image bytes.
    let imageData: Data
    /// File extension to save under (without dot), e.g. "png", "jpg", "webp".
    let fileExtension: String
}
