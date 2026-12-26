import AppKit
import IOKit.pwr_mgt
import RepoPromptRemoteProtocol
import RepoPromptShared
import ServiceManagement

/// Owns desktop availability policy for the Remote surface. The assertion is
/// held only while an authoritative Agent Mode session is active or waiting
/// for input; an idle gateway does not keep the Mac awake.
@MainActor
final class RemoteAvailabilityController: ObservableObject {
    private static let launchAtLoginKey = MCPFilesystemIdentity.current.authorityPreferenceKey("RepoPrompt.remote.launchAtLogin")

    @Published private(set) var launchAtLoginEnabled: Bool
    @Published private(set) var preventsIdleSleepForActiveRun = false
    @Published private(set) var lastError: String?

    private var assertionID = IOPMAssertionID(kIOPMNullAssertionID)

    init() {
        launchAtLoginEnabled = UserDefaults.standard.bool(forKey: Self.launchAtLoginKey)
        refreshLaunchAtLoginStatus()
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            UserDefaults.standard.set(enabled, forKey: Self.launchAtLoginKey)
            launchAtLoginEnabled = enabled
            lastError = nil
        } catch {
            lastError = "Launch at login could not be updated: \(error.localizedDescription)"
            refreshLaunchAtLoginStatus()
        }
    }

    func refreshLaunchAtLoginStatus() {
        let status = SMAppService.mainApp.status
        launchAtLoginEnabled = Self.showsLaunchAtLogin(
            isRegistered: status == .enabled || status == .requiresApproval,
            wasChosen: UserDefaults.standard.bool(forKey: Self.launchAtLoginKey),
            product: MCPFilesystemIdentity.current.product
        )
        if status == .notFound {
            lastError = "The installed app bundle does not expose a launch-at-login registration."
        }
    }

    /// macOS files login items by bundle identifier, so an earlier Make Work build of RepoPrompt CE
    /// can leave one that Minibrain appears to own. Only a choice made in Minibrain counts.
    static func showsLaunchAtLogin(isRegistered: Bool, wasChosen: Bool, product: MCPFilesystemIdentity.Product) -> Bool {
        switch product {
        case .repoPromptCE: isRegistered
        case .minibrainAgent: isRegistered && wasChosen
        }
    }

    func update(snapshot: RemoteSnapshot) {
        update(hasActiveRun: snapshot.sessions.contains { Self.requiresSleepAssertion($0.runState) })
    }

    func update(hasActiveRun: Bool) {
        if hasActiveRun {
            acquireSleepAssertionIfNeeded()
        } else {
            releaseSleepAssertionIfNeeded()
        }
    }

    func releaseSleepAssertion() {
        releaseSleepAssertionIfNeeded()
    }

    nonisolated static func requiresSleepAssertion(_ state: RemoteRunState) -> Bool {
        switch state {
        case .opening, .working, .waitingForInput, .blocked:
            true
        case .idle, .completed, .failed, .cancelled:
            false
        }
    }

    private func acquireSleepAssertionIfNeeded() {
        guard assertionID == IOPMAssertionID(kIOPMNullAssertionID) else { return }

        var createdAssertion = IOPMAssertionID(kIOPMNullAssertionID)
        let result = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            "RepoPrompt agent run active" as CFString,
            &createdAssertion
        )
        guard result == kIOReturnSuccess else {
            lastError = "Active-run sleep prevention could not be enabled (IOKit status \(result))."
            return
        }
        assertionID = createdAssertion
        preventsIdleSleepForActiveRun = true
    }

    private func releaseSleepAssertionIfNeeded() {
        guard assertionID != IOPMAssertionID(kIOPMNullAssertionID) else {
            preventsIdleSleepForActiveRun = false
            return
        }
        IOPMAssertionRelease(assertionID)
        assertionID = IOPMAssertionID(kIOPMNullAssertionID)
        preventsIdleSleepForActiveRun = false
    }
}
