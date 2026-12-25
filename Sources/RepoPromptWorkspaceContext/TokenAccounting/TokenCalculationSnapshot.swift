import Foundation
import RepoPromptFoundation

package struct PromptFileEntrySnapshot {
    package let fileID: UUID
    package let relativePath: String
    package let renderedDisplayPath: String
    package let ranges: [LineRange]?
    package let cachedFullTokenCount: Int?
    package let loadedContent: String?
    package init(
        fileID: UUID,
        relativePath: String,
        renderedDisplayPath: String,
        ranges: [LineRange]?,
        cachedFullTokenCount: Int?,
        loadedContent: String?
    ) {
        self.fileID = fileID
        self.relativePath = relativePath
        self.renderedDisplayPath = renderedDisplayPath
        self.ranges = ranges
        self.cachedFullTokenCount = cachedFullTokenCount
        self.loadedContent = loadedContent
    }
}

package enum TokenCalculationFileTreeInput {
    case none
    case rendered(String)
    case snapshot(FileTreeSelectionSnapshot)
}

package struct TokenCalculationSnapshot {
    package let promptText: String
    package let selectedInstructionsText: String
    package let duplicateUserInstructionsAtTop: Bool
    package let promptEntries: [PromptFileEntrySnapshot]
    package let fileTree: TokenCalculationFileTreeInput
    package init(
        promptText: String,
        selectedInstructionsText: String,
        duplicateUserInstructionsAtTop: Bool,
        promptEntries: [PromptFileEntrySnapshot],
        fileTree: TokenCalculationFileTreeInput
    ) {
        self.promptText = promptText
        self.selectedInstructionsText = selectedInstructionsText
        self.duplicateUserInstructionsAtTop = duplicateUserInstructionsAtTop
        self.promptEntries = promptEntries
        self.fileTree = fileTree
    }
}
