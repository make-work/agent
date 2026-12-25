import Foundation
import RepoPromptDomainRuntime
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore

extension DiffParser {
    convenience init(fileManager: WorkspaceFilesViewModel) {
        self.init(fileSource: WorkspaceDiffParserFileSource(fileManager: fileManager))
    }
}

/// Resolves and reads live workspace files directly from `WorkspaceFileContextStore`.
private struct WorkspaceDiffParserFileSource: DiffParserFileSource {
    let fileManager: WorkspaceFilesViewModel

    func pathLocation(_ path: String, exactMatchOnly: Bool) async -> DiffParserFileLocation? {
        let store = await fileManager.workspaceFileContextStore
        let selectedPaths = await Set(fileManager.selectedFiles.map(\.fullPath))
        guard let result = await store.lookupPath(
            WorkspacePathLookupRequest(
                userPath: path,
                profile: exactMatchOnly ? .moveSourceExact : .uiAssisted,
                rootScope: .allLoaded,
                selectedFileFullPaths: selectedPaths
            )
        ) else {
            return nil
        }
        return DiffParserFileLocation(
            rootPath: result.location.rootPath,
            correctedPath: result.location.correctedPath,
            rootIdentifier: result.location.rootID
        )
    }

    func readFile(at location: DiffParserFileLocation) async -> DiffParserFileContent? {
        let store = await fileManager.workspaceFileContextStore
        let resolvedFile: WorkspaceFileRecord?
        if let rootID = location.rootIdentifier {
            resolvedFile = await store.file(rootID: rootID, relativePath: location.correctedPath)
        } else {
            let fullPath = StandardizedPath.join(
                standardizedRoot: StandardizedPath.absolute(location.rootPath),
                standardizedRelativePath: StandardizedPath.relative(location.correctedPath)
            )
            resolvedFile = await store.lookupPath(
                WorkspacePathLookupRequest(
                    userPath: fullPath,
                    profile: .moveSourceExact,
                    rootScope: .allLoaded
                )
            )?.file
        }
        guard let file = resolvedFile else { return nil }
        let content = try? await store.readContent(
            rootID: file.rootID,
            relativePath: file.standardizedRelativePath
        )
        return DiffParserFileContent(content: content)
    }
}
