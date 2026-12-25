import Foundation
import RepoPromptSettingsCore

// MARK: - FileTreeOption Caption Extension

extension FileTreeOption {
    var caption: String {
        switch self {
        case .none:
            "No project structure map"
        case .auto:
            "Automatically include a project structure map for folders"
        case .files:
            "Include all files in the project structure map"
        case .selected:
            "Include only selected files in the project structure map"
        }
    }
}
