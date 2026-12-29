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

    enum Admission {
        case opened(DebugProfileAccessLease)
        case offerSetup
        case finishPreferences
    }

    /// Only an explicit Start Fresh survives a retry. A missing CE root is evidence for this attempt alone.
    static func admit(
        _ receipt: MinibrainProfileReceipt?, locations: AppProfileLocations, defaults: UserDefaults,
        startsFresh: Bool = false, discardsOrphanedStorage: Bool = false,
        sourceExists: (AppProfileLocations) throws -> Bool = MinibrainImportSource.stateExists(for:)
    ) throws -> Admission {
        if receipt?.phase == .pendingPreferences {
            return .finishPreferences
        }
        let needsCheck = receipt == nil && locations.identity.buildFlavor == .release && !startsFresh
        func absenceConfirmed() -> Bool {
            // An unreadable or unsafe source needs the same explicit decision as a known one.
            (try? sourceExists(locations)) == false
        }
        if needsCheck {
            if !discardsOrphanedStorage {
                try requireNoOrphanedStorage(locations: locations, defaults: defaults)
            }
            guard absenceConfirmed() else { return .offerSetup }
        }

        // Repeat under exclusive admission, before clearing preferences. Unwind the lease before showing a panel.
        struct NeedsChoice: Error {}
        do {
            let lease = try open(locations: locations, defaults: defaults, discardsOrphanedStorage: discardsOrphanedStorage) {
                // A returning profile disappearing is not consent to replace it.
                guard receipt == nil else { throw MinibrainProfileReceipt.Failure.missing(locations.applicationSupportRoot.path) }
                if needsCheck, !absenceConfirmed() {
                    throw NeedsChoice()
                }
            }
            return .opened(lease)
        } catch is NeedsChoice {
            return .offerSetup
        }
    }
}

/// Launch decisions and window presentation share the main actor. Receipt I/O remains independently callable.
@MainActor
extension MinibrainProfileBootstrap {
    /// Held until the process exits, because stores stay open that long.
    private static var profileLease: DebugProfileAccessLease?
    /// Windows that macOS saved for an earlier app with this identity must not reopen in a new profile,
    /// nor in an imported one before its workspace chooser was shown.
    private(set) static var blocksNativeWindowRestoration = false
    /// Retained through interruptions; the first-window host completes this only on skip or successful handoff.
    private(set) static var pendingSetupTransaction: UUID?
    /// The import whose profile this launch opened, until its workspace chooser was shown.
    private static var chooserTransaction: UUID?
    static var isChooserDue: Bool {
        chooserTransaction != nil
    }

    /// Returns only when the profile is safe to open.
    static func admitOrExit() {
        guard !AppLaunchConfiguration.isUnitTestProcess else { return }
        var discardsOrphanedStorage = false
        var abandonedFolder: String?
        var startsFresh = false
        var keepsExistingPreferences = false
        var importReport: MinibrainImportReport?
        var hasOfferedCleanup = false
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
                let receipt = try MinibrainProfileReceipt.load(from: locations.applicationSupportRoot, domain: locations.preferencesDomain)
                let isSettingUp = receipt == nil || receipt?.chooserPending == true
                if isSettingUp, !hasOfferedCleanup {
                    hasOfferedCleanup = true
                    offerCleanup(locations)
                }
                switch try admit(
                    receipt, locations: locations, defaults: .standard,
                    startsFresh: startsFresh, discardsOrphanedStorage: discardsOrphanedStorage
                ) {
                case .offerSetup:
                    let controller = MinibrainImportController(locations: locations) {
                        try clearOrphanedPreferences(locations: locations, defaults: .standard, discardsOrphanedStorage: true)
                    }
                    // Check again afterwards: another copy may have started while the user was deciding.
                    switch controller.offerSetup() {
                    case .startFresh: startsFresh = true
                    case let .imported(report): importReport = report
                    case .profileAppeared: break
                    case .quit: exit(EXIT_SUCCESS)
                    }
                    continue
                case .finishPreferences:
                    try MinibrainImportPreferences.finish(locations, store: .live, keepsExisting: keepsExistingPreferences)
                    continue
                case let .opened(lease): profileLease = lease
                }
                let admitted = try MinibrainProfileReceipt.requireReady(in: locations.applicationSupportRoot, domain: locations.preferencesDomain)
                OverseerGlobalAutoApprove.admit(admitted)
                pendingSetupTransaction = admitted.setupPending == true ? admitted.transactionID : nil
                blocksNativeWindowRestoration = receipt == nil || admitted.chooserPending == true
                if admitted.chooserPending == true {
                    chooserTransaction = admitted.transactionID
                    RepoPromptApplication.protectSavedWindowsForThisLaunch()
                    if let report = completionReport(importReport, admitted, locations: locations) { MinibrainImportPanels().showCompletion(report) }
                }
                return
            } catch {
                switch presentFailure(error) {
                case .retry: continue
                case .recover(.startWithoutFolder): discardsOrphanedStorage = true
                case .recover(.keepCurrentSettings): keepsExistingPreferences = true
                case let .recover(.useDefaultStorage(folder)): abandonedFolder = folder
                case .quit: exit(EXIT_FAILURE)
                }
            }
        }
    }
}

extension MinibrainProfileBootstrap {
    /// What to tell the user about an import. After a crash the profile itself has the answer.
    static func completionReport(
        _ report: MinibrainImportReport?, _ receipt: MinibrainProfileReceipt, locations: AppProfileLocations
    ) -> MinibrainImportReport? {
        if let report, report.transactionID == receipt.transactionID { return report }
        return MinibrainImportReport.load(from: locations.applicationSupportRoot, transactionID: receipt.transactionID)
    }

    /// Leftovers do no harm, so a failure here never stops a launch.
    @MainActor private static func offerCleanup(_ locations: AppProfileLocations) {
        do {
            try MinibrainAbandonedImports.offerCleanup(locations, confirm: MinibrainImportPanels().confirmCleanup)
        } catch {
            NSLog("Unfinished setup data was kept: %@", error.localizedDescription)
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
        discardsOrphanedStorage: Bool = false,
        beforeCreate: () throws -> Void = {}
    ) throws -> DebugProfileAccessLease {
        let storageKey = locations.identity.customStoragePreferenceKey
        let lease = try MinibrainProfileAdmission.open(locations) {
            try beforeCreate()
            try clearOrphanedPreferences(locations: locations, defaults: defaults, discardsOrphanedStorage: discardsOrphanedStorage)
            // Flush the rollback-safe choice with orphan cleanup before publishing the fresh receipt.
            OverseerGlobalAutoApprove.seedFreshProfile(in: defaults, identity: locations.identity)
            guard defaults.synchronize() else { throw CocoaError(.fileWriteUnknown) }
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

    private static func requireNoOrphanedStorage(locations: AppProfileLocations, defaults: UserDefaults) throws {
        if let path = defaults.string(forKey: locations.identity.customStoragePreferenceKey) { throw Failure.orphanedCustomStorage(path) }
    }

    /// The profile is gone but its preferences survived. None of them may take effect again.
    static func clearOrphanedPreferences(
        locations: AppProfileLocations, defaults: UserDefaults, discardsOrphanedStorage: Bool
    ) throws {
        if !discardsOrphanedStorage { try requireNoOrphanedStorage(locations: locations, defaults: defaults) }
        defaults.removeObject(forKey: locations.identity.customStoragePreferenceKey)
        let domain = defaults.persistentDomain(forName: locations.preferencesDomain) ?? [:]
        for key in domain.keys where key.hasPrefix(MCPFilesystemIdentity.authorityPreferencePrefix) {
            defaults.removeObject(forKey: key)
        }
    }

    @MainActor static func acknowledgeSetup(of transaction: UUID) async throws -> Bool {
        guard pendingSetupTransaction == transaction else { return false }
        let locations = AppProfileLocations.current
        let saved = try await Task.detached(priority: .userInitiated) {
            try acknowledgeSetup(of: transaction, locations: locations)
        }.value
        guard saved, pendingSetupTransaction == transaction else { return false }
        pendingSetupTransaction = nil
        return true
    }

    @discardableResult
    static func acknowledgeSetup(of transaction: UUID, locations: AppProfileLocations) throws -> Bool {
        let state = locations.applicationSupportRoot
        let receipt = try MinibrainProfileReceipt.requireReady(in: state, domain: locations.preferencesDomain)
        guard receipt.transactionID == transaction, receipt.kind == .fresh else { return false }
        // A previous atomic replacement can succeed even if the final directory sync fails.
        guard receipt.setupPending == true else { return true }
        try receipt.acknowledgingSetup().replace(in: state)
        return true
    }

    /// The chooser is on screen, so later launches may restore windows as usual. If this cannot be
    /// saved, the next launch shows the chooser again.
    @MainActor static func acknowledgeChooser() {
        guard let transaction = chooserTransaction else { return }
        do {
            try acknowledgeChooser(of: transaction, locations: .current)
            chooserTransaction = nil
        } catch {
            NSLog("The first workspace chooser could not be recorded: %@", error.localizedDescription)
        }
    }

    /// Changes nothing when another profile has taken the place of the one that `transaction` created.
    static func acknowledgeChooser(of transaction: UUID, locations: AppProfileLocations) throws {
        let state = locations.applicationSupportRoot
        let receipt = try MinibrainProfileReceipt.requireReady(in: state, domain: locations.preferencesDomain)
        guard receipt.transactionID == transaction, receipt.chooserPending == true else { return }
        try receipt.acknowledgingChooser().replace(in: state)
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
        case keepCurrentSettings

        init?(_ error: Error) {
            if case .preferenceConflict = error as? MinibrainImportFailure {
                self = .keepCurrentSettings
                return
            }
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
            case .keepCurrentSettings: "Keep Current Settings"
            }
        }
    }

    private enum Choice { case retry, recover(Recovery), quit }

    @MainActor private static func presentFailure(_ error: Error) -> Choice {
        let alert = NSAlert()
        alert.messageText = "\(MCPFilesystemIdentity.current.sentenceName) could not open its data"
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
