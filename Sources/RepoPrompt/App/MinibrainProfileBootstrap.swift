import AppKit
import Foundation
import RepoPromptSecureStorage
import RepoPromptShared

/// Decides whether a Minibrain build may open its profile. It runs before any store, provider,
/// Keychain policy or preference write, so a rejected build leaves nothing behind.
enum MinibrainProfileBootstrap {
    enum Failure: Error, Equatable, LocalizedError {
        case unverifiedBuild(String)
        case anotherCopyRunning(String)
        case orphanedCustomStorage(String)
        case unsafeCustomStorage(String, reason: String)

        var errorDescription: String? {
            switch self {
            case let .unverifiedBuild(reason):
                "This copy could not be verified: \(reason) Install a signed release and open that copy. No data was opened."
            case let .anotherCopyRunning(path):
                "Another copy is using the same identity: \(path). Quit it, then retry."
            case let .orphanedCustomStorage(path):
                "This app's data is missing, but it was last set to keep workspaces in \(path). Restore the data from a backup, or start without that folder. Its contents will not be changed."
            case let .unsafeCustomStorage(path, reason):
                "The custom workspace folder \(path) could not be opened safely. \(reason) Reconnect or restore the folder, then retry. If it is gone, you can use the default storage instead. Nothing in that folder will be changed, and its workspaces will not be shown."
            }
        }
    }

    /// The facts startup checks, separated from the process so tests can supply them.
    struct Build {
        let bundleIdentifier: String?
        let executableName: String?
        let buildNumber: String?
        let isMakeWorkSigned: () -> Bool

        static var current: Self {
            let bundle = Bundle.main
            return Self(
                bundleIdentifier: bundle.bundleIdentifier,
                executableName: bundle.executableURL?.lastPathComponent,
                buildNumber: bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
                isMakeWorkSigned: { SecureKeyValueStorageFactory.isMakeWorkDeveloperIDSigned }
            )
        }
    }

    /// Held until the process exits, because stores stay open that long.
    @MainActor private static var profileLease: DebugProfileAccessLease?

    /// Returns only when the profile is safe to open.
    @MainActor static func admitOrExit() {
        guard !AppLaunchConfiguration.isUnitTestProcess else { return }
        var discardsOrphanedStorage = false
        var abandonedFolder: String?
        while true {
            do {
                try verify(.current, identity: .current)
                try requireOnlyCopy()
                let locations = AppProfileLocations.current
                if let folder = abandonedFolder {
                    abandonedFolder = nil
                    try useDefaultStorage(insteadOf: folder, locations: locations, defaults: .standard)
                }
                if locations.identity.buildFlavor == .debug,
                   ProcessInfo.processInfo.arguments.contains(DebugStateBootstrap.cleanSlateArgument), profileLease == nil
                {
                    try resetDebugProfile(locations: locations, defaults: .standard)
                }
                profileLease = try open(
                    locations: locations, defaults: .standard, discardsOrphanedStorage: discardsOrphanedStorage
                )
                return
            } catch {
                switch presentFailure(error) {
                case .retry: continue
                case .recover(.startWithoutFolder): discardsOrphanedStorage = true
                case let .recover(.useDefaultStorage(folder)): abandonedFolder = folder
                case .quit: exit(EXIT_FAILURE)
                }
            }
        }
    }

    static func verify(_ build: Build, identity: MCPFilesystemIdentity) throws {
        guard build.bundleIdentifier == identity.launchBundleIdentifier else {
            throw Failure.unverifiedBuild("its bundle identifier is \(build.bundleIdentifier ?? "missing").")
        }
        guard build.executableName == identity.appExecutableName else {
            throw Failure.unverifiedBuild("its executable is \(build.executableName ?? "missing").")
        }
        switch identity.buildFlavor {
        case .debug: return
        case .release: break
        }
        guard let number = MakeWorkReleasePolicy.canonicalBuildNumber(build.buildNumber),
              number > MakeWorkReleasePolicy.lastSharedIdentityBuild
        else {
            throw Failure.unverifiedBuild("its build number is \(build.buildNumber ?? "missing").")
        }
        guard build.isMakeWorkSigned() else {
            throw Failure.unverifiedBuild("it is not signed with the Make Work Developer ID.")
        }
    }

    static func open(
        locations: AppProfileLocations,
        defaults: UserDefaults,
        discardsOrphanedStorage: Bool = false
    ) throws -> DebugProfileAccessLease {
        let storageKey = locations.identity.customStoragePreferenceKey
        let lease = try MinibrainProfileAdmission.open(locations) {
            // The profile is gone but its preferences survived. None of them may take effect again.
            if let path = defaults.string(forKey: storageKey) {
                guard discardsOrphanedStorage else { throw Failure.orphanedCustomStorage(path) }
                defaults.removeObject(forKey: storageKey)
            }
            let domain = defaults.persistentDomain(forName: locations.preferencesDomain) ?? [:]
            for key in domain.keys where key.hasPrefix(MCPFilesystemIdentity.authorityPreferencePrefix) {
                defaults.removeObject(forKey: key)
            }
        }
        if let path = defaults.string(forKey: storageKey) {
            do {
                _ = try locations.customWorkspaceRoot(selectedDirectory: URL(fileURLWithPath: path, isDirectory: true))
            } catch {
                throw Failure.unsafeCustomStorage(path, reason: error.localizedDescription)
            }
        }
        return lease
    }

    /// Forgets the custom folder the user gave up on, so the next `open` uses the default storage. Every
    /// other user of this profile is excluded meanwhile. A folder that works again stays selected.
    static func useDefaultStorage(insteadOf folder: String, locations: AppProfileLocations, defaults: UserDefaults) throws {
        let lease = try DebugProfileAccessLease.acquire(locations: locations, exclusive: true)
        defer { withExtendedLifetime(lease) {} }
        _ = try MinibrainProfileReceipt.requireReady(in: locations.applicationSupportRoot, domain: locations.preferencesDomain)
        let storageKey = locations.identity.customStoragePreferenceKey
        guard defaults.string(forKey: storageKey) == folder,
              (try? locations.customWorkspaceRoot(selectedDirectory: URL(fileURLWithPath: folder, isDirectory: true))) == nil
        else { return }
        defaults.removeObject(forKey: storageKey)
    }

    static func resetDebugProfile(locations: AppProfileLocations, defaults: UserDefaults) throws {
        let preferences = defaults.persistentDomain(forName: locations.preferencesDomain) ?? [:]
        try MinibrainProfileAdmission.archive(locations, preferences: preferences)
        defaults.removePersistentDomain(forName: locations.preferencesDomain)
    }

    /// Two copies with one bundle identifier share preferences and Keychain items. That includes a
    /// Make Work build of RepoPrompt CE, which does not know about this profile's lock.
    @MainActor private static func requireOnlyCopy() throws {
        let identifier = MCPFilesystemIdentity.current.launchBundleIdentifier
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: identifier)
            .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
        if let other = others.first {
            throw Failure.anotherCopyRunning(other.bundleURL?.path ?? identifier)
        }
    }

    /// A way to open the profile that changes what it uses, so only the user may choose it.
    enum Recovery: Equatable {
        case startWithoutFolder
        case useDefaultStorage(insteadOf: String)

        init?(_ error: Error) {
            switch error as? Failure {
            case .orphanedCustomStorage: self = .startWithoutFolder
            case let .unsafeCustomStorage(folder, _): self = .useDefaultStorage(insteadOf: folder)
            case .unverifiedBuild, .anotherCopyRunning, nil: return nil
            }
        }

        var title: String {
            switch self {
            case .startWithoutFolder: "Start Without That Folder"
            case .useDefaultStorage: "Use Default Storage"
            }
        }
    }

    private enum Choice { case retry, recover(Recovery), quit }

    @MainActor private static func presentFailure(_ error: Error) -> Choice {
        let alert = NSAlert()
        alert.messageText = "\(MCPFilesystemIdentity.current.productDisplayName) could not open its data"
        alert.informativeText = error.localizedDescription
        alert.addButton(withTitle: "Quit")
        alert.addButton(withTitle: "Retry")
        let recovery = Recovery(error)
        if let recovery { alert.addButton(withTitle: recovery.title) }
        switch (alert.runModal(), recovery) {
        case (.alertSecondButtonReturn, _): return .retry
        case let (.alertThirdButtonReturn, recovery?): return .recover(recovery)
        default: return .quit
        }
    }
}
