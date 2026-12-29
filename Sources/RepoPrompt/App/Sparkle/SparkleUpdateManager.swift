//
//  SparkleUpdateManager.swift
//  RepoPrompt
//
//  Created by Eric Provencher on 2025-02-28.
//
//  Modified by Make Work Ltd.

import AppKit
import Combine
import RepoPromptFoundation
import Sparkle
import SwiftUI

enum SparkleAppcastCheckState: Equatable {
    case notChecked
    case checking
    case succeeded
    case noNewerStableBuild
    case failed
}

#if DEBUG
    private var sparkleUpdaterManagerDebugLoggingEnabled = false
    private func sparkleUpdaterManagerDebugLog(_ message: @autoclosure () -> String) {
        guard sparkleUpdaterManagerDebugLoggingEnabled else { return }
        print("[SparkleUpdaterManager] \(message())")
    }
#else
    private func sparkleUpdaterManagerDebugLog(_ message: @autoclosure () -> String) {}
#endif

/// Coordinates Release-only Sparkle update checks, strict signed feed admission,
/// and UI state for Make Work builds.
@MainActor
final class SparkleUpdaterManager: ObservableObject {
    /// Singleton instance - set by AppDelegate on launch
    static var shared: SparkleUpdaterManager!

    private enum ReservedUpdateCheck: Equatable {
        case passiveProbe(generation: UInt64)
        case interactive(generation: UInt64)

        var generation: UInt64 {
            switch self {
            case let .passiveProbe(generation), let .interactive(generation): generation
            }
        }

        var expectedSparkleCheck: SPUUpdateCheck {
            switch self {
            case .passiveProbe: .updateInformation
            case .interactive: .updates
            }
        }

        var isPassiveProbe: Bool {
            if case .passiveProbe = self { return true }
            return false
        }

        var isInteractive: Bool {
            if case .interactive = self { return true }
            return false
        }
    }

    private struct ValidatedReleaseItem {
        let item: SUAppcastItem
        let channel: UpdateChannel
        let buildNumber: Int
        let installedBuildNumber: Int
        let fileURL: URL

        func matches(_ other: SUAppcastItem) -> Bool {
            item === other
                && item.versionString == other.versionString
                && item.displayVersionString == other.displayVersionString
                && item.fileURL == other.fileURL
                && MakeWorkReleasePolicy.rawEnclosureURLString(from: other) == fileURL.absoluteString
                && item.contentLength == other.contentLength
                && other.signingValidationStatus == .succeeded
                && MakeWorkReleasePolicy.releaseChannel(from: other) == channel
                && other.installationType == "application"
                && !other.isDeltaUpdate
                && !other.isInformationOnlyUpdate
        }
    }

    private struct ActiveCycleState {
        let reservation: ReservedUpdateCheck
        let channel: UpdateChannel
        let passiveOptInGeneration: UInt64
        let previousCheckState: SparkleAppcastCheckState
        var validatedAppcastItem: ValidatedReleaseItem?
        var appcastValidated = false
        var proceedApproved = false
        var proceedVetoed = false
        var foundVerifiedUpdate = false
    }

    /// Cleans corrupt Sparkle preferences before starting the updater.
    /// Must only run when Make Work Release admission succeeds.
    static func cleanCorruptPreferences(
        admitted: Bool = MakeWorkReleasePolicy.currentAdmission().isAdmitted,
        defaults: UserDefaults = .standard
    ) {
        guard admitted else { return }
        for key in ["SUSkippedVersion", "SUSkippedMinorVersion"] {
            if let value = defaults.object(forKey: key), !(value is String) {
                defaults.removeObject(forKey: key)
                sparkleUpdaterManagerDebugLog("Removed corrupt preference '\(key)': was \(type(of: value)), expected String")
            }
        }
    }

    private let updaterController: SPUStandardUpdaterController?
    let updater: SPUUpdater
    private let policy: MakeWorkReleasePolicy
    private let defaults: UserDefaults
    private let clock: () -> Date
    private let launchCheckDelay: TimeInterval?
    typealias ProbeInvoker = @MainActor (SPUUpdater) -> Void
    private let invokeProbe: ProbeInvoker
    private let installedBuildNumber: Int?
    private var cancellables = Set<AnyCancellable>()
    private var startAttempted = false
    private var periodicCheckTimer: Timer?
    private var launchCheckWorkItem: DispatchWorkItem?
    private var cycleGeneration: UInt64 = 0
    private var passivePreferenceGeneration: UInt64 = 0
    // Switching hides the offer, not its replay guard. A promoted stable item still belongs to the alpha feed.
    private var verifiedOfferBuildByFeed: [UpdateChannel: Int] = [:]
    @Published private var cycleState: ActiveCycleState?

    private var reservedCheck: ReservedUpdateCheck? {
        cycleState?.reservation
    }

    /// Keep a superseded reservation until Sparkle finishes it. Callbacks have no request ID,
    /// so another check of the same kind must not start while the old one drains.
    private var currentCycle: ActiveCycleState? {
        guard let cycleState, cycleState.reservation.generation == cycleGeneration else { return nil }
        return cycleState
    }

    /// How often to check for updates (12 hours in seconds)
    private nonisolated static let updateCheckInterval: TimeInterval = 12 * 60 * 60

    /// Minimum spacing between activation-triggered passive checks.
    nonisolated static let activationCheckMinimumInterval: TimeInterval = 60 * 60

    private lazy var activationCheckCoordinator = SparkleActivationCheckCoordinator { [weak self] in
        self?.performPassiveProbe()
    }

    private var activationCheckObserverInstalled = false

    /// UserDefaults key for last verified passive check timestamp
    private nonisolated static let lastCheckKey = "SparkleLastUpdateCheck"

    /// UserDefaults key for passive check opt-out preference (default-on for admitted installs)
    private nonisolated static let passiveAppcastChecksKey = "RepoPromptPassiveAppcastChecksEnabled"

    private nonisolated static let includeAlphaReleasesKey = "RepoPromptIncludeAlphaReleases"

    @Published private(set) var updateChannel: UpdateChannel = .stable

    var canChangeUpdateChannel: Bool {
        // After interactive approval Sparkle owns the dialog; its choice callback cannot veto installation.
        sparkleConfigurationValid && policy.alphaFeedURLString != nil
            && !(reservedCheck?.isInteractive == true && cycleState?.proceedApproved == true)
    }

    var includeAlphaReleases: Bool {
        get { updateChannel == .alpha }
        set {
            guard canChangeUpdateChannel, newValue != includeAlphaReleases else { return }
            cycleGeneration &+= 1
            updateChannel = newValue ? .alpha : .stable
            availableUpdate = nil
            appcastCheckState = .notChecked
            defaults.set(newValue, forKey: Self.includeAlphaReleasesKey)
        }
    }

    @Published var canCheckForUpdates = false
    @Published private(set) var availableUpdate: AvailableUpdateNotice?
    @Published private(set) var updaterStarted = false
    @Published private(set) var sparkleConfigurationValid = false
    @Published private(set) var updatesDisabledMessage: String?
    @Published private(set) var appcastCheckState = SparkleAppcastCheckState.notChecked

    var updateAvailable: Bool {
        availableUpdate != nil
    }

    var updateVersion: String? {
        availableUpdate?.version
    }

    var updateBuildNumber: String? {
        availableUpdate?.buildNumber
    }

    var updateDate: Date? {
        availableUpdate?.date
    }

    var updateDescription: String? {
        availableUpdate?.releaseNotes
    }

    var canInstallAvailableUpdate: Bool {
        Self.canInstallAvailableUpdate(
            updaterStarted: updaterStarted,
            sparkleConfigurationValid: sparkleConfigurationValid,
            canCheckForUpdates: canCheckForUpdates
        )
    }

    nonisolated static func canInstallAvailableUpdate(
        updaterStarted: Bool,
        sparkleConfigurationValid: Bool,
        canCheckForUpdates: Bool
    ) -> Bool {
        updaterStarted && sparkleConfigurationValid && canCheckForUpdates
    }

    var canInitiateUpdateCheck: Bool {
        guard updaterStarted, sparkleConfigurationValid, canCheckForUpdates else { return false }
        if currentCycle?.reservation.isInteractive == true, updater.sessionInProgress {
            return true
        }
        return reservedCheck == nil && !updater.sessionInProgress && appcastCheckState != .checking
    }

    var updateCheckMenuTitle: String {
        Self.updateCheckMenuTitle(checkState: appcastCheckState)
    }

    var updateStatusText: String {
        Self.updateStatusText(
            availableUpdate: availableUpdate,
            checkState: appcastCheckState
        )
    }

    nonisolated static func updateCheckMenuTitle(
        checkState: SparkleAppcastCheckState
    ) -> String {
        switch checkState {
        case .notChecked:
            "Check for Updates…"
        case .checking:
            "Checking for Updates…"
        case .succeeded:
            "Check for Updates… (Up to Date)"
        case .noNewerStableBuild:
            "Check for Updates… (No newer stable build)"
        case .failed:
            "Check for Updates… (Last Check Failed)"
        }
    }

    nonisolated static func updateStatusText(
        availableUpdate: AvailableUpdateNotice?,
        checkState: SparkleAppcastCheckState
    ) -> String {
        if let availableUpdate {
            return availableUpdate.availabilityStatus
        }
        switch checkState {
        case .notChecked:
            return "Updates have not been checked yet"
        case .checking:
            return "Checking for updates…"
        case .succeeded:
            return "You have the latest version"
        case .noNewerStableBuild:
            return "No newer stable build"
        case .failed:
            return "Unable to check for updates"
        }
    }

    @Published var automaticallyChecksForUpdates: Bool {
        didSet {
            guard sparkleConfigurationValid else {
                if automaticallyChecksForUpdates {
                    automaticallyChecksForUpdates = false
                }
                return
            }
            defaults.set(automaticallyChecksForUpdates, forKey: Self.passiveAppcastChecksKey)
            forceSparkleAutomaticSchedulingOff()
            if automaticallyChecksForUpdates {
                setupPeriodicUpdateCheck()
            } else {
                passivePreferenceGeneration &+= 1
                cancelScheduledPassiveChecks()
            }
        }
    }

    convenience init(
        updaterController: SPUStandardUpdaterController,
        feedDelegate: SparkleUpdateFeedDelegate,
        admission: MakeWorkReleasePolicy.Admission = MakeWorkReleasePolicy.currentAdmission(),
        defaults: UserDefaults = .standard
    ) {
        self.init(
            updater: updaterController.updater,
            updaterController: updaterController,
            feedDelegate: feedDelegate,
            policy: feedDelegate.policy,
            admission: admission,
            defaults: defaults
        )
    }

    init(
        updater: SPUUpdater,
        updaterController: SPUStandardUpdaterController? = nil,
        feedDelegate: SparkleUpdateFeedDelegate,
        policy: MakeWorkReleasePolicy = .production,
        admission: MakeWorkReleasePolicy.Admission = MakeWorkReleasePolicy.currentAdmission(),
        defaults: UserDefaults = .standard,
        clock: @escaping () -> Date = { Date() },
        launchCheckDelay: TimeInterval? = 3.0,
        invokeProbe: @escaping ProbeInvoker = { $0.checkForUpdateInformation() }
    ) {
        self.updater = updater
        self.updaterController = updaterController
        self.policy = policy
        self.defaults = defaults
        self.clock = clock
        self.launchCheckDelay = launchCheckDelay
        self.invokeProbe = invokeProbe
        installedBuildNumber = admission.installedBuild
        sparkleConfigurationValid = admission.isAdmitted
        updatesDisabledMessage = admission.disabledReason
        if admission.isAdmitted, policy.alphaFeedURLString != nil,
           MakeWorkReleasePolicy.exactBool(defaults.object(forKey: Self.includeAlphaReleasesKey)) == true
        {
            updateChannel = .alpha
        }
        automaticallyChecksForUpdates = admission.isAdmitted
            && Self.loadPassiveAppcastChecksPreference(defaults: defaults)

        wireDelegate(feedDelegate)

        if admission.isAdmitted {
            forceSparkleAutomaticSchedulingOff()
        }
    }

    deinit {
        periodicCheckTimer?.invalidate()
        launchCheckWorkItem?.cancel()
    }

    func startUpdater() {
        guard sparkleConfigurationValid, !updaterStarted, !startAttempted else { return }
        startAttempted = true
        forceSparkleAutomaticSchedulingOff()
        setupObservers()

        do {
            try updater.start()
        } catch {
            disableUpdatesForStartupFailure(error)
            return
        }

        updaterStarted = true
        forceSparkleAutomaticSchedulingOff()
        canCheckForUpdates = updater.canCheckForUpdates
        setupActivationUpdateCheck()

        if automaticallyChecksForUpdates {
            scheduleLaunchCheck()
            setupPeriodicUpdateCheck()
        }
    }

    func checkForUpdates(silent: Bool = false) {
        guard updaterStarted, sparkleConfigurationValid else { return }
        if silent {
            performPassiveProbe()
        } else {
            beginInteractiveCheck()
        }
    }

    func installUpdate() {
        guard availableUpdate != nil else { return }
        beginInteractiveCheck()
    }

    @discardableResult
    func performPassiveProbe() -> Bool {
        guard updaterStarted,
              sparkleConfigurationValid,
              automaticallyChecksForUpdates,
              updater.canCheckForUpdates,
              !updater.sessionInProgress,
              reservedCheck == nil
        else {
            return false
        }
        activationCheckCoordinator.recordPassiveAttempt(at: clock())
        cycleGeneration &+= 1
        return runCheck(.passiveProbe(generation: cycleGeneration))
    }

    @discardableResult
    func beginInteractiveCheck() -> Bool {
        guard updaterStarted, sparkleConfigurationValid, updater.canCheckForUpdates else {
            return false
        }
        if currentCycle?.reservation.isInteractive == true, updater.sessionInProgress {
            updater.checkForUpdates()
            return true
        }
        guard !updater.sessionInProgress, reservedCheck == nil else {
            return false
        }
        launchCheckWorkItem?.cancel()
        launchCheckWorkItem = nil
        cycleGeneration &+= 1
        return runCheck(.interactive(generation: cycleGeneration))
    }

    private func runCheck(_ reservation: ReservedUpdateCheck) -> Bool {
        let previousState = appcastCheckState
        cycleState = ActiveCycleState(
            reservation: reservation,
            channel: updateChannel,
            passiveOptInGeneration: passivePreferenceGeneration,
            previousCheckState: previousState
        )
        appcastCheckState = .checking
        if reservation.isPassiveProbe {
            invokeProbe(updater)
        } else {
            updater.checkForUpdates()
        }
        if reservedCheck == reservation, !updater.sessionInProgress {
            cycleState = nil
            if reservation.generation == cycleGeneration { appcastCheckState = previousState }
            return false
        }
        return true
    }

    func performActivationUpdateCheckIfNeeded(now: Date? = nil) {
        let currentTime = now ?? clock()
        activationCheckCoordinator.activationDidOccur(
            now: currentTime,
            eligibility: .init(
                passiveChecksEnabled: updaterStarted
                    && sparkleConfigurationValid
                    && automaticallyChecksForUpdates
                    && updater.canCheckForUpdates,
                checkInFlight: reservedCheck != nil || updater.sessionInProgress,
                lastSuccessfulCheckTimestamp: defaults.double(forKey: Self.lastCheckKey)
            )
        )
    }

    nonisolated static func shouldPerformActivationCheck(
        lastSuccessfulCheckTimestamp: TimeInterval,
        lastAttempt: Date?,
        now: Date,
        minimumInterval: TimeInterval = activationCheckMinimumInterval
    ) -> Bool {
        if let lastAttempt, now.timeIntervalSince(lastAttempt) < minimumInterval {
            return false
        }
        guard lastSuccessfulCheckTimestamp > 0 else { return true }
        return now.timeIntervalSince1970 - lastSuccessfulCheckTimestamp >= minimumInterval
    }

    nonisolated static func sanitizeVersionString(_ version: String) -> String {
        var version = version.trimmingCharacters(in: .whitespacesAndNewlines)
        if version.lowercased().hasPrefix("tip build") {
            version.removeFirst("tip build".count)
            version = version.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if version.lowercased().hasPrefix("v") {
            version.removeFirst()
        }
        let allowedCharacters = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-"))
        return version.components(separatedBy: allowedCharacters.inverted).joined()
    }

    // MARK: - Delegate Callbacks

    private func wireDelegate(_ feedDelegate: SparkleUpdateFeedDelegate) {
        feedDelegate.selectedChannel = { [weak self] updater in
            guard let self, updater === self.updater, sparkleConfigurationValid else { return .stable }
            // Sparkle asks for these separately. A revoked reservation must never advertise
            // alpha while it drains, even if the user has already opted back in.
            guard reservedCheck != nil else { return updateChannel }
            return currentCycle?.channel ?? .stable
        }
        feedDelegate.mayPerformUpdateCheck = { [weak self] updater, updateCheck in
            guard let self else {
                throw SparkleUpdateFeedDelegate.refusalError("Update manager is no longer available.")
            }
            try handleMayPerformUpdateCheck(updater: updater, updateCheck: updateCheck)
        }
        feedDelegate.didFinishLoadingAppcast = { [weak self] updater, appcast in
            self?.handleDidFinishLoadingAppcast(updater: updater, appcast: appcast)
        }
        feedDelegate.shouldProceedWithUpdate = { [weak self] updater, item, updateCheck in
            guard let self else {
                throw SparkleUpdateFeedDelegate.refusalError("Update manager is no longer available.")
            }
            try handleShouldProceedWithUpdate(updater: updater, item: item, updateCheck: updateCheck)
        }
        feedDelegate.didFindValidUpdate = { [weak self] updater, item in
            self?.handleDidFindValidUpdate(updater: updater, item: item)
        }
        feedDelegate.userDidMakeChoice = { [weak self] updater, choice, item, _ in
            self?.handleUserDidMakeChoice(updater: updater, choice: choice, item: item)
        }
        feedDelegate.didFinishUpdateCycle = { [weak self] updater, updateCheck, error in
            self?.handleDidFinishUpdateCycle(updater: updater, updateCheck: updateCheck, error: error)
        }
    }

    private func handleMayPerformUpdateCheck(updater: SPUUpdater, updateCheck: SPUUpdateCheck) throws {
        guard updater === self.updater, sparkleConfigurationValid, updaterStarted else {
            throw SparkleUpdateFeedDelegate.refusalError("Updates are not admitted for this build.")
        }
        guard updateCheck != .updatesInBackground else {
            throw SparkleUpdateFeedDelegate.refusalError("Automatic background Sparkle checks are disabled.")
        }
        guard currentCycle?.reservation.expectedSparkleCheck == updateCheck else {
            throw SparkleUpdateFeedDelegate.refusalError("Unreserved update check was refused.")
        }
    }

    private func handleDidFinishLoadingAppcast(updater: SPUUpdater, appcast: SUAppcast) {
        guard updater === self.updater, var cycle = currentCycle else { return }
        cycle.validatedAppcastItem = nil
        cycle.appcastValidated = false
        if appcast.signingValidationStatus == .succeeded,
           appcast.items.count == 1,
           let validated = validateReleaseItem(appcast.items[0], for: cycle.channel)
        {
            cycle.validatedAppcastItem = validated
            cycle.appcastValidated = true
        }
        cycleState = cycle
    }

    private func handleShouldProceedWithUpdate(
        updater: SPUUpdater,
        item: SUAppcastItem,
        updateCheck: SPUUpdateCheck
    ) throws {
        guard updater === self.updater,
              sparkleConfigurationValid,
              updaterStarted,
              var cycle = currentCycle,
              cycle.reservation.expectedSparkleCheck == updateCheck
        else {
            throw SparkleUpdateFeedDelegate.refusalError("Update cycle is not active or admitted.")
        }
        guard let validated = cycle.validatedAppcastItem,
              validated.matches(item),
              let rechecked = validateReleaseItem(item, for: cycle.channel),
              rechecked.buildNumber == validated.buildNumber,
              supportsCurrentSystem(item),
              validated.buildNumber > validated.installedBuildNumber,
              isNotOlderThanKnownNotice(validated.buildNumber, on: cycle.channel)
        else {
            cycle.proceedVetoed = true
            cycleState = cycle
            throw SparkleUpdateFeedDelegate.refusalError("Update item did not satisfy Make Work Release policy.")
        }
        cycle.proceedApproved = true
        cycleState = cycle
    }

    private func handleDidFindValidUpdate(updater: SPUUpdater, item: SUAppcastItem) {
        guard updater === self.updater, var cycle = currentCycle else { return }
        guard let validated = cycle.validatedAppcastItem,
              cycle.proceedApproved,
              validated.matches(item),
              let rechecked = validateReleaseItem(item, for: cycle.channel),
              rechecked.buildNumber == validated.buildNumber,
              supportsCurrentSystem(item),
              rechecked.buildNumber > rechecked.installedBuildNumber,
              isNotOlderThanKnownNotice(rechecked.buildNumber, on: cycle.channel)
        else {
            sparkleUpdaterManagerDebugLog("Ignoring unverified or resumed Sparkle update callback")
            return
        }
        guard !isProbeOptedOut(cycle) else { return }
        cycle.foundVerifiedUpdate = true
        verifiedOfferBuildByFeed[cycle.channel] = rechecked.buildNumber
        cycleState = cycle
        publishAvailableUpdate(rechecked)
    }

    private func handleUserDidMakeChoice(
        updater: SPUUpdater,
        choice: SPUUserUpdateChoice,
        item: SUAppcastItem
    ) {
        guard updater === self.updater, choice == .skip,
              let cycle = currentCycle, cycle.reservation.isInteractive, cycle.proceedApproved,
              let validated = cycle.validatedAppcastItem, validated.matches(item),
              availableUpdate?.channel == validated.channel, availableUpdate?.buildNumber == item.versionString
        else { return }
        verifiedOfferBuildByFeed[cycle.channel] = nil
        availableUpdate = nil
    }

    private func handleDidFinishUpdateCycle(
        updater: SPUUpdater,
        updateCheck: SPUUpdateCheck,
        error: Error?
    ) {
        guard updater === self.updater,
              let completedCycle = cycleState,
              completedCycle.reservation.expectedSparkleCheck == updateCheck
        else {
            return
        }
        cycleState = nil
        guard completedCycle.reservation.generation == cycleGeneration else { return }

        let probeOptedOut = isProbeOptedOut(completedCycle)
        let nsError = error as NSError?
        let isNoUpdateError = nsError?.domain == SUSparkleErrorDomain
            && nsError?.code == Int(SUError.noUpdateError.rawValue)
        let isCancelledError = (nsError?.domain == NSURLErrorDomain && nsError?.code == NSURLErrorCancelled)
            || (nsError?.domain == SUSparkleErrorDomain && nsError?.code == Int(SUError.installationCanceledError.rawValue))

        if error == nil {
            if completedCycle.foundVerifiedUpdate, !probeOptedOut {
                appcastCheckState = .succeeded
                if completedCycle.reservation.isPassiveProbe {
                    defaults.set(clock().timeIntervalSince1970, forKey: Self.lastCheckKey)
                }
            } else {
                appcastCheckState = completedCycle.previousCheckState
            }
            return
        }

        if isNoUpdateError {
            if probeOptedOut {
                appcastCheckState = completedCycle.previousCheckState
                return
            }
            guard completedCycle.appcastValidated,
                  !completedCycle.proceedVetoed,
                  let item = completedCycle.validatedAppcastItem,
                  isNotOlderThanKnownNotice(item.buildNumber, on: completedCycle.channel)
            else {
                appcastCheckState = .failed
                return
            }
            if item.buildNumber >= item.installedBuildNumber {
                verifiedOfferBuildByFeed[completedCycle.channel] = nil
                availableUpdate = nil
                appcastCheckState = .succeeded
                if completedCycle.reservation.isPassiveProbe {
                    defaults.set(clock().timeIntervalSince1970, forKey: Self.lastCheckKey)
                }
            } else if completedCycle.channel == .stable, availableUpdate == nil {
                appcastCheckState = .noNewerStableBuild
            } else {
                appcastCheckState = .failed
            }
            return
        }

        if isCancelledError || probeOptedOut {
            appcastCheckState = completedCycle.previousCheckState
        } else {
            appcastCheckState = .failed
        }
    }

    // MARK: - Validation & Scheduling Helpers

    private func validateReleaseItem(_ item: SUAppcastItem, for channel: UpdateChannel) -> ValidatedReleaseItem? {
        guard item.signingValidationStatus == .succeeded,
              let itemChannel = MakeWorkReleasePolicy.releaseChannel(from: item),
              itemChannel == .stable || itemChannel == channel,
              item.installationType == "application",
              item.contentLength > 0,
              !item.isDeltaUpdate,
              !item.isInformationOnlyUpdate,
              item.deltaUpdates?.isEmpty ?? true,
              item.isMacOsUpdate,
              MakeWorkReleasePolicy.explicitSparkleVersion(from: item) == item.versionString,
              let installedBuild = installedBuildNumber
              ?? MakeWorkReleasePolicy.canonicalBuildNumber(
                  updater.hostBundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String
              ),
              let candidateBuild = MakeWorkReleasePolicy.canonicalBuildNumber(item.versionString),
              let rawEnclosureURL = MakeWorkReleasePolicy.rawEnclosureURLString(from: item),
              policy.isCanonicalReleaseAssetURLString(rawEnclosureURL),
              let fileURL = item.fileURL,
              fileURL.absoluteString == rawEnclosureURL,
              policy.isCanonicalReleaseAssetURL(fileURL)
        else {
            return nil
        }
        return ValidatedReleaseItem(
            item: item,
            channel: itemChannel,
            buildNumber: candidateBuild,
            installedBuildNumber: installedBuild,
            fileURL: fileURL
        )
    }

    private func supportsCurrentSystem(_ item: SUAppcastItem) -> Bool {
        item.minimumOperatingSystemVersionIsOK
            && item.maximumOperatingSystemVersionIsOK
            && item.arm64HardwareRequirementIsOK
            && item.isMacOsUpdate
    }

    private func isNotOlderThanKnownNotice(_ candidateBuild: Int, on feed: UpdateChannel) -> Bool {
        guard let knownBuild = verifiedOfferBuildByFeed[feed] else { return true }
        return candidateBuild >= knownBuild
    }

    private func isProbeOptedOut(_ cycle: ActiveCycleState) -> Bool {
        cycle.reservation.isPassiveProbe
            && (!automaticallyChecksForUpdates || cycle.passiveOptInGeneration != passivePreferenceGeneration)
    }

    private func publishAvailableUpdate(_ validated: ValidatedReleaseItem) {
        let item = validated.item
        let notice = AvailableUpdateNotice(
            channel: validated.channel,
            version: Self.sanitizeVersionString(item.displayVersionString),
            buildNumber: item.versionString,
            shortCommitSHA: nil,
            date: item.date,
            releaseNotes: item.releaseNotesURL?.absoluteString ?? item.itemDescription,
            downloadURL: validated.fileURL
        )
        if availableUpdate != notice {
            availableUpdate = notice
        }
    }

    private static func loadPassiveAppcastChecksPreference(defaults: UserDefaults) -> Bool {
        if defaults.object(forKey: passiveAppcastChecksKey) != nil {
            return defaults.bool(forKey: passiveAppcastChecksKey)
        }
        return true
    }

    private func scheduleLaunchCheck() {
        launchCheckWorkItem?.cancel()
        launchCheckWorkItem = nil
        guard updaterStarted, sparkleConfigurationValid, automaticallyChecksForUpdates,
              let launchCheckDelay
        else { return }
        let workItem = DispatchWorkItem { [weak self] in
            self?.launchCheckWorkItem = nil
            self?.performPassiveProbe()
        }
        launchCheckWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + launchCheckDelay, execute: workItem)
    }

    private func setupPeriodicUpdateCheck() {
        periodicCheckTimer?.invalidate()
        periodicCheckTimer = nil
        guard updaterStarted, sparkleConfigurationValid, automaticallyChecksForUpdates else { return }
        forceSparkleAutomaticSchedulingOff()
        periodicCheckTimer = Timer.scheduledTimer(
            withTimeInterval: Self.updateCheckInterval,
            repeats: true
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.performPassiveProbe()
            }
        }
    }

    private func cancelScheduledPassiveChecks() {
        launchCheckWorkItem?.cancel()
        launchCheckWorkItem = nil
        periodicCheckTimer?.invalidate()
        periodicCheckTimer = nil
    }

    private func setupActivationUpdateCheck() {
        guard !activationCheckObserverInstalled else { return }
        activationCheckObserverInstalled = true
        activationCheckCoordinator.recordPassiveAttempt(at: clock())
        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.performActivationUpdateCheckIfNeeded()
                }
            }
            .store(in: &cancellables)
    }

    private func setupObservers() {
        updater.publisher(for: \.canCheckForUpdates)
            .sink { [weak self] _ in
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    let effective = sparkleConfigurationValid && updaterStarted && updater.canCheckForUpdates
                    if canCheckForUpdates != effective {
                        canCheckForUpdates = effective
                    }
                }
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .SUUpdaterWillRestart)
            .sink { [weak self] notification in
                guard let self,
                      let object = notification.object as AnyObject?,
                      object === updater
                else { return }
                sparkleUpdaterManagerDebugLog("Sparkle is about to restart the application for update installation")
                NotificationCenter.default.post(name: .appWillRestartForUpdate, object: nil)
            }
            .store(in: &cancellables)
    }

    private func forceSparkleAutomaticSchedulingOff() {
        if updater.automaticallyChecksForUpdates || defaults.bool(forKey: "SUEnableAutomaticChecks") {
            updater.automaticallyChecksForUpdates = false
            defaults.set(false, forKey: "SUEnableAutomaticChecks")
        }
        if updater.automaticallyDownloadsUpdates || defaults.bool(forKey: "SUAutomaticallyUpdate") {
            updater.automaticallyDownloadsUpdates = false
            defaults.set(false, forKey: "SUAutomaticallyUpdate")
        }
    }

    private func disableUpdatesForStartupFailure(_ error: Error) {
        sparkleUpdaterManagerDebugLog("Sparkle updater failed to start: \(error.localizedDescription)")
        cancelScheduledPassiveChecks()
        cancellables.removeAll()
        activationCheckObserverInstalled = false
        cycleState = nil
        availableUpdate = nil
        updateChannel = .stable
        updaterStarted = false
        sparkleConfigurationValid = false
        canCheckForUpdates = false
        automaticallyChecksForUpdates = false
        updatesDisabledMessage = "Updates are disabled because the updater could not be started."
    }
}

#if DEBUG
    extension SparkleUpdaterManager {
        static func debugMainActorIsolationProbe() -> Bool {
            Thread.isMainThread
        }

        nonisolated static var debugLastCheckKey: String {
            lastCheckKey
        }

        nonisolated static var debugPassiveAppcastChecksKey: String {
            passiveAppcastChecksKey
        }

        nonisolated static var debugSparkleWillRestartNotificationName: Notification.Name {
            .SUUpdaterWillRestart
        }

        nonisolated static var debugExpectedFeedURL: String {
            MakeWorkReleasePolicy.production.feedURLString
        }

        nonisolated static func debugFeedURLMatchesExpected(_ raw: String) -> Bool {
            raw == MakeWorkReleasePolicy.production.feedURLString
        }

        nonisolated static func debugIsVersion(_ lhs: String, newerThan rhs: String) -> Bool {
            SparkleVersionComparison.isVersion(lhs, newerThan: rhs)
        }

        nonisolated static func debugMakePassiveAppcastRequest(feedURL: URL) -> URLRequest {
            var request = URLRequest(url: feedURL)
            request.timeoutInterval = 15
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
            request.setValue("no-cache", forHTTPHeaderField: "Pragma")
            return request
        }

        nonisolated static func debugFetchAndParseAppcastVersion(
            feedURL: URL,
            httpClient: HTTPClient
        ) async -> String? {
            let currentBuildNumber = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0"
            let osVersion = ProcessInfo.processInfo.operatingSystemVersion
            let context = AppcastEligibilityContext(
                currentBuildNumber: currentBuildNumber,
                osVersion: SparkleBuildVersion(
                    major: osVersion.majorVersion,
                    minor: osVersion.minorVersion,
                    patch: osVersion.patchVersion
                ),
                hasCompletedIdentityTransition: false
            )
            let request = debugMakePassiveAppcastRequest(feedURL: feedURL)
            do {
                guard !Task.isCancelled else { return nil }
                let response = try await httpClient.data(for: request)
                guard response.http.statusCode == 200, !Task.isCancelled else { return nil }
                let data = response.data
                return await Task.detached(priority: .utility) {
                    AppcastParser().parse(data: data, context: context)?.version
                }.value
            } catch {
                return nil
            }
        }

        @discardableResult
        nonisolated static func debugPerformPassiveCheckDryRun(
            check: @MainActor () async -> Bool,
            now: Date = Date(),
            defaults: UserDefaults
        ) async -> Bool {
            let succeeded = await check()
            if succeeded {
                defaults.set(now.timeIntervalSince1970, forKey: Self.lastCheckKey)
            }
            return succeeded
        }

        func debugPublishedSnapshot() -> [String: Any] {
            let activeFeedURL = updater.feedURL?.absoluteString ?? policy.feedURLString
            var snapshot: [String: Any] = [
                "sparkle_configuration_valid": sparkleConfigurationValid,
                "selected_update_channel": updateChannel.rawValue,
                "active_feed_url": activeFeedURL,
                "accepted_feed_urls": [activeFeedURL],
                "updater_started": updaterStarted,
                "updates_disabled_message": updatesDisabledMessage ?? NSNull(),
                "appcast_check_state": String(describing: appcastCheckState),
                "can_check_for_updates": canCheckForUpdates,
                "sparkle_can_check_for_updates": updater.canCheckForUpdates,
                "session_in_progress": updater.sessionInProgress,
                "passive_appcast_checks_enabled": automaticallyChecksForUpdates,
                "sparkle_automatically_checks_for_updates": updater.automaticallyChecksForUpdates,
                "sparkle_automatically_downloads_updates": updater.automaticallyDownloadsUpdates,
                "update_available": updateAvailable,
                "update_version": updateVersion ?? NSNull(),
                "update_build_number": updateBuildNumber ?? NSNull(),
                "update_date_present": updateDate != nil,
                "update_description_present": updateDescription != nil
            ]
            if let updateDate {
                snapshot["update_date_epoch"] = updateDate.timeIntervalSince1970
            } else {
                snapshot["update_date_epoch"] = NSNull()
            }
            return snapshot
        }

        @discardableResult
        func debugTriggerPassiveCheck() -> Bool {
            performPassiveProbe()
        }
    }
#endif
