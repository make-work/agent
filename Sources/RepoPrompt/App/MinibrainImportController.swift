import AppKit
import Foundation
import RepoPromptProcess
import RepoPromptShared

/// What the setup flow asks of the user. Tests answer in place of the panels.
@MainActor
protocol MinibrainImportInterface {
    func chooseSetup() -> MinibrainImportController.Choice
    func chooseDomain(_ domains: [MinibrainImportController.Domain]) -> String?
    func confirm(folders: [URL]) -> Bool
    func confirm(_ plan: MinibrainImportPlan) -> Bool
    /// Runs `work` away from the main thread, stays responsive, and returns only once it has ended.
    func perform<Value>(
        _ title: String, control: MinibrainImportControl,
        _ work: @escaping (@escaping (MinibrainProfileImporter.Progress) -> Void) throws -> Value
    ) throws -> Value
    func recover(from error: Error) -> MinibrainImportController.Recovery
}

/// Offers, before any store opens, to start a new profile empty or with a copy of a RepoPrompt CE
/// profile. It exists only until the user has decided.
@MainActor
struct MinibrainImportController {
    enum Choice { case startFresh, importCopy, quit }
    enum Recovery { case checkAgain, keepCurrentSettings, startFresh, back, quit }
    enum Decision: Equatable {
        case startFresh, imported(MinibrainImportReport), quit
        /// A profile exists now, although the import that may have published it reported a failure.
        case profileAppeared
    }

    struct Domain: Equatable {
        let name: String
        let customFolder: String?
    }

    let locations: AppProfileLocations
    var interface: any MinibrainImportInterface = MinibrainImportPanels()
    var environment = MinibrainProfileImporter.Environment(applications: Self.runningProducts)
    let willPublish: () throws -> Void

    func offerSetup() -> Decision {
        while true {
            switch interface.chooseSetup() {
            case .startFresh: return .startFresh
            case .quit: return .quit
            case .importCopy:
                if let decision = importCopy() { return decision }
            }
        }
    }

    /// Nil returns to the choice. Every attempt takes stock again.
    private func importCopy() -> Decision? {
        var keepsExistingPreferences = false
        while true {
            do {
                return try attempt(keepsExistingPreferences: keepsExistingPreferences).map(Decision.imported)
            } catch is MinibrainImportControl.Cancelled {
                return nil
            } catch {
                guard !FileManager.default.fileExists(atPath: locations.applicationSupportRoot.path) else { return .profileAppeared }
                switch interface.recover(from: error) {
                case .checkAgain: continue
                case .keepCurrentSettings: keepsExistingPreferences = true
                case .startFresh: return .startFresh
                case .back: return nil
                case .quit: return .quit
                }
            }
        }
    }

    private func attempt(keepsExistingPreferences: Bool) throws -> MinibrainImportReport? {
        let lease = try DebugProfileAccessLease.acquire(locations: locations, exclusive: true)
        // The worker may still hold the importer for a moment, and the next step needs the profile.
        defer { lease.release() }
        let control = MinibrainImportControl(isTerminating: { DebugStateBootstrap.TerminationRequest().isRequested })
        // Before the first scan, so that nothing can start between a scan and the observer.
        let launches = LaunchObserver(control)
        defer { launches.stop() }

        guard let domain = try interface.chooseDomain(domains()) else { return nil }
        let importer = MinibrainProfileImporter(destination: locations, lease: lease, environment: environment, control: control)
        var folders = Set<URL>()
        while true {
            let confirmed = folders
            switch try interface.perform("Checking RepoPrompt CE data…", control: control, { _ in
                try importer.plan(domain: domain, confirmedFolders: confirmed, keepsExistingPreferences: keepsExistingPreferences)
            }) {
            case let .needsConfirmation(found):
                guard interface.confirm(folders: found) else { return nil }
                folders.formUnion(found)
            case let .ready(plan):
                guard interface.confirm(plan) else { return nil }
                return try interface.perform("Copying…", control: control) { progress in
                    try importer.run(plan, willPublish: willPublish, progress: progress)
                }
            }
        }
    }

    private func domains() throws -> [Domain] {
        let key = MinibrainImportSource.locations(for: locations).identity.customStoragePreferenceKey
        return try MinibrainImportSource.domains(for: locations.identity).compactMap { name in
            let values = try MinibrainImportPreferences.read(name, environment.preferences)
            // The first domain is what RepoPrompt CE uses now, even if it holds nothing yet.
            guard !values.isEmpty || name == MinibrainImportSource.domains(for: locations.identity).first else { return nil }
            return Domain(name: name, customFolder: values[key] as? String)
        }
    }

    nonisolated static func runningProducts() -> [RunningProductScan.Application] {
        RunningProductScan.bundleIdentifiers.flatMap { NSRunningApplication.runningApplications(withBundleIdentifier: $0) }
            .compactMap(application)
    }

    fileprivate nonisolated static func application(_ running: NSRunningApplication) -> RunningProductScan.Application? {
        running.bundleIdentifier.map {
            .init(pid: running.processIdentifier, bundleIdentifier: $0, bundlePath: running.bundleURL?.path)
        }
    }

    /// Fails the import as soon as another build starts, even one that quits before the next scan.
    private final class LaunchObserver {
        private var token: NSObjectProtocol?

        init(_ control: MinibrainImportControl) {
            token = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: nil
            ) { notification in
                guard let running = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      let application = MinibrainImportController.application(running),
                      let finding = RunningProductScan.findings(processes: [], applications: [application], roots: []).first
                else { return }
                control.stop(MinibrainImportFailure.running([.init(finding)]))
            }
        }

        func stop() {
            if let token { NSWorkspace.shared.notificationCenter.removeObserver(token) }
            token = nil
        }
    }
}
