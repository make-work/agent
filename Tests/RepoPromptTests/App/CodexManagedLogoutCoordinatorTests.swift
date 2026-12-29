import Foundation
import os
import RepoPromptAgentRuntime
@testable import RepoPromptApp
import RepoPromptCodexProvider
import RepoPromptDomainRuntime
import RepoPromptSecureStorage
import RepoPromptSettingsCore
import XCTest

@MainActor
final class CodexManagedLogoutCoordinatorTests: XCTestCase {
    func testLogoutFailureUnfencesNewWorkWithoutClaimingSuccess() async {
        let fence = CodexManagedSessionFence()
        let participant = ManagedLogoutParticipant()
        let coordinator = CodexManagedLogoutCoordinator(
            fence: fence,
            logoutOperation: { .failed(message: "logout rejected") }
        )

        let result = await coordinator.stopSessionsAndSignOut(participants: [participant])

        XCTAssertEqual(result, .failed(message: "logout rejected"))
        XCTAssertEqual(participant.stopCount, 1)
        XCTAssertFalse(fence.isFenced)
        XCTAssertFalse(fence.isLogoutInProgress)
    }

    func testLogoutFailureRunsRestartableTeardownRecoveryOnce() async {
        let fence = CodexManagedSessionFence()
        let participant = ManagedLogoutParticipant()
        let teardownCounter = ManagedLogoutCounter()
        let recoveryCounter = ManagedLogoutCounter()
        let coordinator = CodexManagedLogoutCoordinator(
            fence: fence,
            logoutOperation: { .failed(message: "logout rejected") }
        )

        let result = await coordinator.stopSessionsAndSignOut(
            participants: [participant],
            additionalTeardown: { teardownCounter.increment() },
            failedLogoutRecovery: { recoveryCounter.increment() }
        )

        XCTAssertEqual(result, .failed(message: "logout rejected"))
        XCTAssertEqual(teardownCounter.value, 1)
        XCTAssertEqual(recoveryCounter.value, 1)
        XCTAssertFalse(fence.isFenced)
        XCTAssertFalse(fence.isLogoutInProgress)
    }

    func testConfirmationDecisionSeamOffersOnlyCancelOrDestructiveStopAndSignOut() {
        XCTAssertFalse(CodexManagedSignOutConfirmation.shouldProceed(with: .cancel))
        XCTAssertTrue(CodexManagedSignOutConfirmation.shouldProceed(with: .stopSessionsAndSignOut))
        XCTAssertEqual(CodexManagedSignOutConfirmation.cancelTitle, "Cancel")
        XCTAssertEqual(CodexManagedSignOutConfirmation.confirmTitle, "Stop Sessions & Sign Out")
    }

    func testSharedSessionSettingsSnapshotReadsCodexPreferencesOffMain() async {
        let workspaceID = UUID()
        let mainSnapshot = GlobalSettingsStore.shared.sessionSettings()
        let offMain = await Task.detached {
            let snapshot = GlobalSettingsStore.sharedSessionSettings()
            return (
                snapshot: snapshot,
                goalEnabled: CodexGoalSupport.isEnabled(persistedValue: snapshot.codexGoalSupportEnabledStored),
                reasoningSummariesEnabled: CodexReasoningSummaries.isEnabled(
                    persistedValue: snapshot.codexReasoningSummariesEnabledStored
                ),
                memoriesEnabled: CodexMemories.isEnabled(persistedValue: snapshot.codexMemoriesEnabledStored),
                computerUseEnabled: CodexComputerUseWorkflow.isEnabled(
                    persistedValue: snapshot.codexComputerUseEnabledStored
                ),
                strictHookMode: snapshot.codexHookApprovalStrictModeEnabled(workspaceID: workspaceID)
            )
        }.value

        XCTAssertEqual(offMain.snapshot, mainSnapshot)
        XCTAssertEqual(
            offMain.goalEnabled,
            CodexGoalSupport.isEnabled(persistedValue: mainSnapshot.codexGoalSupportEnabledStored)
        )
        XCTAssertEqual(
            offMain.reasoningSummariesEnabled,
            CodexReasoningSummaries.isEnabled(persistedValue: mainSnapshot.codexReasoningSummariesEnabledStored)
        )
        XCTAssertEqual(
            offMain.memoriesEnabled,
            CodexMemories.isEnabled(persistedValue: mainSnapshot.codexMemoriesEnabledStored)
        )
        XCTAssertEqual(
            offMain.computerUseEnabled,
            CodexComputerUseWorkflow.isEnabled(persistedValue: mainSnapshot.codexComputerUseEnabledStored)
        )
        XCTAssertEqual(
            offMain.strictHookMode,
            mainSnapshot.codexHookApprovalStrictModeEnabled(workspaceID: workspaceID)
        )
    }
}

@MainActor
private final class ManagedLogoutCounter {
    private(set) var value = 0

    func increment() {
        value += 1
    }
}

@MainActor
private final class ManagedLogoutParticipant: CodexManagedSessionShutdownParticipant {
    private(set) var stopCount = 0

    func stopCodexSessionsForManagedLogout() async {
        stopCount += 1
    }
}

@MainActor
final class CodexAllowanceStoreTests: XCTestCase {
    private final class Client: CodexManagedAuthRPCClient {
        let requests = OSAllocatedUnfairLock(initialState: 0)
        func updateDefaultRequestTimeout(_: TimeInterval?) async {}
        func startIfNeeded() async throws {}
        func stop() async {}
        func subscribeNotifications() async -> AsyncStream<CodexAppServerClient.Notification> {
            AsyncStream { $0.finish() }
        }

        func request(method: String, params _: [String: Any]?, timeout _: TimeInterval?) async throws -> [String: Any] {
            requests.withLock { $0 += 1 }
            switch method {
            case "account/read":
                return ["account": ["type": "chatgpt", "email": "private@example.invalid", "accountId": "fixture"]]
            case "account/rateLimits/read":
                let reset = Int(Date().timeIntervalSince1970) + 3600
                return ["accountId": "fixture", "rateLimits": ["primary": ["usedPercent": 40, "windowDurationMins": 300, "resetsAt": reset]]]
            default: throw URLError(.badServerResponse)
            }
        }
    }

    func testNoChooserReadsAndDisconnectOrLogoutWithoutNotification() async {
        let client = Client()
        let service = CodexManagedAuthRecoveryService(clientFactory: { client })
        let fence = CodexManagedSessionFence()
        var connected = true
        var checks = 0
        let store = CodexAllowanceStore(service: service, fence: fence, checkConnection: {
            checks += 1
            return true
        }, connected: { connected })
        XCTAssertNil(store.chooserAllowance())
        await store.check()
        let initialChecks = checks
        for _ in 0 ..< 1000 {
            XCTAssertEqual(store.chooserAllowance(), "5h 60% remaining")
        }
        XCTAssertEqual(checks, initialChecks)
        XCTAssertEqual(client.requests.withLock { $0 }, 3)
        connected = false
        XCTAssertNil(store.chooserAllowance())
        connected = true
        await store.check()
        let token = fence.beginLogout()
        fence.finishLogout(token: token, succeeded: false)
        XCTAssertNil(store.chooserAllowance())
    }
}

final class CodexManagedAccountRefreshTests: XCTestCase {
    /// Scripted `account/read` answers (an empty ID means signed out).
    private final class ScriptedAccountClient: CodexManagedAuthRPCClient, @unchecked Sendable {
        private let lock = NSLock()
        private var accountReads: [String?]
        private let readError: Error
        var remainingReads: Int {
            lock.withLock { accountReads.count }
        }

        init(accountReads: [String?], readError: Error = URLError(.timedOut)) {
            self.accountReads = accountReads
            self.readError = readError
        }

        func updateDefaultRequestTimeout(_: TimeInterval?) async {}
        func startIfNeeded() async throws {}
        func stop() async {}

        func request(method: String, params _: [String: Any]?, timeout _: TimeInterval?) async throws -> [String: Any] {
            lock.lock()
            let accountID = accountReads.isEmpty ? "" : accountReads.removeFirst()
            lock.unlock()
            guard let accountID else { throw readError }
            guard !accountID.isEmpty else {
                return ["account": NSNull(), "requiresOpenaiAuth": true]
            }
            return ["account": ["type": "chatgpt", "accountId": accountID], "requiresOpenaiAuth": true]
        }

        func subscribeNotifications() async -> AsyncStream<CodexAppServerClient.Notification> {
            AsyncStream { $0.finish() }
        }
    }

    func testColdTimeoutDoesNotClaimSignOutOrEraseKnownAccount() async {
        let client = ScriptedAccountClient(accountReads: [nil, "acct-A", nil, ""])
        let service = CodexManagedAuthRecoveryService(clientFactory: { client }, refreshRequestTimeout: 1)
        let unavailable = CodexManagedAuthRefreshResult.temporarilyUnavailable(
            message: CodexManagedAuthRecoveryClassifier.temporaryVerificationFailureMessage
        )

        let cold = await service.refreshManagedAccount()
        XCTAssertEqual(cold, unavailable)
        _ = await service.refreshManagedAccount()
        let warm = await service.refreshManagedAccount()
        XCTAssertEqual(warm, unavailable)
        let retained = await service.managedAccountSnapshot()
        XCTAssertEqual(retained?.accountID, "acct-A")

        let expired = await service.refreshManagedAccount()
        XCTAssertEqual(expired, .requiresUserLogin(message: CodexManagedAuthRecoveryClassifier.manualLoginGuidanceMessage))
        let cleared = await service.managedAccountSnapshot()
        XCTAssertNil(cleared)
    }

    func testOnlyDefinitiveAccountReadRPCRefreshRejectionRequiresLogin() async {
        let permanentMessage = "Your access token could not be refreshed because your refresh token has expired. Please log out and sign in again."
        let cases: [(method: String, code: Int, message: String, requiresLogin: Bool)] = [
            ("account/read", -32603, permanentMessage, true),
            ("account/read", -32603, "workspace routing discovery unauthorized (401)", false),
            ("account/read", -32603, "workspace routing discovery timed out", false),
            ("account/read", -32001, permanentMessage, false),
            ("initialize", -32603, permanentMessage, false)
        ]

        for (method, code, message, requiresLogin) in cases {
            let rpcError = CodexAppServerClient.ClientError.requestFailed(
                .init(method: method, code: code, message: message, data: nil)
            )
            let client = ScriptedAccountClient(accountReads: ["acct-A", nil], readError: rpcError)
            let service = CodexManagedAuthRecoveryService(clientFactory: { client }, refreshRequestTimeout: 1)
            _ = await service.refreshManagedAccount()
            let result = await service.refreshManagedAccount()
            let account = await service.managedAccountSnapshot()

            if requiresLogin {
                XCTAssertEqual(result, .requiresUserLogin(message: CodexManagedAuthRecoveryClassifier.manualLoginGuidanceMessage))
                XCTAssertNil(account)
            } else {
                XCTAssertEqual(result, .temporarilyUnavailable(message: CodexManagedAuthRecoveryClassifier.temporaryVerificationFailureMessage))
                XCTAssertEqual(account?.accountID, "acct-A")
            }
        }
    }

    private actor ModelSpy: CodexModelListingClient {
        let listed = XCTestExpectation(description: "model discovery resumed")
        private(set) var calls = 0

        func listModels(limit _: Int) async throws -> [CodexAppServerClient.RemoteModel] {
            calls += 1
            listed.fulfill()
            return []
        }

        func stop() async {}
    }
}

@MainActor
extension CodexManagedAccountRefreshTests {
    func testPendingSetupDefersCachedCodexValidationAndSharedPollingAcrossWindows() async {
        let key = "CodexCLIConnected"
        let previous = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.set(true, forKey: key)
        defer { UserDefaults.standard.set(previous, forKey: key) }

        let account = ScriptedAccountClient(accountReads: ["cached"])
        let recovery = CodexManagedAuthRecoveryService(clientFactory: { account })
        let models = ModelSpy()
        let waiting = expectation(description: "shared poller waiting for Setup")
        let (completion, signal) = AsyncStream<Void>.makeStream()
        let poller = CodexModelPollingService(client: models, waitForSetup: {
            waiting.fulfill()
            for await _ in completion {
                return
            }
        })
        let keys = KeyManager(secureService: SecureKeysService(secureStorage: TestSecureStorageBackend()))
        let windows = (0 ..< 2).map { _ in
            APISettingsViewModel(
                aiQueriesService: AIQueriesService(keyManager: keys), keyManager: keys, loadStoredDataOnInit: false,
                codexModelPollingService: poller, codexManagedAuthRecovery: recovery, codexSessionFence: CodexManagedSessionFence(),
                antigravityRuntimeInstalledProvider: { false }, antigravityCLIInstalledProvider: { false }, devinRuntimeInstalledProvider: { false }
            )
        }
        defer { windows.forEach { $0.prepareForWindowClose() } }
        for settings in windows {
            settings.isClaudeCodeConnected = false
            settings.isOpenCodeConnected = false
            settings.isCursorConnected = false
            settings.isGrokBuildConnected = false
            XCTAssertTrue(settings.isCodexConnected)
            await settings.validateCachedContextBuilderProvidersIfNeeded(setupPending: true)
            XCTAssertFalse(settings.isContextBuilderProviderValidationComplete)
            XCTAssertFalse(settings.isVerifiedContextBuilderProvider(.codexExec))
            XCTAssertTrue(settings.canAttemptCodexManagedLogin)
            XCTAssertNil(settings.codexModelsTask)
            // Even a separate subscriber (Agent or Context Builder) cannot start a model probe.
            settings.startCodexModelsSubscriptionIfNeeded()
        }
        await fulfillment(of: [waiting], timeout: 2)
        XCTAssertEqual(account.remainingReads, 1)
        let pendingCalls = await models.calls
        XCTAssertEqual(pendingCalls, 0)

        windows[1].prepareForWindowClose()
        signal.finish()
        for settings in windows {
            await settings.validateCachedContextBuilderProvidersIfNeeded(setupPending: false)
        }
        await fulfillment(of: [models.listed], timeout: 2)
        XCTAssertEqual(account.remainingReads, 0)
        XCTAssertEqual(windows[0].managedCodexAccount?.accountID, "cached")
        XCTAssertTrue(windows[0].isContextBuilderProviderValidationComplete)
        XCTAssertNil(windows[1].managedCodexAccount)
        await poller.shutdown()
    }

    func testOffThenOnDuringExecutableLookupRevokesCodexTest() async throws {
        let store = GlobalSettingsStore.shared
        let client = ScriptedAccountClient(accountReads: [nil, nil])
        let recovery = CodexManagedAuthRecoveryService(clientFactory: { client }, refreshRequestTimeout: 1)
        let keys = KeyManager(secureService: SecureKeysService(secureStorage: TestSecureStorageBackend()))
        let entered = expectation(description: "Executable lookup")
        let (gate, release) = AsyncStream<Void>.makeStream()
        let settings = APISettingsViewModel(
            aiQueriesService: AIQueriesService(keyManager: keys), keyManager: keys, loadStoredDataOnInit: false,
            codexManagedAuthRecovery: recovery, codexSessionFence: CodexManagedSessionFence(),
            codexExecutablePreflight: { _ in
                entered.fulfill()
                for await _ in gate {}
                return .init(commandName: "codex", resolvedCommand: "codex", status: .available, runtime: nil, userMessage: "", debugMessage: "")
            },
            antigravityRuntimeInstalledProvider: { false }, antigravityCLIInstalledProvider: { false }, devinRuntimeInstalledProvider: { false }
        )
        defer { settings.prepareForWindowClose() }
        settings.isCodexConnected = false
        let before = settings.codexConnectionPhase
        let check = Task { try await settings.testCodexConnection() }
        await fulfillment(of: [entered], timeout: 2)
        store.setFeatures([.codex: false])
        store.setFeatures([.codex: true])
        release.finish()
        let result = try await check.value
        XCTAssertFalse(result)
        XCTAssertEqual(client.remainingReads, 2)
        XCTAssertEqual(settings.codexConnectionPhase, before)
        XCTAssertFalse(settings.isCodexConnected)
        XCTAssertNil(settings.codexError)
    }

    func testColdConnectionCheckKeepsThePersistedCodexConnectionWhenRefreshTimesOut() async {
        let defaults = UserDefaults.standard
        let key = "CodexCLIConnected"
        let previous = defaults.object(forKey: key)
        defaults.set(true, forKey: key)
        defer { defaults.set(previous, forKey: key) }

        let client = ScriptedAccountClient(accountReads: [nil, nil])
        let recovery = CodexManagedAuthRecoveryService(clientFactory: { client }, refreshRequestTimeout: 1)
        let keys = KeyManager(secureService: SecureKeysService(secureStorage: TestSecureStorageBackend()))
        let settings = APISettingsViewModel(
            aiQueriesService: AIQueriesService(keyManager: keys), keyManager: keys, loadStoredDataOnInit: false,
            codexManagedAuthRecovery: recovery, codexSessionFence: CodexManagedSessionFence(),
            codexExecutablePreflight: { _ in
                .init(
                    commandName: "codex",
                    resolvedCommand: "codex",
                    status: .available,
                    runtime: nil,
                    userMessage: "",
                    debugMessage: ""
                )
            }
        )
        defer { settings.prepareForWindowClose() }

        XCTAssertTrue(settings.isCodexConnected)
        do {
            _ = try await settings.testCodexConnection()
            XCTFail("The transient verification failure should be visible to the user")
        } catch {
            XCTAssertEqual(settings.codexError, CodexManagedAuthRecoveryClassifier.temporaryVerificationFailureMessage)
        }
        XCTAssertTrue(settings.isCodexConnected)
        XCTAssertTrue(defaults.bool(forKey: key))
    }
}

@MainActor
final class ClaudeCodeConnectionSettingsTests: XCTestCase {
    func testRevokedClaudeCheckDiscardsSuccessAndFailure() async throws {
        let defaults = UserDefaults.standard
        let key = "ClaudeCodeConnected"
        let saved = defaults.object(forKey: key)
        defaults.set(false, forKey: key)
        defer { defaults.set(saved, forKey: key) }
        for fails in [false, true] {
            let keys = KeyManager(secureService: SecureKeysService(secureStorage: TestSecureStorageBackend()))
            let settings = APISettingsViewModel(
                aiQueriesService: AIQueriesService(keyManager: keys), keyManager: keys, loadStoredDataOnInit: false,
                antigravityRuntimeInstalledProvider: { false }, antigravityCLIInstalledProvider: { false }, devinRuntimeInstalledProvider: { false }
            )
            defer { settings.prepareForWindowClose() }
            settings.isLoadingStoredKeys = true
            let started = expectation(description: "Claude probe entered")
            let release = AsyncStream<Void>.makeStream()
            let check = Task {
                try await settings.testClaudeCodeConnection { _ in
                    started.fulfill()
                    for await _ in release.stream {}
                    if fails { throw URLError(.timedOut) }
                    return true
                }
            }
            await fulfillment(of: [started], timeout: 3)
            settings.featureSettings.setFeatures([.claudeCode: false])
            defer { settings.featureSettings.setFeatures([.claudeCode: true]) }
            if !fails { settings.featureSettings.setFeatures([.claudeCode: true]) }
            release.continuation.finish()
            let connected = try await check.value
            XCTAssertFalse(connected)
            XCTAssertFalse(settings.isClaudeCodeConnected)
            XCTAssertFalse(settings.isVerifiedContextBuilderProvider(.claudeCode))
            XCTAssertFalse(defaults.bool(forKey: key))
            XCTAssertEqual(settings.claudeCodeCLIStatus, .unknown)
            XCTAssertNil(settings.claudeCodeError)
        }
    }

    func testFailedChecksShowFailureAndPreserveSavedConnection() async throws {
        let key = "ClaudeCodeConnected"
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: key)
        defaults.set(true, forKey: key)
        defer { defaults.set(previous, forKey: key) }

        let keys = KeyManager(secureService: SecureKeysService(secureStorage: TestSecureStorageBackend()))
        let settings = APISettingsViewModel(
            aiQueriesService: AIQueriesService(keyManager: keys),
            keyManager: keys,
            loadStoredDataOnInit: false
        )
        defer { settings.prepareForWindowClose() }

        XCTAssertTrue(settings.showsClaudeCodeConnectedBadge)
        let empty = try await settings.testClaudeCodeConnection(probe: { _ in false })
        XCTAssertFalse(empty)
        XCTAssertFalse(settings.showsClaudeCodeConnectedBadge)
        XCTAssertNotNil(settings.claudeCodeError)
        XCTAssertTrue(settings.isClaudeCodeConnected)
        XCTAssertTrue(defaults.bool(forKey: key))

        let failure = URLError(.timedOut)
        do {
            _ = try await settings.testClaudeCodeConnection(probe: { _ in throw failure })
            XCTFail("A failed connection probe must propagate the error")
        } catch {
            XCTAssertEqual(settings.claudeCodeError, failure.localizedDescription)
        }
        XCTAssertFalse(settings.showsClaudeCodeConnectedBadge)
        XCTAssertTrue(settings.isClaudeCodeConnected)
        XCTAssertTrue(defaults.bool(forKey: key))
    }
}
