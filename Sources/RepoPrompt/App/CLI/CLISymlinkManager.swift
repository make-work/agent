import Foundation
import OSLog
import RepoPromptProcess
import RepoPromptShared

/// Maintains the current product's user-space link. The link is repaired only
/// when its existing destination is on that product's managed allowlist.
enum CLISymlinkManagerUserSpace {
    private static let logger = Logger(
        subsystem: "CLI.SymlinkMgr",
        category: "install"
    )

    static let identity = MCPFilesystemIdentity.current

    static var bundledLinkTarget: URL? {
        guard let helper = Bundle.main.url(forAuxiliaryExecutable: identity.bundledHelperExecutableName) else { return nil }
        switch identity.product {
        case .repoPromptCE: return helper
        case .minibrainAgent:
            let link = helper.deletingLastPathComponent().appendingPathComponent(identity.helperLinkName)
            guard (try? FileManager.default.destinationOfSymbolicLink(atPath: link.path)) == helper.lastPathComponent else { return nil }
            return link
        }
    }

    static var userSymlinkPath: String {
        identity.userSpaceCLIURL().path
    }

    enum LinkFailure: LocalizedError, Equatable {
        case helperMissing
        case unsupportedPath(String)
        case unavailable(path: String, reason: String)

        var errorDescription: String? {
            switch self {
            case .helperMissing:
                "\(identity.sentenceName) is missing its command line helper. Reinstall the app, then try again."
            case let .unsupportedPath(path):
                "\(path) contains whitespace, which MCP clients cannot launch reliably. Link \(identity.sentenceName)'s helper from a path without spaces and configure the client with that path."
            case let .unavailable(path, reason):
                "The \(identity.sentenceName) command is not available at \(path). \(reason)"
            }
        }
    }

    /// The command to show for the current product. For Minibrain this is only a label:
    /// anything that writes or launches it goes through `requireStableCLIPath()`.
    static var stableCLIPath: String {
        switch identity.product {
        case .repoPromptCE: repairedOrBundledCLIPath
        case .minibrainAgent: userSymlinkPath
        }
    }

    /// The command an integration may store or launch. Minibrain has no substitute for its
    /// own link, so an occupied, misdirected or unusable path is an error. Pass `repairsMovedApp`
    /// only when the user asked to install or update the command.
    static func requireStableCLIPath(repairsMovedApp: Bool = false) throws -> String {
        switch identity.product {
        case .repoPromptCE:
            return repairedOrBundledCLIPath
        case .minibrainAgent:
            guard let helper = bundledLinkTarget else { throw LinkFailure.helperMissing }
            return try requireLink(at: URL(fileURLWithPath: userSymlinkPath), helper: helper, repairsMovedApp: repairsMovedApp)
        }
    }

    static func requireLink(at link: URL, helper: URL, repairsMovedApp: Bool = false) throws -> String {
        guard link.path.hasPrefix("/"), link.path.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else {
            throw LinkFailure.unsupportedPath(link.path)
        }
        do {
            try installLink(at: link, helper: helper, repairsMovedApp: repairsMovedApp)
        } catch {
            throw LinkFailure.unavailable(path: link.path, reason: error.localizedDescription)
        }
        guard validateSymlink(userSymlinkURL: link, bundledCLIURL: helper) else {
            throw LinkFailure.unavailable(path: link.path, reason: "Open the installed app again to repair it.")
        }
        return link.path
    }

    private static var repairedOrBundledCLIPath: String {
        guard let cliURL = bundledLinkTarget else {
            logger.error("Bundled CLI not found")
            return userSymlinkPath
        }
        _ = ensureLocalSymlink(userSymlinkURL: URL(fileURLWithPath: userSymlinkPath), bundledCLIURL: cliURL)
        if validateSymlink(userSymlinkURL: URL(fileURLWithPath: userSymlinkPath), bundledCLIURL: cliURL) {
            return userSymlinkPath
        }
        logger.info("Managed symlink unavailable, falling back to bundle path: \(cliURL.path)")
        return cliURL.path
    }

    static func validateSymlink() -> Bool {
        guard let cliURL = bundledLinkTarget else { return false }
        return validateSymlink(userSymlinkURL: URL(fileURLWithPath: userSymlinkPath), bundledCLIURL: cliURL)
    }

    static func ensureLocalSymlink() {
        guard let cliURL = bundledLinkTarget else {
            logger.error("Bundled CLI not found")
            return
        }
        _ = ensureLocalSymlink(userSymlinkURL: URL(fileURLWithPath: userSymlinkPath), bundledCLIURL: cliURL)
    }

    @discardableResult
    static func ensureLocalSymlink(
        userSymlinkURL: URL,
        bundledCLIURL: URL,
        fileManager: FileManager = .default,
        beforeCommit: (() -> Void)? = nil
    ) -> Bool {
        do {
            try installLink(
                at: userSymlinkURL,
                helper: bundledCLIURL,
                fileManager: fileManager,
                beforeCommit: beforeCommit
            )
        } catch {
            logger.error("Failed to install managed user-space symlink: \(error.localizedDescription)")
            return false
        }
        return validateSymlink(userSymlinkURL: userSymlinkURL, bundledCLIURL: bundledCLIURL, fileManager: fileManager)
    }

    private static func installLink(
        at link: URL,
        helper: URL,
        repairsMovedApp: Bool = false,
        fileManager: FileManager = .default,
        beforeCommit: (() -> Void)? = nil
    ) throws {
        let directory = link.deletingLastPathComponent()
        switch identity.product {
        case .repoPromptCE:
            try fileManager.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o755]
            )
        case .minibrainAgent:
            try UserSpaceCLIDirectory.prepare(directory)
        }

        let allowlist = ManagedCLIPathPolicy.managedDestinations(currentBundledCLIPath: helper.path, fileManager: fileManager)
        func classification(_ path: String) -> ManagedCLIPathPolicy.SymlinkClassification {
            ManagedCLIPathPolicy.classifySymlink(
                at: path,
                desiredDestination: helper.path,
                managedDestinations: allowlist,
                fileManager: fileManager
            )
        }
        func leftByMovedApp(_ path: String) -> Bool {
            ManagedCLIPathPolicy.isLinkToMovedApp(at: path, fileManager: fileManager)
        }
        switch classification(link.path) {
        case .managedCurrent: return
        case .unmanaged:
            guard leftByMovedApp(link.path) else { throw UserSpaceCLIDirectory.Failure.occupied(path: link.path) }
            guard repairsMovedApp else { throw UserSpaceCLIDirectory.Failure.movedApp(path: link.path) }
        case .missing, .managedStale: break
        }

        let temporary = UserSpaceCLIDirectory.temporaryEntry(for: link)
        try fileManager.createSymbolicLink(atPath: temporary.path, withDestinationPath: helper.path)
        try UserSpaceCLIDirectory.commit(
            temporary,
            to: link,
            ownership: { repairsMovedApp && leftByMovedApp($0) ? .managed : classification($0).ownership },
            beforeCommit: beforeCommit
        )
    }

    /// Removes the current product's link and nothing else. Only the user asks for this, so it includes
    /// a link that a moved copy of the app left behind.
    static func removeLink(at link: URL, helper: URL) throws {
        let allowlist = ManagedCLIPathPolicy.managedDestinations(currentBundledCLIPath: helper.path)
        try UserSpaceCLIDirectory.remove(link) {
            ManagedCLIPathPolicy.isLinkToMovedApp(at: $0)
                ? .managed
                : ManagedCLIPathPolicy.classifySymlink(at: $0, desiredDestination: helper.path, managedDestinations: allowlist).ownership
        }
    }

    static func validateSymlink(
        userSymlinkURL: URL,
        bundledCLIURL: URL,
        fileManager: FileManager = .default
    ) -> Bool {
        let classification = ManagedCLIPathPolicy.classifySymlink(
            at: userSymlinkURL.path,
            desiredDestination: bundledCLIURL.path,
            managedDestinations: ManagedCLIPathPolicy.managedDestinations(
                currentBundledCLIPath: bundledCLIURL.path,
                fileManager: fileManager
            ),
            fileManager: fileManager
        )
        guard case .managedCurrent = classification else { return false }
        return fileManager.isExecutableFile(atPath: bundledCLIURL.path)
    }
}

private extension ManagedCLIPathPolicy.SymlinkClassification {
    var ownership: UserSpaceCLIDirectory.Ownership {
        switch self {
        case .missing: .missing
        case .managedCurrent, .managedStale: .managed
        case .unmanaged: .unmanaged
        }
    }
}
