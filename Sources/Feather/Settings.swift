import FeatherCore
import Foundation

extension LLMError {
    /// The panel's main message and optional technical detail. The main message is always a fixed
    /// localized string chosen by status code; the detail is sanitized provider text.
    /// `localizedMessage` stays unchanged for catalogs, Plus auth and other flows.
    var localizedPresentation: (message: String, detail: String?) {
        switch self {
        case .http(401, let message):
            return (localizedMessage, LLMError.httpDetail(status: 401, message: message))
        case .http(402, let message):
            return (
                String(localized: "The provider account is out of credit. Check your billing with the provider.", bundle: .app),
                LLMError.httpDetail(status: 402, message: message)
            )
        case .http(403, let message):
            return (
                String(localized: "The provider refused this request. Check your plan or API key in Settings.", bundle: .app),
                LLMError.httpDetail(status: 403, message: message)
            )
        case .http(let status, let message) where [400, 404, 422].contains(status):
            return (
                String(localized: "The provider rejected the request. Check the model or settings and try again.", bundle: .app),
                LLMError.httpDetail(status: status, message: message)
            )
        case .http(429, let message):
            let main = LLMError.isQuotaMessage(message)
                ? String(localized: "You've used up this period's allowance. It resets when your plan renews.", bundle: .app)
                : String(localized: "The provider is limiting requests right now. Wait a moment and try again.", bundle: .app)
            return (main, LLMError.httpDetail(status: 429, message: message))
        case .http(let status, let message) where (500..<600).contains(status):
            return (localizedMessage, LLMError.httpDetail(status: status, message: message))
        case .http(let status, let message):
            return (
                String(localized: "The provider couldn't complete the request. Try again in a moment.", bundle: .app),
                LLMError.httpDetail(status: status, message: message)
            )
        case .api(let message):
            return (
                String(localized: "The provider could not finish the reply. Try again.", bundle: .app),
                LLMError.sanitizedDetail(message)
            )
        default:
            return (localizedMessage, nil)
        }
    }

    var localizedMessage: String {
        switch self {
        case .missingAPIKey:
            String(localized: "Add an API key in Settings.", bundle: .app)
        case .missingModel:
            String(localized: "Set a model in Settings.", bundle: .app)
        case .invalidBaseURL:
            String(localized: "The base URL in Settings is not valid.", bundle: .app)
        case .http(401, _):
            String(localized: "The provider rejected your sign-in or API key. Check it in Settings.", bundle: .app)
        case .http(429, nil):
            String(localized: "The provider is limiting requests right now. Wait a moment and try again.", bundle: .app)
        case .http(let status, _) where (500..<600).contains(status):
            String(localized: "The provider is having trouble right now (error \(status)). Try again in a moment.", bundle: .app)
        case .http(let status, let message):
            message.map { "\(status): \($0)" } ?? String(localized: "Request failed with status \(status).", bundle: .app)
        case .api(let message):
            message
        case .refused:
            String(localized: "The model declined this request.", bundle: .app)
        case .timedOut:
            String(localized: "The model took more than 1 minute to respond. Try again or choose a faster model in Settings.", bundle: .app)
        case .stalled:
            String(localized: "The reply stopped arriving. Try again.", bundle: .app)
        case .network:
            String(localized: "Feather could not reach the provider. Check your connection and try again.", bundle: .app)
        }
    }
}
