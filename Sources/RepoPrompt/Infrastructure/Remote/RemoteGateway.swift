import AppKit
import Combine
import Foundation
import OSLog
import RepoPromptAIContracts
import RepoPromptAgentRuntime
import RepoPromptCodexProvider
import RepoPromptDomainRuntime
import RepoPromptRemoteProtocol
import RepoPromptSettingsCore
import RepoPromptShared

/// Opt-in Iroh gateway for the Remote control surface. The gateway is
/// intentionally independent from the Unix-socket MCP server and talks to
/// typed application services through the snapshot and command boundaries.
@MainActor
final class RemoteGatewayController: NSObject, ObservableObject {
    private static let unpairLogger = Logger(subsystem: MCPFilesystemIdentity.current.logSubsystem, category: "RemoteUnpair")

    @Published private(set) var isRunning = false
    @Published private(set) var pairingCode: String?
    @Published private(set) var irohDiagnostics = RemoteIrohGatewayDiagnostics()
    @Published private(set) var lastError: String?
    @Published private(set) var lastRequestAt: Date?
    @Published private(set) var lastSuccessfulRequestAt: Date?
    @Published private(set) var lastSnapshotAt: Date?
    @Published private(set) var pairingStatus: RemoteDesktopPairingStatus = .idle

    @Published private(set) var pairedDevices: [RemotePairedDevice] = []

    var isPaired: Bool {
        pairedDevices.contains { !$0.isExpired }
    }

    var phoneReadiness: RemoteIrohPhoneReadiness {
        isRunning && isPaired ? irohDiagnostics.phoneReadiness : .offline
    }

    var isPhoneConnected: Bool {
        phoneReadiness == .connected
    }

    /// The feature switch. Changing it starts or stops this gateway; nothing here does.
    var isEnabled: Bool {
        settings.optionalFeatures().isOn(.mobileRemote)
    }

    /// Consent follows the credential across renames, never a nickname or a replacement pairing.
    @Published private var workspaceVoiceConsents: Set<Data> {
        didSet {
            defaults.set(Array(workspaceVoiceConsents), forKey: Self.workspaceVoiceConsentKey)
        }
    }

    func allowsWorkspaceVoiceDataSharing(deviceID: String) -> Bool {
        guard let fingerprint = pairingManager.credentialFingerprint(deviceID: deviceID) else { return false }
        return workspaceVoiceConsents.contains(fingerprint)
    }

    func setWorkspaceVoiceDataSharing(_ allowed: Bool, deviceID: String) {
        guard let fingerprint = pairingManager.credentialFingerprint(deviceID: deviceID) else { return }
        if allowed {
            workspaceVoiceConsents.insert(fingerprint)
        } else {
            workspaceVoiceConsents.remove(fingerprint)
            workspaceVoice.invalidateIfUnauthorized()
        }
    }

    private static let workspaceVoiceConsentKey = MCPFilesystemIdentity.current.authorityPreferenceKey("RepoPrompt.remote.workspaceVoiceOpenAIDataSharing")
    private static let defaultAuthorityKey = MCPFilesystemIdentity.current.authorityPreferenceKey("RepoPrompt.remote.defaultAuthority")

    private weak var windowStatesManager: WindowStatesManager?
    // Each service owns its device's staged uploads, including quota and expiry.
    private var controlServices: [String: WindowRemoteAgentControlService] = [:]
    private let workspaceVoice = RemoteWorkspaceVoiceService()
    private let workspacePresentation = RemoteWorkspacePresentationController()
    private let defaults: UserDefaults
    private let settings: GlobalSettingsStore
    private let pairingManager: RemotePairingManager
    private let irohIdentityStore = RemoteIrohIdentityStore()
    let availabilityController = RemoteAvailabilityController()
    private let replayBuffer = RemoteEventReplayBuffer(capacity: 512)
    private let transcriptRevisionTracker = RemoteTranscriptRevisionTracker()
    /// Changes only when the CE process restarts. Gateway stop/start preserves it.
    private let transcriptRevisionEpoch = UUID()

    private var irohGeneration: UInt64 = 0
    private var commandGeneration: UInt64 = 0
    private var isStarting = false
    private var eventPollTask: Task<Void, Never>?
    private var detachedObservationPublishTask: Task<Void, Never>?
    private var detachedSessionObservations: [ObjectIdentifier: AnyCancellable] = [:]
    private var runtimeStoreObserver: AnyCancellable?
    private var liveStatePublisherGeneration: UInt64?
    private var baselineReaders: [CheckedContinuation<Void, Never>] = []
    private var needsLiveStateRepublish = false
    private(set) var pairingExpiryTask: Task<Void, Never>?
    private var lastPublishedSnapshot: RemoteSnapshot?
    private struct WindowInput: Equatable {
        let window: ObjectIdentifier
        let scope: UUID
        let activeWorkspace: UUID?
        let owner: AgentModeViewModel.SessionIndexOwner?
        let workspaceRevision: UInt64
        let indexRevision: UInt64
        let availability: AgentModelCatalog.AvailabilityContext
        let agents: [AgentProviderKind]
        let codexModels: [CodexAppServerClient.RemoteModel]
        let acpRevision: Int
    }

    private var lastWindowInputs: [WindowInput] = []
    private var lastLiveInputs: [UUID: [UUID: AgentSessionRuntimeStore.RemotePollSession]] = [:]
    private var deferredIdleRefresh = false
    #if DEBUG
        private(set) var test_snapshotBuildCount = 0
        var test_beforeLiveSnapshot: (() async -> Void)?
        var test_baselineReaderWaiting: (() -> Void)?
    #endif

    private lazy var requestRouter = RemoteGatewayRequestRouter(services: makeRoutingServices())
    private lazy var irohAdapter = RemoteIrohGatewayAdapter(
        router: requestRouter,
        authenticationUnavailable: { [unowned self] in pairingManager.storageError != nil },
        stateChanged: { [weak self] diagnostics in
            self?.irohDiagnostics = diagnostics
        },
        requestReceived: { [weak self] in
            self?.lastRequestAt = Date()
        },
        successfulResponseSent: { [weak self] in
            self?.lastSuccessfulRequestAt = Date()
        }
    )

    override convenience init() {
        self.init(pairingManager: RemotePairingManager(), defaults: .standard)
    }

    init(pairingManager: RemotePairingManager, defaults: UserDefaults, settings: GlobalSettingsStore? = nil) {
        self.pairingManager = pairingManager
        self.defaults = defaults
        self.settings = settings ?? .shared
        if let legacy = defaults.data(forKey: Self.workspaceVoiceConsentKey) {
            workspaceVoiceConsents = [legacy]
        } else {
            workspaceVoiceConsents = Set(defaults.array(forKey: Self.workspaceVoiceConsentKey) as? [Data] ?? [])
        }
        super.init()
        refreshPairingStatus()
    }

    func configure(windowStatesManager: WindowStatesManager) {
        if self.windowStatesManager !== windowStatesManager {
            retainControlServices(for: [])
            self.windowStatesManager = windowStatesManager
        }
    }

    private static func makePairingCode(for advertisement: some Encodable) -> String? {
        guard let data = try? JSONEncoder().encode(advertisement) else { return nil }
        let payload = data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .trimmingCharacters(in: CharacterSet(charactersIn: "="))
        return "rpremote://pair?payload=\(payload)"
    }

    private func retainControlServices(for deviceIDs: Set<String>) {
        // Commands can retain a service across an await. Discard its drafts immediately.
        for id in controlServices.keys where !deviceIDs.contains(id) {
            controlServices.removeValue(forKey: id)?.clearAttachmentUploads()
        }
    }

    private func controlService(for deviceID: String) -> WindowRemoteAgentControlService? {
        if let service = controlServices[deviceID] { return service }
        guard let windowStatesManager else { return nil }
        let service = WindowRemoteAgentControlService(windowStatesManager: windowStatesManager)
        controlServices[deviceID] = service
        return service
    }

    func renameDevice(id: String, nickname: String) throws {
        try pairingManager.renameDevice(id: id, nickname: nickname)
        refreshPairingStatus()
    }

    func refreshPairingAdvertisement() {
        guard isEnabled, isRunning,
              let server = irohAdapter.currentAddress else { return }
        do {
            let advertisement = try pairingManager.issueAdvertisement(server: server)
            pairingCode = Self.makePairingCode(for: advertisement)
            refreshPairingStatus()
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
    }

    func cancelPairing() {
        do {
            try pairingManager.cancelPairing()
            refreshPairingStatus()
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
    }

    var defaultAuthority: RemoteAuthorityLevel {
        get {
            RemoteAuthorityLevel(
                rawValue: defaults.integer(forKey: Self.defaultAuthorityKey)
            ) ?? .observe
        }
        set {
            if newValue < defaultAuthority {
                commandGeneration &+= 1
            }
            if !RemoteAuthorizationState(defaultLevel: newValue).allows(.control) {
                retainControlServices(for: [])
                workspaceVoice.invalidate()
            }
            defaults.set(newValue.rawValue, forKey: Self.defaultAuthorityKey)
        }
    }

    var authorizationState: RemoteAuthorizationState {
        RemoteAuthorizationState(defaultLevel: defaultAuthority)
    }

    func start() async throws {
        guard isEnabled, !isRunning, !isStarting else { return }
        guard windowStatesManager != nil else { throw RemoteGatewayError.configurationUnavailable }

        isStarting = true
        schedulePairingExpiry()
        irohGeneration &+= 1
        let generation = irohGeneration
        defer {
            if irohGeneration == generation {
                isStarting = false
            }
        }
        do {
            let identity = try irohIdentityStore.loadOrCreate()
            if identity.origin != .loaded, pairingManager.hasStoredPairing {
                try pairingManager.revokeAllDevices()
                refreshPairingStatus()
            }
            let server = try await irohAdapter.start(
                secret: identity.secret,
                desktopInstanceID: pairingManager.desktopInstanceID,
                generation: generation
            )
            guard irohGeneration == generation, isEnabled else { return }
            isRunning = true
            if let advertisement = pairingManager.restoreAdvertisement(server: server) {
                pairingCode = Self.makePairingCode(for: advertisement)
            }
            lastError = nil
            refreshPairingStatus()
            startEventPolling()
        } catch {
            guard irohGeneration == generation else { return }
            stop()
            lastError = error.localizedDescription
            throw error
        }
    }

    func stop() {
        commandGeneration &+= 1
        workspaceVoice.invalidate()
        retainControlServices(for: [])
        eventPollTask?.cancel()
        eventPollTask = nil
        detachedObservationPublishTask?.cancel()
        detachedObservationPublishTask = nil
        detachedSessionObservations.removeAll()
        runtimeStoreObserver?.cancel()
        runtimeStoreObserver = nil
        finishLivePublication()
        needsLiveStateRepublish = false
        lastPublishedSnapshot = nil
        lastWindowInputs.removeAll()
        lastLiveInputs.removeAll()
        deferredIdleRefresh = false
        irohGeneration &+= 1
        isStarting = false
        irohAdapter.stop()
        pairingCode = nil
        refreshPairingStatus()
        schedulePairingExpiry()
        isRunning = false
        availabilityController.releaseSleepAssertion()
    }

    func diagnostics(deviceID: String) async -> RemoteDiagnostics {
        await RemoteDiagnostics(
            gatewayState: isRunning ? "running" : "stopped",
            lastRequestAt: lastRequestAt,
            lastSuccessfulRequestAt: lastSuccessfulRequestAt,
            lastSnapshotAt: lastSnapshotAt,
            lastEventCursor: replayBuffer.latestCursor(),
            pairedDevice: pairingManager.isPaired,
            notificationRegistration: false,
            irohState: irohDiagnostics.state,
            irohEndpointID: irohDiagnostics.endpointID,
            irohPath: irohDiagnostics.peers[deviceID]?.path ?? .unknown,
            irohActivePeerCount: irohDiagnostics.peers.count,
            irohLastTransitionAt: irohDiagnostics.lastTransitionAt,
            irohLastError: irohDiagnostics.lastError
        )
    }

    @discardableResult
    func revokePairedDevice(id: String) -> RemoteGatewayRevocationResult {
        do {
            try pairingManager.revokeDevice(id: id)
            refreshPairingStatus()
            lastError = nil
            return .success
        } catch {
            refreshPairingStatus()
            lastError = error.localizedDescription
            Self.unpairLogger.error("Durable credential revocation failed")
            return .failed
        }
    }

    func resetUnreadablePairingStorage() {
        do {
            try pairingManager.resetUnreadableStorage()
            pairingCode = nil
            refreshPairingStatus()
            lastError = nil
        } catch {
            refreshPairingStatus()
            lastError = error.localizedDescription
        }
    }

    func retryPairingStorage() {
        pairingManager.retryStorageRead()
        if isRunning, let server = irohAdapter.currentAddress,
           let advertisement = pairingManager.restoreAdvertisement(server: server)
        {
            pairingCode = Self.makePairingCode(for: advertisement)
        }
        lastError = pairingManager.storageError?.localizedDescription
        refreshPairingStatus()
    }

    private func refreshPairingStatus() {
        let updated = pairingManager.status
        let devices = pairingManager.pairedDevices
        guard pairingStatus != updated || pairedDevices != devices else { return }
        if pairedDevices != devices {
            let activeIDs = Set(devices.filter { !$0.isExpired }.map(\.id))
            retainControlServices(for: activeIDs)
            if !pairedDevices.isEmpty {
                irohAdapter.retainSessions(for: activeIDs)
                workspaceVoice.invalidateIfUnauthorized()
            }
            pairedDevices = devices
        }
        if pairingManager.storageError == nil, !workspaceVoiceConsents.isEmpty {
            let current = devices.compactMap { pairingManager.credentialFingerprint(deviceID: $0.id) }
            if !workspaceVoiceConsents.isSubset(of: current) {
                workspaceVoiceConsents.formIntersection(current)
            }
        }
        pairingStatus = updated
        if case .codeReady = updated {} else { pairingCode = nil }
        schedulePairingExpiry()
    }

    /// The one timer that outlives a stopped listener, so it runs only while the feature is on.
    private func schedulePairingExpiry() {
        pairingExpiryTask?.cancel()
        pairingExpiryTask = nil
        guard isEnabled else { return }
        var deadlines = pairedDevices.filter { !$0.isExpired }.map(\.expiresAt)
        switch pairingStatus {
        case let .codeReady(expiresAt), let .pending(_, expiresAt): deadlines.append(expiresAt)
        default: break
        }
        guard let expiry = deadlines.min() else { return }
        pairingExpiryTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(max(0, expiry.timeIntervalSinceNow) + 0.05))
                self?.refreshPairingStatus()
            } catch {
                return
            }
        }
    }

    func publish(_ event: RemoteEvent) async -> RemoteEvent {
        await replayBuffer.append(event)
    }

    private func makeRoutingServices() -> RemoteGatewayRoutingServices {
        RemoteGatewayRoutingServices(
            authorize: { [unowned self] context in
                isEnabled && isRunning && pairingManager.isAuthorizedIroh(
                    authorizationHeader: context.authorizationHeader,
                    deviceID: context.deviceID,
                    authenticatedPeerEndpointID: context.endpointID
                )
            },
            unpair: { [unowned self] deviceID in
                revokePairedDevice(id: deviceID)
            },
            snapshot: { [unowned self] in
                guard await refreshBeforeRemoteRead() else { return nil }
                return await snapshot()
            },
            diagnostics: { [unowned self] deviceID in
                await diagnostics(deviceID: deviceID)
            },
            history: { [unowned self] request in
                guard let readService = makeReadService() else { return nil }
                return try await readService.history(request)
            },
            transcript: { [unowned self] request in
                guard let readService = makeReadService() else { return .unavailable }
                do {
                    let page = try await readService.transcript(
                        sessionID: request.sessionID,
                        paging: request.paging,
                        limit: request.limit,
                        includeDetails: request.includeDetails
                    )
                    return await .success(RemoteTranscriptPage(
                        sessionID: page.sessionID,
                        items: page.items,
                        nextSequenceIndex: page.nextSequenceIndex,
                        hasMore: page.hasMore,
                        eventCursor: replayBuffer.latestCursor(),
                        pagingMode: page.pagingMode,
                        olderCursor: page.olderCursor,
                        hasOlder: page.hasOlder,
                        transcriptRevision: page.transcriptRevision,
                        transcriptRevisionEpoch: transcriptRevisionEpoch,
                        chatConfiguration: page.chatConfiguration
                    ))
                } catch let error as RemoteReadServiceError {
                    switch error {
                    case .workspaceNotFound:
                        return .failed
                    case .sessionNotFound:
                        return .sessionNotFound(error.localizedDescription)
                    case .transcriptItemNotFound:
                        return .itemNotFound(error.localizedDescription)
                    case .invalidCursor:
                        return .invalidCursor(error.localizedDescription)
                    }
                } catch {
                    return .failed
                }
            },
            replay: { [unowned self] cursor in
                guard await refreshBeforeRemoteRead() else { return .snapshotRequired }
                return await replayBuffer.replay(
                    after: cursor,
                    desktopInstanceID: pairingManager.desktopInstanceID
                )
            },
            authorizationState: { [unowned self] in
                authorizationState
            },
            commandGeneration: { [unowned self] in commandGeneration },
            execute: { [unowned self] command, deviceID, authorizeDispatch in
                guard let controlService = controlService(for: deviceID) else { return .unavailable }
                do {
                    return try await .success(controlService.execute(command, authorizeDispatch: authorizeDispatch))
                } catch let error as RemoteAgentControlServiceError {
                    return .rejected(error.localizedDescription)
                } catch {
                    return .failed
                }
            },
            eventCursor: { [unowned self] in
                await replayBuffer.latestCursor()
            },
            imageAttachment: { [unowned self] request in
                guard let readService = makeReadService() else { return nil }
                return try await readService.imageAttachment(request)
            },
            pairIroh: { [unowned self] request, peerEndpointID in
                guard isEnabled, isRunning else {
                    return .failure(RemoteGatewaySecurityError.gatewayUnavailable)
                }
                do {
                    let response = try pairingManager.pairIroh(
                        request: request,
                        authenticatedPeerEndpointID: peerEndpointID,
                        serverEndpointID: irohAdapter.currentAddress?.endpointID ?? "",
                        desktop: desktopSummary
                    )
                    refreshPairingStatus()
                    pairingCode = nil
                    lastError = nil
                    return .success(response)
                } catch {
                    refreshPairingStatus()
                    return .failure(error)
                }
            },
            confirmIroh: { [unowned self] confirmation, peerEndpointID in
                guard isEnabled, isRunning else { throw RemoteGatewaySecurityError.gatewayUnavailable }
                defer { refreshPairingStatus() }
                let promoted = try pairingManager.confirmIroh(
                    confirmation,
                    authenticatedPeerEndpointID: peerEndpointID,
                    serverEndpointID: irohAdapter.currentAddress?.endpointID ?? ""
                )
                if promoted {
                    pairingCode = nil
                    lastError = nil
                }
            },
            bootstrapSnapshot: { [unowned self] deviceID in
                guard await refreshBeforeRemoteRead() else { return nil }
                let result = await snapshot(bootstrap: true, deviceID: deviceID)
                lastSnapshotAt = Date()
                return result
            },
            workspaceVoiceConsent: { [unowned self] in allowsWorkspaceVoiceDataSharing(deviceID: $0) },
            workspaceVoice: { [unowned self] request, context in
                let generation = commandGeneration
                let isAuthorized: @MainActor () -> Bool = { [weak self] in
                    guard let self else { return false }
                    return commandGeneration == generation && authorizationState.allows(.control)
                        && requestRouter.isAuthorized(context)
                        && (request.action != .start || allowsWorkspaceVoiceDataSharing(deviceID: context.deviceID))
                }
                return try workspaceVoice.handle(request, peerEndpointID: context.endpointID, isAuthorized: isAuthorized) { [weak self] in
                    guard let self else { throw RemoteWorkspaceVoiceError.unavailable }
                    if voiceWindows(request.workspaceID).isEmpty {
                        try await setWorkspacePresentation(.init(workspaceID: request.workspaceID, isOpen: true), source: .voice) {
                            guard isAuthorized() else { throw RemoteWorkspaceVoiceError.unavailable }
                        }
                    }
                    return try makeWorkspaceVoiceAccess(workspaceID: request.workspaceID, deviceID: context.deviceID, isCallAuthorized: isAuthorized)
                }
            },
            workspacePresentation: { [unowned self] request, authorizeDispatch in
                try await setWorkspacePresentation(request, authorizeDispatch: authorizeDispatch)
            }
        )
    }

    private func voiceWindows(_ workspaceID: UUID) -> [WindowState] {
        guard let manager = windowStatesManager else { return [] }
        return RemoteWorkspacePresentationController.windows(showing: workspaceID, in: manager).filter {
            $0.workspaceManager.activeWorkspace?.isEphemeral == false
        }
    }

    private func setWorkspacePresentation(
        _ request: RemoteWorkspacePresentation,
        source: RemoteWorkspacePresentationController.OpenSource = .picker,
        authorizeDispatch: RemoteDispatchAuthorization
    ) async throws {
        guard let manager = windowStatesManager else { throw RemoteWorkspaceVoiceError.unavailable }
        try await workspacePresentation.set(
            request,
            source: source,
            in: manager,
            isVoiceActive: workspaceVoice.isUsingWorkspace,
            authorizeDispatch: authorizeDispatch
        )
    }

    private func makeWorkspaceVoiceAccess(
        workspaceID: UUID,
        deviceID: String,
        bypassRunningCheck: Bool = false,
        isCallAuthorized: @escaping @MainActor () -> Bool
    ) throws -> RemoteWorkspaceVoiceAccess {
        guard let workspace = voiceWindows(workspaceID).first?.workspaceManager.activeWorkspace else {
            throw RemoteWorkspaceVoiceError.workspaceClosed
        }
        let isAuthorized = { [weak self] in
            isCallAuthorized() && self?.voiceWindows(workspaceID).isEmpty == false
        }
        let readService = { [weak self] () throws -> WindowRemoteReadService in
            guard let self, isAuthorized() else { throw RemoteWorkspaceVoiceError.unavailable }
            return WindowRemoteReadService(
                contexts: voiceWindows(workspaceID).map { ($0.agentModeViewModel, $0.workspaceManager) },
                revisionTracker: transcriptRevisionTracker,
                workspaceScope: workspaceID
            )
        }
        // A call can outlast the phone's control connection, when the poll defers snapshots.
        let liveSessions = { [weak self] () async throws -> [RemoteSessionSummary] in
            guard let self, await refreshBeforeRemoteRead(bypassRunningCheck: bypassRunningCheck), let lastPublishedSnapshot else {
                throw RemoteWorkspaceVoiceError.unavailable
            }
            return lastPublishedSnapshot.sessions.filter {
                $0.isLive && UUID(uuidString: $0.workspaceID) == workspaceID
            }
        }
        return RemoteWorkspaceVoiceAccess(
            workspaceID: workspaceID,
            name: workspace.name,
            isAuthorized: isAuthorized,
            liveSessions: liveSessions,
            history: { request in
                let live = try await liveSessions()
                return try await readService().history(
                    request,
                    including: live.map(RemoteWorkspaceVoiceChatTools.historyEntry(for:))
                )
            },
            transcript: { sessionID, before in
                try await readService().transcript(
                    sessionID: sessionID, paging: .recentBackward(before: before),
                    limit: 12, includeDetails: false
                )
            },
            dispatch: { [weak self] request, leaseIsValid in
                guard let self, isAuthorized(), leaseIsValid(), let controlService = controlService(for: deviceID) else {
                    throw RemoteWorkspaceVoiceError.unavailable
                }
                let required = RemoteGatewayRequestRouter.requiredAuthority(for: request.operation)
                return try await controlService.dispatchWorkspaceVoiceCommand(request, workspaceID: workspaceID) {
                    try Task.checkCancellation()
                    guard isAuthorized(), leaseIsValid() else { throw RemoteWorkspaceVoiceError.unavailable }
                    guard self.authorizationState.allows(required) else {
                        throw RemoteAgentControlServiceError.commandRejected("Changing Mac-wide tools requires Danger permission on the Mac.")
                    }
                }
            },
            catalog: { [weak self] in
                guard let self, isAuthorized(), let primary = voiceWindows(workspaceID).first else {
                    throw RemoteWorkspaceVoiceError.unavailable
                }
                let windows = windowStatesManager?.allWindows.filter { !$0.isClosing && $0 !== primary } ?? []
                return await DesktopRemoteCatalogService(
                    agentModes: ([primary] + windows).map(\.agentModeViewModel)
                ).remoteCatalog()
            },
            browse: { [weak self] operation, path in
                guard let self, isAuthorized(), let window = voiceWindows(workspaceID).first else {
                    throw RemoteWorkspaceVoiceError.unavailable
                }
                return try await RemoteWorkspaceVoiceFiles(window: window, workspaceID: workspaceID).execute(operation, path: path)
            },
            canConfigureTools: { [weak self] in
                self?.authorizationState.allows(.danger) == true
            }
        )
    }

    /// Only a phone reads snapshots and events, and each read refreshes first.
    private var mayDeferSnapshot: Bool {
        irohDiagnostics.peers.isEmpty
    }

    /// A peer can bootstrap or replay before the timer notices the connection.
    /// Establish a full baseline first, and include changes deferred while offline.
    private func refreshBeforeRemoteRead(bypassRunningCheck: Bool = false) async -> Bool {
        let generation = irohGeneration
        if lastPublishedSnapshot == nil || deferredIdleRefresh {
            // A notification can coalesce behind an active publisher. A peer
            // needs its baseline committed before returning a cursor.
            if liveStatePublisherGeneration == generation {
                await withCheckedContinuation { continuation in
                    baselineReaders.append(continuation)
                    #if DEBUG
                        test_baselineReaderWaiting?()
                    #endif
                }
            } else {
                await publishLiveStateChanges(bypassRunningCheck: bypassRunningCheck)
            }
        }
        return generation == irohGeneration && (bypassRunningCheck || isRunning)
            && !Task.isCancelled && lastPublishedSnapshot != nil && !deferredIdleRefresh
    }

    private func finishLivePublication() {
        liveStatePublisherGeneration = nil
        let readers = baselineReaders
        baselineReaders.removeAll()
        for reader in readers {
            reader.resume()
        }
    }

    private func startEventPolling() {
        runtimeStoreObserver?.cancel()
        let observerTask = Task { [weak self] in
            let stream = await AgentSessionRuntimeStore.shared.w25ObserveWriterRunStateChanges()
            for await _ in stream {
                guard let self, isRunning else { break }
                guard !mayDeferSnapshot else { continue }
                let windows = (windowStatesManager?.allWindows ?? []).filter { !$0.isClosing }
                guard await RemoteDetachedCanonicalHostResolver.hasDetachedHosts(windows: windows) else { continue }
                scheduleDetachedObservationPublish()
            }
        }
        runtimeStoreObserver = AnyCancellable { observerTask.cancel() }
        eventPollTask?.cancel()
        eventPollTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                let isIdle = mayDeferSnapshot && pairingCode == nil && !availabilityController.preventsIdleSleepForActiveRun
                let pollIntervalNanoseconds: UInt64 = isIdle ? 3_000_000_000 : 1_000_000_000
                try? await Task.sleep(nanoseconds: pollIntervalNanoseconds)
                guard !Task.isCancelled else { return }
                refreshPairingStatus()
                irohAdapter.refreshLiveness()
                await publishLiveStateChanges(timerPoll: true)
            }
        }
    }

    /// The gateway publishes bounded, sanitized coarse events from the same
    /// authoritative snapshot used by GET /snapshot. This keeps the gateway
    /// independent of individual Agent Mode runners while still making live
    /// state changes observable to a reconnecting phone.
    private func publishLiveStateChanges(bypassRunningCheck: Bool = false, timerPoll: Bool = false) async {
        guard bypassRunningCheck || isRunning else { return }
        let generation = irohGeneration
        if liveStatePublisherGeneration == generation {
            needsLiveStateRepublish = true
            return
        }
        liveStatePublisherGeneration = generation
        defer {
            if liveStatePublisherGeneration == generation {
                finishLivePublication()
            }
        }
        var mayDefer = timerPoll
        repeat {
            needsLiveStateRepublish = false
            await publishLiveStateChangesPass(bypassRunningCheck: bypassRunningCheck, timerPoll: mayDefer)
            mayDefer = false
        } while generation == irohGeneration && needsLiveStateRepublish
            && (bypassRunningCheck || isRunning) && !Task.isCancelled
    }

    private func publishLiveStateChangesPass(bypassRunningCheck: Bool, timerPoll: Bool) async {
        guard bypassRunningCheck || isRunning else { return }
        let generation = irohGeneration
        let detached = await syncDetachedSessionObservations(bypassRunningCheck: bypassRunningCheck)
        let windows = (windowStatesManager?.allWindows ?? []).filter { !$0.isClosing }
        let hasActiveRun = await AgentSessionRuntimeStore.shared.w25RemoteHasActiveRun(
            windows: windows.map { (scope: $0.agentModeViewModel.runtimeSessionStore, index: $0.agentModeViewModel.sessionIndex) },
            detached: detached
        )
        guard generation == irohGeneration, !Task.isCancelled else { return }
        availabilityController.update(hasActiveRun: hasActiveRun)
        // The first pass builds, so a phone resuming from an older cursor has a baseline. So does a
        // pass that a phone started waiting for.
        if timerPoll, mayDeferSnapshot, lastPublishedSnapshot != nil, baselineReaders.isEmpty {
            deferredIdleRefresh = true
            return
        }
        // Read the versions before building so changes during a suspended build are seen next pass.
        // Do not keep the index itself alive across saves.
        let inputs = windows.map { window in
            let agent = window.agentModeViewModel
            return WindowInput(
                window: ObjectIdentifier(window), scope: agent.runtimeSessionStore.id,
                activeWorkspace: window.workspaceManager.activeWorkspaceID, owner: agent.sessionIndexOwner,
                workspaceRevision: window.workspaceManager.workspacePublicationRevision,
                indexRevision: agent.sessionIndexStore.sessionIndexRevision,
                availability: agent.agentAvailabilityContext, agents: agent.availableAgents,
                codexModels: agent.codexDynamicModels, acpRevision: agent.acpDynamicModelRevision
            )
        }
        let live = await AgentSessionRuntimeStore.shared.changedRemotePollSessions(
            scopes: windows.map(\.agentModeViewModel.runtimeSessionStore), detached: detached, previous: lastLiveInputs
        )
        guard generation == irohGeneration, !Task.isCancelled else { return }
        if let previous = lastPublishedSnapshot, !deferredIdleRefresh, baselineReaders.isEmpty,
           previous.authorization == authorizationState, inputs == lastWindowInputs, live == nil {
            // Workflow, provider defaults and tool permissions can change independently of any chat.
            if windows.isEmpty, detached.isEmpty { return }
            let catalog = await DesktopRemoteCatalogService(agentModes: windows.map(\.agentModeViewModel)).remoteCatalog()
            guard generation == irohGeneration, !Task.isCancelled else { return }
            if catalog.workflows == previous.workflowCatalog, catalog.agents == previous.agentCatalog,
               catalog.metadata == previous.agentCatalogMetadata { return }
        }
        #if DEBUG
            await test_beforeLiveSnapshot?()
        #endif
        let current = await snapshot()
        guard generation == irohGeneration, !Task.isCancelled else { return }
        guard let previous = lastPublishedSnapshot else {
            lastWindowInputs = inputs
            if let live { lastLiveInputs = live }
            lastPublishedSnapshot = current
            deferredIdleRefresh = false
            return
        }

        var pendingEvents: [RemoteEvent] = []

        if previous.authorization != current.authorization {
            pendingEvents.append(RemoteEvent(
                desktopInstanceID: pairingManager.desktopInstanceID,
                type: .authorizationChanged,
                payload: .authorization(current.authorization)
            ))
        }

        if previous.workflowCatalog != current.workflowCatalog
            || previous.agentCatalog != current.agentCatalog
            || previous.agentCatalogMetadata != current.agentCatalogMetadata
        {
            pendingEvents.append(RemoteEvent(
                desktopInstanceID: pairingManager.desktopInstanceID,
                type: .catalogChanged,
                payload: .catalog(
                    RemoteCatalogPayload(
                        workflows: current.workflowCatalog,
                        agents: current.agentCatalog,
                        metadata: current.agentCatalogMetadata
                    )
                )
            ))
        }

        let oldWorkspaces = Dictionary(uniqueKeysWithValues: previous.workspaces.map { ($0.workspaceID, $0) })
        for workspace in current.workspaces where oldWorkspaces[workspace.workspaceID] != workspace {
            let type: RemoteEventType = workspace.isOpen ? .workspaceReady : .workspaceOpening
            pendingEvents.append(RemoteEvent(
                desktopInstanceID: pairingManager.desktopInstanceID,
                type: type,
                workspaceID: workspace.workspaceID,
                payload: .workspace(workspace)
            ))
        }

        let oldSessions = Dictionary(uniqueKeysWithValues: previous.sessions.map { ($0.sessionID, $0) })
        for session in current.sessions {
            guard let old = oldSessions[session.sessionID] else {
                pendingEvents.append(RemoteEvent(
                    desktopInstanceID: pairingManager.desktopInstanceID,
                    type: .sessionCreated,
                    workspaceID: session.workspaceID,
                    sessionID: session.sessionID,
                    payload: .session(session)
                ))
                continue
            }
            guard old != session else { continue }
            if let event = Self.transcriptRevisionEvent(
                old: old,
                current: session,
                desktopInstanceID: pairingManager.desktopInstanceID
            ) {
                pendingEvents.append(event)
            }
            guard Self.hasSessionChangeExcludingTranscriptRevision(old: old, current: session) else {
                continue
            }
            let type: RemoteEventType = if old.runState != session.runState {
                switch session.runState {
                case .working: .runStarted
                case .waitingForInput: .runWaitingForInput
                case .completed: .runCompleted
                case .failed: .runFailed
                case .cancelled: .runCancelled
                default: .sessionUpdated
                }
            } else if old.latestMeaningfulActivity != session.latestMeaningfulActivity {
                .runProgressed
            } else if old.pendingInteraction == nil, session.pendingInteraction != nil {
                .interactionCreated
            } else if old.pendingInteraction != nil, session.pendingInteraction == nil {
                .interactionResolved
            } else {
                .sessionUpdated
            }
            pendingEvents.append(RemoteEvent(
                desktopInstanceID: pairingManager.desktopInstanceID,
                type: type,
                workspaceID: session.workspaceID,
                sessionID: session.sessionID,
                payload: .session(session)
            ))
        }

        let oldAttention = Dictionary(uniqueKeysWithValues: previous.attentionItems.map { ($0.id, $0) })
        let currentAttention = Dictionary(uniqueKeysWithValues: current.attentionItems.map { ($0.id, $0) })
        for item in current.attentionItems where oldAttention[item.id] != item {
            pendingEvents.append(RemoteEvent(
                desktopInstanceID: pairingManager.desktopInstanceID,
                type: .interactionCreated,
                sessionID: item.sessionID,
                payload: .attention(item)
            ))
        }
        for id in oldAttention.keys where currentAttention[id] == nil {
            pendingEvents.append(RemoteEvent(
                desktopInstanceID: pairingManager.desktopInstanceID,
                type: .interactionResolved,
                payload: .attentionRemoved(id)
            ))
        }

        for event in RemoteEventCoalescer.coalesce(pendingEvents) {
            guard generation == irohGeneration, !Task.isCancelled else { return }
            _ = await publish(event)
        }

        guard generation == irohGeneration, !Task.isCancelled else { return }
        lastWindowInputs = inputs
        if let live { lastLiveInputs = live }
        lastPublishedSnapshot = current
        deferredIdleRefresh = false
    }

    static func transcriptRevisionEvent(
        old: RemoteSessionSummary,
        current: RemoteSessionSummary,
        desktopInstanceID: String
    ) -> RemoteEvent? {
        guard old.transcriptRevision != current.transcriptRevision,
              let revision = current.transcriptRevision
        else { return nil }
        return RemoteEvent(
            desktopInstanceID: desktopInstanceID,
            type: .transcriptItemsAppended,
            workspaceID: current.workspaceID,
            sessionID: current.sessionID,
            payload: .text(String(revision))
        )
    }

    static func hasSessionChangeExcludingTranscriptRevision(
        old: RemoteSessionSummary,
        current: RemoteSessionSummary
    ) -> Bool {
        old.sessionID != current.sessionID
            || old.workspaceID != current.workspaceID
            || old.composeTabID != current.composeTabID
            || old.parentSessionID != current.parentSessionID
            || old.sessionName != current.sessionName
            || old.workflow != current.workflow
            || old.workflowID != current.workflowID
            || old.runStartedAt != current.runStartedAt
            || old.agent != current.agent
            || old.model != current.model
            || old.reasoningEffort != current.reasoningEffort
            || old.configurationControls != current.configurationControls
            || old.runState != current.runState
            || old.lifecycleStage != current.lifecycleStage
            || old.latestMeaningfulActivity != current.latestMeaningfulActivity
            || old.pendingInteraction != current.pendingInteraction
            || old.childSessionIDs != current.childSessionIDs
            || old.worktreeSummary != current.worktreeSummary
            || old.mergeAttention != current.mergeAttention
            || old.failureSummary != current.failureSummary
            || old.lastUpdatedAt != current.lastUpdatedAt
            || old.isLive != current.isLive
    }

    private static func notificationCategory(
        old: RemoteSessionSummary,
        current: RemoteSessionSummary
    ) -> RemoteNotificationCategory? {
        if old.pendingInteraction == nil, let interaction = current.pendingInteraction {
            return interaction.kind == .approval ? .approvalRequired : .agentNeedsInput
        }
        guard old.runState != current.runState else { return nil }
        switch current.runState {
        case .completed: return .completed
        case .failed: return .failed
        default: return nil
        }
    }

    private func syncDetachedSessionObservations(
        bypassRunningCheck: Bool = false
    ) async -> [RemoteDetachedCanonicalHostResolver.ResolvedWriter] {
        guard bypassRunningCheck || isRunning else {
            detachedSessionObservations.removeAll()
            return []
        }
        let windows = (windowStatesManager?.allWindows ?? []).filter { !$0.isClosing }
        let detached = await RemoteDetachedCanonicalHostResolver.resolvedWriters(windows: windows)
        guard bypassRunningCheck || isRunning else {
            detachedSessionObservations.removeAll()
            return []
        }
        guard !mayDeferSnapshot else {
            detachedSessionObservations.removeAll()
            return detached
        }
        let activeIDs = Set(detached.map(\.ownerIdentity))
        detachedSessionObservations = detachedSessionObservations.filter { activeIDs.contains($0.key) }
        for resolved in detached {
            let key = resolved.ownerIdentity
            guard detachedSessionObservations[key] == nil else { continue }
            let session = resolved.session
            let task = Task { [weak self, session] in
                let stream = await AgentSessionRuntimeStore.shared.w25ObserveDetachedSessionChanges(session: session)
                for await _ in stream {
                    guard !Task.isCancelled, let self else { break }
                    scheduleDetachedObservationPublish()
                }
            }
            detachedSessionObservations[key] = AnyCancellable { task.cancel() }
        }
        return detached
    }

    private func scheduleDetachedObservationPublish() {
        guard isRunning, detachedObservationPublishTask == nil else { return }
        guard !mayDeferSnapshot else {
            deferredIdleRefresh = true
            return
        }
        let generation = irohGeneration
        detachedObservationPublishTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 100_000_000)
            guard let self, !Task.isCancelled else { return }
            detachedObservationPublishTask = nil
            guard isRunning, irohGeneration == generation else { return }
            await publishLiveStateChanges()
        }
    }

    private func makeReadService() -> WindowRemoteReadService? {
        guard let windowStatesManager else { return nil }
        let windows = windowStatesManager.allWindows.filter { !$0.isClosing }
        let contexts = windows
            .map { (agentMode: $0.agentModeViewModel, workspaceManager: $0.workspaceManager) }
        return WindowRemoteReadService(
            contexts: contexts,
            windows: windows,
            revisionTracker: transcriptRevisionTracker
        )
    }

    private var desktopSummary: RemoteDesktopSummary {
        RemoteDesktopSummary(
            instanceID: pairingManager.desktopInstanceID,
            displayName: Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? MCPFilesystemIdentity.current.productDisplayName,
            appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "development",
            isAvailable: true,
            lastSeenAt: Date()
        )
    }

    private func snapshot(bootstrap: Bool = false, deviceID: String? = nil) async -> RemoteSnapshot {
        #if DEBUG
            test_snapshotBuildCount += 1
        #endif
        let authorization = authorizationState
        let windows = (windowStatesManager?.allWindows ?? []).filter { !$0.isClosing }
        if windows.isEmpty, await !RemoteDetachedCanonicalHostResolver.hasDetachedHosts(windows: []) {
            return await RemoteSnapshot(
                desktop: desktopSummary,
                connection: irohDiagnostics.connectionSummary(deviceID: deviceID),
                authorization: authorization,
                eventCursor: replayBuffer.latestCursor(),
                transcriptRevisionEpoch: transcriptRevisionEpoch
            )
        }
        let contexts = windows.map {
            (agentMode: $0.agentModeViewModel, workspaceManager: $0.workspaceManager)
        }
        let sharedDiscoveryAgents = contexts.first?.agentMode.remoteDiscoveryAgents()
        let builder = RemoteSnapshotBuilder(
            workspaceCatalog: WorkspaceManagerRemoteCatalogService(windows: windows),
            sessionQuery: AgentModeRemoteSessionQueryService(
                contexts: contexts,
                revisionTracker: transcriptRevisionTracker,
                precomputedDiscoveryAgents: sharedDiscoveryAgents
            ),
            workflowCatalog: DesktopRemoteCatalogService(
                agentModes: contexts.map(\.agentMode),
                precomputedDiscoveryAgents: sharedDiscoveryAgents
            )
        )
        return await builder.build(
            desktop: desktopSummary,
            connection: irohDiagnostics.connectionSummary(deviceID: deviceID),
            authorization: authorization,
            eventCursor: replayBuffer.latestCursor(),
            transcriptRevisionEpoch: transcriptRevisionEpoch,
            bootstrap: bootstrap
        )
    }

    #if DEBUG
        func test_snapshot(bootstrap: Bool = false) async -> RemoteSnapshot {
            await snapshot(bootstrap: bootstrap)
        }

        func test_publishLiveStateChanges(timerPoll: Bool = false) async {
            await publishLiveStateChanges(bypassRunningCheck: true, timerPoll: timerPoll)
        }

        @discardableResult
        func test_refreshBeforeRemoteRead() async -> Bool {
            await refreshBeforeRemoteRead(bypassRunningCheck: true)
        }

        func test_workspaceVoiceAccess(workspaceID: UUID) throws -> RemoteWorkspaceVoiceAccess {
            try makeWorkspaceVoiceAccess(workspaceID: workspaceID, deviceID: "test", bypassRunningCheck: true) { true }
        }

        func test_replayEvents(after cursor: UInt64) async -> [RemoteEvent] {
            switch await replayBuffer.replay(
                after: cursor,
                desktopInstanceID: pairingManager.desktopInstanceID
            ) {
            case let .events(events): events
            case .snapshotRequired: []
            }
        }
    #endif
}

enum RemoteGatewayError: LocalizedError {
    case configurationUnavailable

    var errorDescription: String? {
        switch self {
        case .configurationUnavailable: "Remote gateway configuration is unavailable."
        }
    }
}
