import Foundation
import RepoPromptFileSystem
import RepoPromptSettingsCore

/// File tree build result with marker flags
package struct FileTreeResult {
    package let tree: String
    package let usedSelectedMarker: Bool
    package let wasTruncated: Bool
    package let note: String?
    package var usesLegend: Bool {
        usedSelectedMarker
    }

    package init(
        tree: String,
        usedSelectedMarker: Bool,
        wasTruncated: Bool,
        note: String?
    ) {
        self.tree = tree
        self.usedSelectedMarker = usedSelectedMarker
        self.wasTruncated = wasTruncated
        self.note = note
    }
}

/// Namespace for immutable file-tree presentation.
package enum CodeMapExtractor {}
