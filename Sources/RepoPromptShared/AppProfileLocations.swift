// Modified by Make Work Ltd.

import Darwin
import Foundation

/// Hosted XCTest can load the app, and SwiftPM workers can omit the configuration variable.
package enum XCTestProcessEnvironment {
    package static var isUnitTestProcess: Bool {
        let process = ProcessInfo.processInfo
        if process.processName == "xctest"
            || process.arguments.first?.split(separator: "/").contains(where: { $0.hasSuffix(".xctest") }) == true
            || NSClassFromString("XCTestCase") != nil
        {
            return true
        }
        // In Release, only process-intrinsic checks count; inherited Xcode environment variables
        // must never redirect production storage into an ephemeral XCTest directory.
        #if DEBUG
            return process.environment["XCTestConfigurationFilePath"] != nil
                || process.environment["XCInjectBundleInto"] != nil
        #else
            return false
        #endif
    }
}

/// Application-state locations, not repository editing authority. Build flavor is
/// compiled into the product; an environment variable/profile path cannot elevate it.
public struct AppProfileLocations: Sendable {
    public let identity: MCPFilesystemIdentity
    public let profileName: String
    public let homeDirectory: URL
    private let protectedCustomRoots: [URL]

    public init(
        identity: MCPFilesystemIdentity,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        profileName: String = "default",
        releaseCustomStorageRoots: [URL]? = nil
    ) {
        self.identity = identity
        self.profileName = profileName
        self.homeDirectory = homeDirectory
        // Capture read-only release preferences at profile composition, not on
        // every workspace/session write. A changed selection is picked up by
        // the next runtime composition; canonical/symlink checks still run per IO.
        // Minibrain reads other products' domains only while admitting a custom root.
        let probesAtComposition = switch identity.product {
        case .repoPromptCE: identity.isolatesState
        case .minibrainAgent: false
        }
        protectedCustomRoots = releaseCustomStorageRoots.map { identity.isolatesState ? $0 : [] }
            ?? (probesAtComposition ? Self.foreignCustomRoots(identity: identity) : [])
    }

    public static let current = AppProfileLocations(identity: .current)

    package static let currentDomainRuntimeStorageDirectory = domainRuntimeStorageDirectory(
        defaultDirectory: current.applicationSupportRoot
    )

    package static let currentDomainRuntimeWorkspaceDirectory = currentDomainRuntimeStorageDirectory
        .appendingPathComponent("Workspaces", isDirectory: true)

    /// Normalize the existing temp parent before appending the unique child. Foundation may
    /// retain /var; policy resolves the physical root and rejects symlinks below that root.
    private static let xctestRuntimeStorageDirectory = FileManager.default.temporaryDirectory
        .resolvingSymlinksInPath()
        .appendingPathComponent("RepoPrompt-DomainRuntime-XCTest-\(UUID().uuidString)", isDirectory: true)

    package static let testSandboxEnvironmentKey = "REPOPROMPT_TEST_SANDBOX_ROOT"
    private static let testSandboxMarkerFileName = ".issue944-test-sandbox"

    /// Whether `directory` already lives inside a verified test sandbox (`REPOPROMPT_TEST_SANDBOX_ROOT`
    /// with its sandbox marker) or a macOS temporary directory (`/tmp`, `/private/tmp`, or Darwin user
    /// temp `/var/folders/<bucket>/<id>/T`).
    package static func isSandboxedTestStorageDirectory(
        _ directory: URL,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        guard directory.isFileURL, directory.path.hasPrefix("/") else { return false }
        let resolved = directory.standardizedFileURL.resolvingSymlinksInPath()
        if let rawSandbox = environment[testSandboxEnvironmentKey],
           !rawSandbox.isEmpty,
           rawSandbox.hasPrefix("/")
        {
            let sandbox = URL(fileURLWithPath: rawSandbox, isDirectory: true)
                .standardizedFileURL
                .resolvingSymlinksInPath()
            if sandbox.path != "/",
               resolved.pathComponents.count > sandbox.pathComponents.count,
               resolved.pathComponents.starts(with: sandbox.pathComponents),
               FileManager.default.fileExists(
                   atPath: sandbox.appendingPathComponent(testSandboxMarkerFileName).path
               )
            {
                return true
            }
        }
        return isTemporaryDirectoryDescendant(resolved)
    }

    private static func isTemporaryDirectoryDescendant(_ resolvedURL: URL) -> Bool {
        let components = resolvedURL.path.split(separator: "/")
        guard !components.isEmpty, !components.contains("..") else { return false }
        let start = components.first == "private" ? 1 : 0
        let suffix = components.dropFirst(start)
        if suffix.first == "tmp" {
            return suffix.count > 1
        }
        return suffix.starts(with: ["var", "folders"])
            && suffix.count > 5
            && suffix.dropFirst(4).first == "T"
    }

    /// Resolve only implicit runtime roots. Explicit profiles and workspace storage selections
    /// keep their existing paths; the in-process fallback is shared by all default consumers.
    /// When XCTest already runs inside a sandboxed or temporary `HOME`, keep `defaultDirectory`
    /// unmodified so domain runtime storage stays unified with default workspace and session
    /// storage. Unsandboxed XCTest processes still isolate to a process-local temporary root.
    package static func domainRuntimeStorageDirectory(
        defaultDirectory: URL,
        overrideDirectory: URL? = nil,
        isUnitTestProcess: Bool = XCTestProcessEnvironment.isUnitTestProcess,
        testDirectory: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        if let overrideDirectory { return overrideDirectory }
        guard isUnitTestProcess else { return defaultDirectory }
        if isSandboxedTestStorageDirectory(defaultDirectory, environment: environment) {
            return defaultDirectory
        }
        return testDirectory ?? xctestRuntimeStorageDirectory
    }

    public var profileIdentifier: String {
        profileName
    }

    public var applicationSupportRoot: URL {
        applicationSupportDirectory.appendingPathComponent(identity.applicationStateDirectoryName, isDirectory: true)
    }

    public var workspaceRoot: URL {
        applicationSupportRoot.appendingPathComponent("Workspaces", isDirectory: true)
    }

    public var savedPromptsRoot: URL {
        applicationSupportDirectory.appendingPathComponent(identity.savedPromptsRelativePath, isDirectory: true)
    }

    /// Beside the state directory: archived profiles and unpublished first-run stages.
    public var recoveryRoot: URL {
        applicationSupportDirectory.appendingPathComponent(identity.debugRecoveryDirectoryName, isDirectory: true)
    }

    public var preferencesDomain: String {
        identity.preferencesDomain
    }

    private var applicationSupportDirectory: URL {
        homeDirectory.appendingPathComponent("Library/Application Support", isDirectory: true)
    }

    /// The read-only profile this build may seed from.
    public var releaseCounterpart: Self {
        Self(identity: identity.releaseCounterpart, homeDirectory: homeDirectory)
    }

    /// Read-only sources and other products' state are never a fallback write destination.
    public var releaseStateRoots: [URL] {
        identity.protectedStateRelativePaths.map { applicationSupportDirectory.appendingPathComponent($0, isDirectory: true) }
    }

    public func validateWritableRoot(_ url: URL, additionalReleaseRoots: [URL] = []) throws {
        guard identity.isolatesState else { return }
        guard url.isFileURL, url.path.hasPrefix("/"), url.path != "/" else { throw ProfileLocationError.invalidRoot(url.path) }
        try validateDirectory(url)
        try validateProtectedPath(url, additionalReleaseRoots: additionalReleaseRoots, rejectAncestors: true)
    }

    private func validateDirectory(_ url: URL) throws {
        var status = stat()
        if lstat(url.path, &status) == 0 {
            guard status.st_mode & S_IFMT == S_IFDIR else { throw ProfileLocationError.notDirectory(url.path) }
        } else if errno != ENOENT { throw ProfileLocationError.unavailable(url.path) }
    }

    private func validateProtectedPath(_ url: URL, additionalReleaseRoots: [URL], rejectAncestors: Bool) throws {
        try validateProtectedPath(
            url, ProfilePathIdentity(url),
            protected: protectedPathIdentities(additionalReleaseRoots: additionalReleaseRoots), rejectAncestors: rejectAncestors
        )
    }

    private func validateProtectedPath(_ url: URL, _ candidate: ProfilePathIdentity, protected: [ProfilePathIdentity], rejectAncestors: Bool) throws {
        guard !protected.contains(where: { $0.contains(candidate) || (rejectAncestors && candidate.contains($0)) }) else {
            throw ProfileLocationError.releaseAlias(url.path)
        }
    }

    private func protectedPathIdentities(additionalReleaseRoots: [URL]) throws -> [ProfilePathIdentity] {
        let applicationSupport = try ProfilePathIdentity(applicationSupportDirectory)
        return try identity.protectedStateRelativePaths.map(applicationSupport.appending)
            + additionalReleaseRoots.map { try ProfilePathIdentity($0) }
    }

    /// Read-only guard for paths outside debug-owned metadata roots: refuses any path
    /// that targets, resolves into, or contains a protected release-state root.
    /// Callers walking untrusted paths must still reject symlinks with `lstat`.
    public func validateNonReleasePath(_ url: URL) throws {
        guard identity.isolatesState else { return }
        guard url.isFileURL, url.path.hasPrefix("/") else { throw ProfileLocationError.invalidRoot(url.path) }
        try validateProtectedPath(url, additionalReleaseRoots: protectedCustomRoots, rejectAncestors: true)
    }

    /// Rejects symlinks in application-owned descendants before a store follows
    /// imported or persisted absolute references. This is accidental-write protection,
    /// not an OS security boundary against a malicious same-user process.
    public func validateMetadataURL(_ url: URL, within root: URL) throws {
        guard identity.isolatesState else { return }
        guard root.isFileURL, root.path.hasPrefix("/") else { throw ProfileLocationError.invalidRoot(root.path) }
        // The containment parent is not itself the mutation target. A safe sibling
        // file/directory can share an ancestor with production (for example temp HOME).
        let protected = try protectedPathIdentities(additionalReleaseRoots: protectedCustomRoots)
        try validateMetadataURL(url, within: root, rootIdentity: ProfilePathIdentity(root), protected: protected)
    }

    /// The target's identity comes from the root's. Resolving both from disk refuses a valid
    /// target when another task creates the root in between.
    func validateMetadataURL(_ url: URL, within root: URL, rootIdentity: ProfilePathIdentity, protected: [ProfilePathIdentity]) throws {
        try validateDirectory(root)
        try validateProtectedPath(root, rootIdentity, protected: protected, rejectAncestors: false)
        let target = url.standardizedFileURL
        let base = root.standardizedFileURL
        guard target.pathComponents.starts(with: base.pathComponents) else { throw ProfileLocationError.outsideOwnedRoot(url.path) }
        let relativePath = target.pathComponents.dropFirst(base.pathComponents.count).joined(separator: "/")
        let targetIdentity = try rootIdentity.appending(relativePath)
        try validateProtectedPath(url, targetIdentity, protected: protected, rejectAncestors: true)
        guard rootIdentity.contains(targetIdentity) else { throw ProfileLocationError.outsideOwnedRoot(url.path) }
        var component = target
        while component.path != base.path {
            var status = stat()
            if lstat(component.path, &status) == 0 {
                if status.st_mode & S_IFMT == S_IFLNK { throw ProfileLocationError.symlink(url.path) }
            } else if errno != ENOENT { throw ProfileLocationError.unavailable(url.path) }
            component.deleteLastPathComponent()
        }
    }

    /// Use only at application-metadata IO boundaries, never for explicit
    /// repository edits or user-selected export destinations.
    public func validateMetadataFile(_ url: URL) throws {
        guard identity.isolatesState else { return }
        let root = [applicationSupportRoot].first {
            url.standardizedFileURL.pathComponents.starts(with: $0.standardizedFileURL.pathComponents)
        } ?? url.deletingLastPathComponent()
        try validateMetadataURL(url, within: root)
    }

    /// Preserve the selected parent, but never put debug metadata directly in a
    /// release/custom profile's shared workspace/index directory.
    public func customWorkspaceDirectory(selectedDirectory: URL) -> URL {
        guard identity.isolatesState else { return selectedDirectory }
        let name = identity.applicationStateDirectoryName
        return selectedDirectory.lastPathComponent == name
            ? selectedDirectory : selectedDirectory.appendingPathComponent(name, isDirectory: true)
    }

    /// Reopens a selection. Minibrain also requires proof that this profile created the directory.
    public func customWorkspaceRoot(selectedDirectory: URL) throws -> URL {
        let root = customWorkspaceDirectory(selectedDirectory: selectedDirectory)
        try validateWritableRoot(root, additionalReleaseRoots: protectedCustomRoots)
        switch identity.product {
        case .repoPromptCE: break
        case .minibrainAgent: try requireOwnershipStamp(in: root)
        }
        return root
    }

    /// Accepts a new selection from the user. For Minibrain this is the one place that reads where
    /// other products keep custom storage, only to refuse those locations.
    public func admitCustomWorkspaceRoot(selectedDirectory: URL) throws -> URL {
        switch identity.product {
        case .repoPromptCE: return try customWorkspaceRoot(selectedDirectory: selectedDirectory)
        case .minibrainAgent: break
        }
        let root = customWorkspaceDirectory(selectedDirectory: selectedDirectory)
        try validateWritableRoot(root, additionalReleaseRoots: protectedCustomRoots + Self.foreignCustomRoots(identity: identity))
        let candidate = try ProfilePathIdentity(root)
        guard candidate.isOnLocalVolume else { throw ProfileLocationError.notLocal(root.path) }
        let ownState = try ProfilePathIdentity(applicationSupportRoot)
        guard !ownState.contains(candidate), !candidate.contains(ownState) else { throw ProfileLocationError.invalidRoot(root.path) }

        let receipt = try MinibrainProfileReceipt.requireReady(in: applicationSupportRoot, domain: preferencesDomain)
        let contents = try? FileManager.default.contentsOfDirectory(atPath: root.path)
        if contents?.isEmpty == false {
            try requireOwnershipStamp(in: root)
        } else {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try validateWritableRoot(root)
            try receipt.create(in: root)
        }
        return root
    }

    /// An explicit headless profile owns one product- and flavor-named child of the given parent.
    /// The digest keeps names that sanitize alike from sharing state.
    public func explicitProfileRoot(parent: URL, uniqueName: String?) throws -> URL {
        switch identity.product {
        case .repoPromptCE: return try customWorkspaceRoot(selectedDirectory: parent)
        case .minibrainAgent: break
        }
        let container = uniqueName.map { parent.appendingPathComponent($0, isDirectory: true) } ?? parent
        let root = customWorkspaceDirectory(selectedDirectory: container)
        try validateWritableRoot(root, additionalReleaseRoots: protectedCustomRoots + [applicationSupportRoot])
        return root
    }

    private func requireOwnershipStamp(in root: URL) throws {
        let profile = try MinibrainProfileReceipt.requireReady(in: applicationSupportRoot, domain: preferencesDomain)
        guard let stamp = try MinibrainProfileReceipt.load(from: root, domain: preferencesDomain) else {
            throw ProfileLocationError.unavailable(root.path)
        }
        guard stamp.transactionID == profile.transactionID else { throw ProfileLocationError.outsideOwnedRoot(root.path) }
    }

    /// Persisted/imported absolute custom references cannot opt out of the
    /// debug metadata namespace, even when the release custom path is unknown.
    public func validateCustomWorkspaceDirectory(_ url: URL) throws {
        guard identity.isolatesState else { return }
        guard url.standardizedFileURL.pathComponents.contains(identity.applicationStateDirectoryName) else {
            throw ProfileLocationError.outsideOwnedRoot(url.path)
        }
        try validateMetadataFile(url)
    }

    static func foreignCustomRoots(
        identity: MCPFilesystemIdentity,
        selection: (_ domain: String, _ key: String) -> Any? = { UserDefaults.standard.persistentDomain(forName: $0)?[$1] }
    ) -> [URL] {
        identity.protectedCustomStorageSelections.compactMap { domain, key in
            guard let path = selection(domain, key) as? String, !path.isEmpty else { return nil }
            return URL(fileURLWithPath: path, isDirectory: true)
        }
    }
}

public enum ProfileLocationError: Error, Equatable, LocalizedError {
    case invalidRoot(String), notDirectory(String), unavailable(String)
    case releaseAlias(String), outsideOwnedRoot(String), symlink(String), notLocal(String)
    public var errorDescription: String? {
        "Application profile location rejected: \(self). No alternate profile will be used."
    }
}

/// An injected profile boundary for metadata engines. Repository/tool output
/// paths are deliberately not governed by this value.
public final class AppMetadataPathPolicy: @unchecked Sendable {
    public let locations: AppProfileLocations
    private let lock = NSLock()
    private var admittedRoots: [URL]
    private var profileLease: DebugProfileAccessLease?
    public var roots: [URL] {
        lock.withLock { admittedRoots }
    }

    public init(locations: AppProfileLocations, roots: [URL]) {
        self.locations = locations
        admittedRoots = roots
    }

    /// The app's explicit storage-selection boundary calls this before moving bytes.
    /// Retain old safe roots while in-flight owners settle; admission is not a catalog move.
    public func admitWorkspaceRoot(_ root: URL) throws {
        try locations.validateCustomWorkspaceDirectory(root)
        try locations.validateWritableRoot(root)
        lock.withLock {
            if !admittedRoots.contains(root) { admittedRoots.append(root) }
        }
    }

    /// Called before a headless runtime opens the default shared profile. Setup belongs to the app,
    /// so a Minibrain profile without a ready receipt stays closed here.
    /// The policy is retained by runtime configuration for the lifetime of its stores.
    public func acquireProfileAccess() throws {
        guard locations.identity.isolatesState,
              roots.contains(where: { $0.standardizedFileURL.pathComponents.starts(with: locations.applicationSupportRoot.standardizedFileURL.pathComponents) }) else { return }
        try lock.withLock {
            guard profileLease == nil else { return }
            profileLease = switch locations.identity.product {
            case .repoPromptCE: try DebugProfileAccessLease.acquire(locations: locations, exclusive: false)
            case .minibrainAgent: try MinibrainProfileAdmission.joinReady(locations)
            }
        }
    }

    public func validate(_ url: URL) throws {
        for root in roots {
            if url.standardizedFileURL.pathComponents.starts(with: root.standardizedFileURL.pathComponents) {
                try locations.validateMetadataURL(url, within: root)
                return
            }
        }
        throw ProfileLocationError.outsideOwnedRoot(url.path)
    }

    /// Read-only guard for paths outside admitted metadata roots (such as
    /// temporary-directory absence probes); full `validate` remains required for reads and writes.
    public func validateReadOnlyNonReleasePath(_ url: URL) throws {
        try locations.validateNonReleasePath(url)
    }
}
