import SwiftUI

extension CaptionProgress {
    var title: LocalizedStringKey {
        switch self {
        case .preparing: return "Preparing audio…"
        case .downloadingModel: return "Downloading model…"
        case .loadingModel: return "Loading model…"
        case .uploading: return "Uploading audio…"
        case .waitingForProvider: return "Transcribing…"
        case .transcribing: return "Transcribing…"
        case .aligning: return "Aligning to your script…"
        case .buildingCues: return "Building captions…"
        case .reviewingWithAI: return "Choosing where to break captions…"
        case .translating: return "Translating captions…"
        }
    }
}
