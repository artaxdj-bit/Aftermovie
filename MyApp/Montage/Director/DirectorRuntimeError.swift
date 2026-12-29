import Foundation

nonisolated enum DirectorRuntimeError: LocalizedError {
    case invalidStructure, tokenLimit, timeout, busy, inaccessibleModel, promptTooLong
    var errorDescription: String? {
        switch self {
        case .invalidStructure: "Gemma returned an invalid Director document."
        case .tokenLimit: "Gemma did not complete the Director document within the output limit."
        case .timeout: "Gemma Director exceeded its inference time limit."
        case .busy: "Gemma is finishing another request. Please retry shortly."
        case .inaccessibleModel: "Local Gemma model is unavailable. Select the model folder and retry."
        case .promptTooLong: "The Director brief is limited to 4000 characters."
        }
    }
}
