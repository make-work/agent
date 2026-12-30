import Darwin
import Foundation
import RepoPromptShared

/// Shared ownership classifier for CE-managed CLI links and wrapper scripts.
/// Missing and dangling symlinks are inspected with lstat/readlink rather than
/// FileManager.fileExists, which follows the target.
package enum ManagedCLIPathPolicy {
    package enum SymlinkClassification: Equatable {
        case missing
        case managedCurrent(destination: String)
        case managedStale(destination: String)
        case unmanaged
    }

    package enum WrapperClassification: Equatable {
        case missing
        case managedCurrent
        case managedOutdated
        case unmanaged
    }

    package static func claudeWrapperMarkers(for identity: MCPFilesystemIdentity = .current) -> [String] {
        guard let label = identity.releaseCounterpart.claudeWrapperCommandName else { return [] }
        return ["# \(label): Claude Code wrapper configured for \(identity.productDisplayName)"] + legacyClaudeWrapperMarkers(for: identity)
    }

    private static func legacyClaudeWrapperMarkers(for identity: MCPFilesystemIdentity) -> [String] {
        switch identity.product {
        case .repoPromptCE:
            [
                "# claude-rp-ce: Claude Code wrapper configured for RepoPrompt CE",
                "# claude-rp: Claude Code wrapper configured for RepoPrompt"
            ]
        case .minibrainAgent:
            []
        }
    }

    package static func classifySymlink(
        at path: String,
        desiredDestination: String,
        managedDestinations: Set<String>,
        fileManager: FileManager = .default
    ) -> SymlinkClassification {
        guard let type = fileType(atPath: path) else { return .missing }
        guard type == mode_t(S_IFLNK),
              let rawDestination = try? fileManager.destinationOfSymbolicLink(atPath: path)
        else { return .unmanaged }

        let destination = resolvedDestination(rawDestination, linkPath: path)
        let desired = standardized(desiredDestination)
        let allowlist = Set(managedDestinations.map(standardized))
        guard destination == desired
            || allowlist.contains(destination)
            || isTranslocatedManagedDestination(destination, allowlist: allowlist)
        else {
            return .unmanaged
        }
        if destination == desired, fileManager.isExecutableFile(atPath: destination) {
            return .managedCurrent(destination: rawDestination)
        }
        return .managedStale(destination: rawDestination)
    }

    package static func classifyWrapper(
        at path: String,
        expectedContent: String,
        identity: MCPFilesystemIdentity = .current,
        fileManager: FileManager = .default
    ) -> WrapperClassification {
        let markers = claudeWrapperMarkers(for: identity)
        guard !markers.isEmpty else { return .unmanaged }
        guard let type = fileType(atPath: path) else { return .missing }
        guard type == mode_t(S_IFREG),
              let content = try? String(contentsOfFile: path, encoding: .utf8) else { return .unmanaged }
        let lines = content.split(whereSeparator: \.isNewline).prefix(8).map(String.init)
        guard markers.contains(where: { lines.contains($0) }) else { return .unmanaged }
        return content.trimmingCharacters(in: .whitespacesAndNewlines) ==
            expectedContent.trimmingCharacters(in: .whitespacesAndNewlines)
            ? .managedCurrent
            : .managedOutdated
    }

    package static func managedDestinations(
        currentBundledCLIPath: String?,
        identity: MCPFilesystemIdentity = .current,
        fileManager: FileManager = .default
    ) -> Set<String> {
        let home = fileManager.homeDirectoryForCurrentUser
        var paths: Set<String> = switch identity.product {
        case .repoPromptCE:
            historicalDestinations(home: home).union([
                identity.withBuildFlavor(.debug).userSpaceCLIURL(fileManager: fileManager).path,
                identity.releaseCounterpart.userSpaceCLIURL(fileManager: fileManager).path
            ])
        case .minibrainAgent:
            installedAppHelpers(for: identity, home: home)
        }
        if let currentBundledCLIPath {
            paths.insert(currentBundledCLIPath)
        }
        return Set(paths.map(standardized))
    }

    /// Locations earlier RepoPrompt CE releases linked to. A link to one is repairable.
    private static func historicalDestinations(home: URL) -> Set<String> {
        let appSupport = home.appendingPathComponent("Library/Application Support/RepoPrompt CE", isDirectory: true)
        return [
            appSupport.appendingPathComponent("repoprompt_ce_cli_debug").path,
            appSupport.appendingPathComponent("repoprompt_ce_cli").path,
            appSupport.appendingPathComponent("repoprompt_cli_debug").path,
            appSupport.appendingPathComponent("repoprompt_cli").path,
            appSupport.appendingPathComponent("DebugApps/RepoPrompt.app/Contents/MacOS/repoprompt-mcp").path,
            "/Applications/RepoPrompt.app/Contents/MacOS/repoprompt-mcp",
            home.appendingPathComponent("Applications/RepoPrompt.app/Contents/MacOS/repoprompt-mcp").path
        ]
    }

    static func bundledHelper(for identity: MCPFilesystemIdentity) -> String {
        "\(identity.appBundleFileName)/Contents/MacOS/\(identity.bundledHelperExecutableName)"
    }

    private static func helperSuffixes(for identity: MCPFilesystemIdentity) -> Set<String> {
        [bundledHelper(for: identity), "\(identity.appBundleFileName)/Contents/MacOS/\(identity.helperLinkName)"]
    }

    /// Where this flavor's own app can be installed. The opposite flavor and other products
    /// are never repairable destinations.
    private static func installedAppHelpers(for identity: MCPFilesystemIdentity, home: URL) -> Set<String> {
        let helpers = helperSuffixes(for: identity)
        let directories = [
            "/Applications",
            home.appendingPathComponent("Applications").path,
            home.appendingPathComponent("Library/Application Support/\(identity.applicationSupportDirectoryName) Apps").path
        ]
        return Set(directories.flatMap { directory in helpers.map { "\(directory)/\($0)" } })
    }

    /// Whether a link names this product's own helper in a copy of the app that is gone, for example one
    /// opened from Downloads and then moved. The name alone does not prove who made the link, so only
    /// an action the user takes on it may replace or remove it.
    package static func isLinkToMovedApp(
        at path: String,
        identity: MCPFilesystemIdentity = .current,
        fileManager: FileManager = .default
    ) -> Bool {
        switch identity.product {
        case .repoPromptCE: return false
        case .minibrainAgent: break
        }
        guard fileType(atPath: path) == mode_t(S_IFLNK),
              let destination = try? fileManager.destinationOfSymbolicLink(atPath: path),
              let suffix = appBundleRelativeSuffix(destination), helperSuffixes(for: identity).contains(suffix)
        else { return false }
        var target = stat()
        return stat(path, &target) != 0 && (errno == ENOENT || errno == ENOTDIR)
    }

    package static func isRecognizedCECommand(
        _ command: String,
        currentBundledCLIPath: String?,
        fileManager: FileManager = .default
    ) -> Bool {
        managedDestinations(currentBundledCLIPath: currentBundledCLIPath, fileManager: fileManager)
            .contains(standardized(command))
    }

    private static func fileType(atPath path: String) -> mode_t? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        return info.st_mode & mode_t(S_IFMT)
    }

    private static func resolvedDestination(_ destination: String, linkPath: String) -> String {
        if destination.hasPrefix("/") { return standardized(destination) }
        let parent = URL(fileURLWithPath: linkPath).deletingLastPathComponent()
        return standardized(parent.appendingPathComponent(destination).path)
    }

    private static func standardized(_ path: String) -> String {
        URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL.path
    }

    /// App Translocation relocates a quarantined app bundle to a randomized,
    /// read-only mount such as
    /// `/private/var/folders/.../AppTranslocation/<uuid>/d/<App>.app/...`.
    /// A user-space CLI link created during a translocated launch therefore
    /// points at a path that is neither the desired destination nor on the
    /// static allowlist, and that path usually vanishes once the app is moved
    /// to a stable location. Treat such a link as a managed (stale) entry when
    /// its app-bundle-relative suffix matches a known managed destination, so it
    /// can be repaired instead of being rejected as unmanaged.
    private static func isTranslocatedManagedDestination(
        _ destination: String,
        allowlist: Set<String>
    ) -> Bool {
        let components = (destination as NSString).pathComponents
        guard components.contains("AppTranslocation"),
              let suffix = appBundleRelativeSuffix(destination)
        else { return false }
        return allowlist.contains { appBundleRelativeSuffix($0) == suffix }
    }

    /// Returns the portion of a path from its last `*.app` component to the end
    /// (e.g. `RepoPrompt CE.app/Contents/MacOS/repoprompt-mcp`), or nil when the
    /// path has no app-bundle component.
    private static func appBundleRelativeSuffix(_ path: String) -> String? {
        let components = (path as NSString).pathComponents
        guard let appIndex = components.lastIndex(where: { $0.hasSuffix(".app") }) else {
            return nil
        }
        return components[appIndex...].joined(separator: "/")
    }
}
