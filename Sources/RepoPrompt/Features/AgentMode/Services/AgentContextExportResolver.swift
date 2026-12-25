import Foundation
import RepoPromptFoundation
import RepoPromptWorkspaceContext

struct AgentContextSelectionSummary: Equatable {
    let totalExplicitFileCount: Int
    let fullFileCount: Int
    let slicedFileCount: Int
    let sliceRangeCount: Int

    static func filesOnly(_ count: Int) -> AgentContextSelectionSummary {
        AgentContextSelectionSummary(
            totalExplicitFileCount: count,
            fullFileCount: count,
            slicedFileCount: 0,
            sliceRangeCount: 0
        )
    }

    var compactText: String {
        fileCountText
    }

    var headlineText: String {
        guard let sliceCountText else { return fileCountText }
        return "\(fileCountText) · \(sliceCountText)"
    }

    private var fileCountText: String {
        "\(totalExplicitFileCount) file\(totalExplicitFileCount == 1 ? "" : "s")"
    }

    private var sliceCountText: String? {
        guard sliceRangeCount > 0 else { return nil }
        return "\(sliceRangeCount) slice\(sliceRangeCount == 1 ? "" : "s")"
    }
}

enum AgentContextExportResolver {
    static func selectionSummary(for selection: StoredSelection) -> AgentContextSelectionSummary {
        let selectedFileKeys = Set(selection.selectedPaths.map(normalizedSelectionKey))
        var explicitFileKeys = selectedFileKeys
        var slicedFileKeys = Set<String>()
        var sliceRangeCount = 0

        for (path, ranges) in selection.slices where !ranges.isEmpty {
            let key = normalizedSelectionKey(path)
            explicitFileKeys.insert(key)
            slicedFileKeys.insert(key)
            sliceRangeCount += ranges.count
        }

        let fullFileKeys = selectedFileKeys.subtracting(slicedFileKeys)

        return AgentContextSelectionSummary(
            totalExplicitFileCount: explicitFileKeys.count,
            fullFileCount: fullFileKeys.count,
            slicedFileCount: slicedFileKeys.count,
            sliceRangeCount: sliceRangeCount
        )
    }

    private static func normalizedSelectionKey(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        let expanded = (trimmed as NSString).expandingTildeInPath
        return expanded.hasPrefix("/") ? StandardizedPath.absolute(expanded) : StandardizedPath.relative(expanded)
    }
}
