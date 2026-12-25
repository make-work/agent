import Foundation

package enum MCPBackend: String, CaseIterable, Equatable {
    case app
}

package enum MCPBackendSelectionError: Error, Equatable {
    case headlessRemoved
    case invalidValue(String)
    case duplicateFlag

    package var cliMessage: String {
        switch self {
        case .headlessRemoved:
            "Error: --backend headless has been removed; use --backend app (or omit --backend) to connect to the running app."
        case .invalidValue:
            "Error: --backend requires 'app'."
        case .duplicateFlag:
            "Error: --backend may be specified only once."
        }
    }
}

package enum MCPBackendSelection {
    package static func parse(_ raw: String) -> Result<MCPBackend, MCPBackendSelectionError> {
        switch raw.lowercased() {
        case "app":
            .success(.app)
        case "headless":
            .failure(.headlessRemoved)
        default:
            .failure(.invalidValue(raw))
        }
    }
}
