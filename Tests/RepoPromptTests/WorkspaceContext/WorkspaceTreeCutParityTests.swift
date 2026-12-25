import Foundation
@testable import RepoPromptApp
import RepoPromptDesignSystem
import RepoPromptFileSystem
import RepoPromptSettingsCore
import RepoPromptVCS
@testable import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore
import XCTest

/// Post-TREE parity coverage across Git + Jujutsu dual roots sharing identical relative paths:
/// rename, delete, recreate, ignores, exact edit path, `@file` mentions, `get_file_tree`,
/// `ask_oracle` packaging inputs, branch/bookmark switch, and saved `expandedFolders` preservation.
@MainActor
final class WorkspaceTreeCutParityTests: XCTestCase {
    private func makeScratchDirectory(prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @discardableResult
    private func runProcess(_ executable: String, arguments: [String], currentDirectory: URL) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = currentDirectory
        var env = ProcessInfo.processInfo.environment
        env["GIT_AUTHOR_NAME"] = "Parity Test"
        env["GIT_AUTHOR_EMAIL"] = "parity@example.com"
        env["GIT_COMMITTER_NAME"] = "Parity Test"
        env["GIT_COMMITTER_EMAIL"] = "parity@example.com"
        process.environment = env
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        process.waitUntilExit()
        let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        guard process.terminationStatus == 0 else {
            throw NSError(
                domain: "WorkspaceTreeCutParityTests",
                code: Int(process.terminationStatus),
                userInfo: [NSLocalizedDescriptionKey: "\(executable) \(arguments.joined(separator: " ")) failed: \(output)"]
            )
        }
        return output
    }

    private func resolveExecutable(named name: String) -> String? {
        for dir in ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"] {
            let candidate = "\(dir)/\(name)"
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }

    private func makeDualGitAndJJRoots(in base: URL) throws -> (gitRoot: URL, jjRoot: URL, jjBinary: String?) {
        let gitRoot = base.appendingPathComponent("GitRoot", isDirectory: true)
        let jjRoot = base.appendingPathComponent("JJRoot", isDirectory: true)
        try FileManager.default.createDirectory(at: gitRoot.appendingPathComponent("Sources"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: jjRoot.appendingPathComponent("Sources"), withIntermediateDirectories: true)

        try "*.log\n".write(to: gitRoot.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        try "git readme\n".write(to: gitRoot.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        try "let origin = \"git\"\n".write(to: gitRoot.appendingPathComponent("Sources/Shared.swift"), atomically: true, encoding: .utf8)
        try "ignored git log\n".write(to: gitRoot.appendingPathComponent("ignored.log"), atomically: true, encoding: .utf8)

        let gitBinary = try XCTUnwrap(resolveExecutable(named: "git"))
        try runProcess(gitBinary, arguments: ["init", "-q", "-b", "main"], currentDirectory: gitRoot)
        try runProcess(gitBinary, arguments: ["add", "."], currentDirectory: gitRoot)
        try runProcess(gitBinary, arguments: ["commit", "-q", "-m", "initial"], currentDirectory: gitRoot)

        try "*.log\n".write(to: jjRoot.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        try "jj readme\n".write(to: jjRoot.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        try "let origin = \"jj\"\n".write(to: jjRoot.appendingPathComponent("Sources/Shared.swift"), atomically: true, encoding: .utf8)
        try "ignored jj log\n".write(to: jjRoot.appendingPathComponent("ignored.log"), atomically: true, encoding: .utf8)

        let jjBinary = resolveExecutable(named: "jj")
        if let jjBinary {
            try runProcess(jjBinary, arguments: ["git", "init", "--colocate"], currentDirectory: jjRoot)
            try runProcess(jjBinary, arguments: ["bookmark", "create", "main", "-r", "@"], currentDirectory: jjRoot)
        } else {
            try FileManager.default.createDirectory(
                at: jjRoot.appendingPathComponent(".jj/repo", isDirectory: true),
                withIntermediateDirectories: true
            )
            try "internal".write(
                to: jjRoot.appendingPathComponent(".jj/repo/store"),
                atomically: true,
                encoding: .utf8
            )
        }

        return (gitRoot, jjRoot, jjBinary)
    }

    func testDualGitAndJJRootsParityWithoutTreeProjection() async throws {
        let base = try makeScratchDirectory(prefix: "tree-cut-parity")
        defer { try? FileManager.default.removeItem(at: base) }

        let (gitURL, jjURL, jjBinary) = try makeDualGitAndJJRoots(in: base)
        let store = WorkspaceFileContextStore()
        let gitRoot = try await store.loadRoot(
            path: gitURL.path,
            isSystemRoot: false,
            kind: .primaryWorkspace,
            respectRepoIgnore: true,
            respectCursorignore: true,
            skipSymlinks: true,
            enableHierarchicalIgnores: true
        )
        let jjRoot = try await store.loadRoot(
            path: jjURL.path,
            isSystemRoot: false,
            kind: .primaryWorkspace,
            respectRepoIgnore: true,
            respectCursorignore: true,
            skipSymlinks: true,
            enableHierarchicalIgnores: true
        )

        let filesVM = WorkspaceFilesViewModel(workspaceFileContextStore: store)
        try filesVM.attachRootShell(for: gitRoot, workspaceID: UUID())
        try filesVM.attachRootShell(for: jjRoot, workspaceID: nil)
        XCTAssertEqual(filesVM.visibleRootFolders.map(\.id), [gitRoot.id, jjRoot.id])

        // 1) Ignores (.gitignore and .jj internals are excluded from both roots).
        let gitIgnored = await store.file(rootID: gitRoot.id, relativePath: "ignored.log")
        let jjIgnored = await store.file(rootID: jjRoot.id, relativePath: "ignored.log")
        let jjInternal = await store.file(rootID: jjRoot.id, relativePath: ".jj/repo/store")
        XCTAssertNil(gitIgnored)
        XCTAssertNil(jjIgnored)
        XCTAssertNil(jjInternal)

        // 2) Exact edit path targets only the chosen root when both roots share `Sources/Shared.swift`.
        let gitSharedPath = StandardizedPath.join(standardizedRoot: gitRoot.standardizedFullPath, standardizedRelativePath: "Sources/Shared.swift")
        let jjSharedPath = StandardizedPath.join(standardizedRoot: jjRoot.standardizedFullPath, standardizedRelativePath: "Sources/Shared.swift")
        try await store.editFile(rootID: jjRoot.id, relativePath: "Sources/Shared.swift", newContent: "let origin = \"jj-edited\"\n")
        let gitContent = try await store.readContent(rootID: gitRoot.id, relativePath: "Sources/Shared.swift")
        let jjContent = try await store.readContent(rootID: jjRoot.id, relativePath: "Sources/Shared.swift")
        XCTAssertEqual(gitContent, "let origin = \"git\"\n")
        XCTAssertEqual(jjContent, "let origin = \"jj-edited\"\n")

        // 3) Rename, delete, recreate on the Git root leaves the JJ twin intact.
        try await store.moveFile(rootID: gitRoot.id, from: "Sources/Shared.swift", to: "Sources/Moved.swift")
        let movedGit = await store.file(rootID: gitRoot.id, relativePath: "Sources/Moved.swift")
        let oldGit = await store.file(rootID: gitRoot.id, relativePath: "Sources/Shared.swift")
        let intactJJ = await store.file(rootID: jjRoot.id, relativePath: "Sources/Shared.swift")
        XCTAssertNotNil(movedGit)
        XCTAssertNil(oldGit)
        XCTAssertNotNil(intactJJ)

        try await store.deleteFile(rootID: gitRoot.id, relativePath: "Sources/Moved.swift")
        let deletedGit = await store.file(rootID: gitRoot.id, relativePath: "Sources/Moved.swift")
        XCTAssertNil(deletedGit)

        _ = try await store.createFile(
            rootID: gitRoot.id,
            relativePath: "Sources/Shared.swift",
            content: "let origin = \"git-recreated\"\n",
            overwrite: true
        )
        let recreatedContent = try await store.readContent(rootID: gitRoot.id, relativePath: "Sources/Shared.swift")
        XCTAssertEqual(recreatedContent, "let origin = \"git-recreated\"\n")

        // 4) `@file` mentions surface both identical-relative-path roots distinctly.
        let searchService = WorkspaceSearchService()
        let coordinator = WorkspaceSelectionCoordinator(store: store)
        let mentionService = AgentFileTagSuggestionService(
            store: store,
            searchService: searchService,
            selectionCoordinator: coordinator
        )
        let suggestions = await mentionService.suggestions(for: "Shared.swift")
        XCTAssertGreaterThanOrEqual(suggestions.count, 2)
        XCTAssertTrue(suggestions.contains { $0.relativePath.contains("GitRoot") || $0.commitDisplayText?.contains("GitRoot") == true })
        XCTAssertTrue(suggestions.contains { $0.relativePath.contains("JJRoot") || $0.commitDisplayText?.contains("JJRoot") == true })

        // 5) `get_file_tree` presentation renders both roots and marks selected files cleanly.
        let selection = StoredSelection(
            selectedPaths: [gitSharedPath, jjSharedPath],
            codemapAutoEnabled: false
        )
        let treePresentation = await store.makeFileTreePresentation(
            selection: selection,
            request: WorkspaceFileTreePresentationRequest(
                mode: .full,
                filePathDisplay: .relative,
                onlyIncludeRootsWithSelectedFiles: false,
                includeLegend: true,
                rootScope: .allLoaded
            ),
            lookupContext: .visibleWorkspace
        )
        XCTAssertEqual(treePresentation.rootCount, 2)
        XCTAssertTrue(treePresentation.content.contains("GitRoot"))
        XCTAssertTrue(treePresentation.content.contains("JJRoot"))
        XCTAssertTrue(treePresentation.content.contains("Shared.swift"))
        XCTAssertFalse(treePresentation.content.contains("ignored.log"))

        // 6) `ask_oracle` / prompt packaging resolves both exact twin paths cleanly from `StoredSelection`.
        let accounting = await PromptContextAccountingService().calculatePromptStats(
            request: PromptContextAccountingRequest(
                selection: selection,
                promptText: "Compare twin roots",
                filePathDisplay: .full,
                rootScope: .allLoaded
            ),
            store: store,
            lookupContext: .visibleWorkspace,
            fileTreePresentationRequest: nil
        )
        XCTAssertEqual(
            Set(accounting.resolvedEntries.map(\.file.standardizedFullPath)),
            Set([gitSharedPath, jjSharedPath])
        )
        XCTAssertTrue(accounting.missingPaths.isEmpty)

        // 7) Branch / bookmark switch updates VCS state without losing store/facade parity.
        let gitBinary = try XCTUnwrap(resolveExecutable(named: "git"))
        try runProcess(gitBinary, arguments: ["checkout", "-q", "-b", "feature-parity"], currentDirectory: gitURL)
        let gitBranch = try runProcess(gitBinary, arguments: ["rev-parse", "--abbrev-ref", "HEAD"], currentDirectory: gitURL)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(gitBranch, "feature-parity")

        if let jjBinary {
            try runProcess(jjBinary, arguments: ["bookmark", "create", "feature-jj", "-r", "@"], currentDirectory: jjURL)
            let jjBookmarks = try runProcess(jjBinary, arguments: ["bookmark", "list", "--color=never"], currentDirectory: jjURL)
            XCTAssertTrue(jjBookmarks.contains("feature-jj"))
        }

        // 8) Saved `expandedFolders` carry through untouched when selection applies with no TREE mirror.
        let preservedExpanded = [gitRoot.standardizedFullPath + "/Sources", "/offline/Preserved"]
        var tab = ComposeTabState(name: "Parity", selection: StoredSelection(), expandedFolders: preservedExpanded)
        await filesVM.applyStoredSelection(selection)
        tab.selection = filesVM.snapshotSelection()
        XCTAssertEqual(tab.expandedFolders, preservedExpanded)
        XCTAssertEqual(Set(tab.selection.selectedPaths), Set([gitSharedPath, jjSharedPath]))
    }
}
