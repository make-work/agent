import Foundation
import os
import RepoPromptAgentProviderContracts
import RepoPromptAIContracts
@testable import RepoPromptApp
import RepoPromptCodexProvider
import RepoPromptDomainRuntime
import RepoPromptSecureStorage
import RepoPromptShared
import XCTest

final class AgentPermissionSecureStoreTests: XCTestCase {
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    override func setUp() {
        super.setUp()
        encoder.outputFormatting = [.sortedKeys]
    }

    func testPlainDocumentReadUsesCanonicalPlainOnly() throws {
        let secureStrings = FakeSecurePlainStringStore()
        let key = AgentPermissionSecureDomain.codex.storageKey
        secureStrings.plainValues[key] = try encode(
            SecureCodexPermissionDocument(
                approvalPolicyRaw: CodexAgentToolPreferences.ApprovalPolicy.never.persistedValue,
                sandboxModeRaw: CodexAgentToolPreferences.SandboxMode.dangerFullAccess.persistedValue,
                approvalReviewerRaw: CodexAgentToolPreferences.ApprovalReviewer.user.persistedValue,
                bashToolEnabled: true
            )
        )
        let store = makeStore(secureStrings: secureStrings)

        let permissions = store.codexPermissions()

        XCTAssertEqual(permissions.permissionLevel(), .fullAccess)
        XCTAssertEqual(permissions.bashToolEnabled, true)
        XCTAssertEqual(secureStrings.plainGetAccessModes, [.nonInteractive(reason: .permissionDecision)])
        XCTAssertTrue(secureStrings.savedPlainValues.isEmpty)
        XCTAssertNil(store.diagnostic(for: .codex))
    }

    func testMissingDevinDocumentCreatesAndSavesProviderDefault() throws {
        let secureStrings = FakeSecurePlainStringStore()
        let key = AgentPermissionSecureDomain.devin.storageKey
        let store = makeStore(secureStrings: secureStrings)

        XCTAssertEqual(store.devinPermissions().permissionLevel(), .providerDefault)

        let saved = try decode(SecureDevinPermissionDocument.self, from: secureStrings.plainValues[key])
        XCTAssertEqual(saved.permissionLevel(), .providerDefault)
        XCTAssertNil(store.diagnostic(for: .devin))
    }

    func testMalformedDevinDocumentFailsClosedToNormal() {
        let secureStrings = FakeSecurePlainStringStore()
        secureStrings.plainValues[AgentPermissionSecureDomain.devin.storageKey] = "{"
        let store = makeStore(secureStrings: secureStrings)

        XCTAssertEqual(store.devinPermissions().permissionLevel(), .normal)
        XCTAssertEqual(store.diagnostic(for: .devin)?.kind, .decodeFailed)
    }

    func testMissingSubagentDocumentCreatesAndSavesSafeManagedPolicy() throws {
        let secureStrings = FakeSecurePlainStringStore()
        let key = AgentPermissionSecureDomain.subagent.storageKey
        let store = makeStore(secureStrings: secureStrings)

        XCTAssertEqual(store.subagentPolicy(), .safeManaged)
        XCTAssertEqual(secureStrings.plainGetAccessModes, [.nonInteractive(reason: .permissionDecision)])
        XCTAssertEqual(secureStrings.plainSaveAccessModes, [.nonInteractive(reason: .permissionDecision)])

        let saved = try decode(SecureSubagentPermissionDocument.self, from: secureStrings.plainValues[key])
        XCTAssertEqual(saved.globalPolicy(), .safeManaged)
        XCTAssertNil(store.diagnostic(for: .subagent))
    }

    func testMissingSubagentPolicyFieldNormalizesToSafeManagedPolicy() throws {
        let secureStrings = FakeSecurePlainStringStore()
        let key = AgentPermissionSecureDomain.subagent.storageKey
        secureStrings.plainValues[key] = try encode(
            SecureSubagentPermissionDocument(globalPolicyRaw: nil)
        )
        let store = makeStore(secureStrings: secureStrings)

        XCTAssertEqual(store.subagentPolicy(), .safeManaged)

        let saved = try decode(SecureSubagentPermissionDocument.self, from: secureStrings.plainValues[key])
        XCTAssertEqual(saved.globalPolicy(), .safeManaged)
        XCTAssertNil(store.diagnostic(for: .subagent))
    }

    func testMissingPlainDocumentCreatesAndSavesProductDefaults() throws {
        let secureStrings = FakeSecurePlainStringStore()
        let key = AgentPermissionSecureDomain.codex.storageKey
        let store = makeStore(secureStrings: secureStrings)

        let permissions = store.codexPermissions()

        XCTAssertEqual(permissions.permissionLevel(), .autoReview)
        XCTAssertEqual(permissions.bashToolEnabled, true)
        XCTAssertEqual(secureStrings.plainGetAccessModes, [.nonInteractive(reason: .permissionDecision)])
        XCTAssertEqual(secureStrings.plainSaveAccessModes, [.nonInteractive(reason: .permissionDecision)])
        XCTAssertTrue(secureStrings.savedPlainValues.contains { $0.key == key })

        let saved = try decode(SecureCodexPermissionDocument.self, from: secureStrings.plainValues[key])
        XCTAssertEqual(saved.permissionLevel(), .autoReview)
        XCTAssertEqual(saved.bashToolEnabled, true)
        XCTAssertNil(store.diagnostic(for: .codex))
    }

    func testMissingCodexFieldsNormalizeToProductDefaults() throws {
        let secureStrings = FakeSecurePlainStringStore()
        let key = AgentPermissionSecureDomain.codex.storageKey
        secureStrings.plainValues[key] = try encode(
            SecureCodexPermissionDocument(
                approvalReviewerRaw: nil,
                bashToolEnabled: nil
            )
        )
        let store = makeStore(secureStrings: secureStrings)

        let permissions = store.codexPermissions()

        XCTAssertEqual(permissions.permissionLevel(), .autoReview)
        XCTAssertEqual(permissions.bashToolEnabled, true)
        XCTAssertNil(store.diagnostic(for: .codex))

        let saved = try decode(SecureCodexPermissionDocument.self, from: secureStrings.plainValues[key])
        XCTAssertEqual(saved.permissionLevel(), .autoReview)
        XCTAssertEqual(saved.bashToolEnabled, true)
    }

    func testNoSecureStoreFallbackUsesProductDefaults() throws {
        let suiteName = "AgentPermissionSecureStoreTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.removePersistentDomain(forName: suiteName)

        XCTAssertEqual(AgentModePermissionPreferences.subagentPermissionPolicy(defaults: defaults), .safeManaged)
        XCTAssertTrue(CodexAgentToolPreferences.bashToolEnabled(defaults: defaults))
        XCTAssertEqual(CodexAgentToolPreferences.permissionLevel(defaults: defaults), .autoReview)
    }

    @AgentSessionActor
    func testProductDefaultsFlowThroughTopLevelSettingsSnapshot() async throws {
        let suiteName = "AgentPermissionSecureStoreTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.removePersistentDomain(forName: suiteName)

        let secureStrings = FakeSecurePlainStringStore()
        let secureStore = makeStore(secureStrings: secureStrings)
        let snapshots = AgentProviderPreferenceSnapshotStore(
            defaults: defaults,
            securePermissions: secureStore,
            codexMCPServerEntries: { [] }
        )

        let binding = snapshots.topLevelSettingsControlsBinding(providerID: .codex)

        XCTAssertEqual(binding.permission.displayName, CodexAgentToolPreferences.PermissionLevel.autoReview.displayName)
        XCTAssertEqual(binding.runtimePermission.codexApprovalReviewer, .autoReview)
        XCTAssertEqual(binding.codexTools?.bashToolEnabled, true)
    }

    func testSuccessfulResetPersistsProductDefaultsAcrossRelaunch() throws {
        let secureStrings = FakeSecurePlainStringStore()
        let key = AgentPermissionSecureDomain.codex.storageKey
        secureStrings.plainValues[key] = try encode(
            SecureCodexPermissionDocument(
                approvalPolicyRaw: CodexAgentToolPreferences.ApprovalPolicy.never.persistedValue,
                sandboxModeRaw: CodexAgentToolPreferences.SandboxMode.dangerFullAccess.persistedValue,
                approvalReviewerRaw: CodexAgentToolPreferences.ApprovalReviewer.user.persistedValue,
                bashToolEnabled: false
            )
        )
        let store = makeStore(secureStrings: secureStrings)

        XCTAssertTrue(store.resetAgentPermissionsToSafeDefaults().succeeded)
        XCTAssertEqual(store.subagentPolicy(), .safeManaged)
        XCTAssertEqual(store.codexPermissions().permissionLevel(), .autoReview)
        XCTAssertEqual(store.codexPermissions().bashToolEnabled, true)

        let saved = try decode(SecureCodexPermissionDocument.self, from: secureStrings.plainValues[key])
        XCTAssertEqual(saved.permissionLevel(), .autoReview)
        XCTAssertEqual(saved.bashToolEnabled, true)

        let restartedStore = makeStore(secureStrings: secureStrings)
        XCTAssertEqual(restartedStore.codexPermissions().permissionLevel(), .autoReview)
        XCTAssertEqual(restartedStore.codexPermissions().bashToolEnabled, true)
    }

    func testMissingPlainDocumentWriteFailureFailsClosed() {
        let secureStrings = FakeSecurePlainStringStore(saveError: KeychainService.KeychainError.invalidData)
        let store = makeStore(secureStrings: secureStrings)

        let permissions = store.codexPermissions()

        XCTAssertEqual(permissions.permissionLevel(), .defaultPermission)
        XCTAssertEqual(permissions.bashToolEnabled, false)
        XCTAssertEqual(store.diagnostic(for: .codex)?.kind, .keychainWriteFailed)
    }

    func testMalformedSubagentPlainDocumentFailsClosed() {
        let secureStrings = FakeSecurePlainStringStore()
        let key = AgentPermissionSecureDomain.subagent.storageKey
        secureStrings.plainValues[key] = "{not-json"
        let store = makeStore(secureStrings: secureStrings)

        XCTAssertEqual(store.subagentPolicy(), .safeManaged)
        XCTAssertTrue(secureStrings.savedPlainValues.isEmpty)
        XCTAssertEqual(store.diagnostic(for: .subagent)?.kind, .decodeFailed)
    }

    func testSubagentReadFailureFailsClosed() {
        let secureStrings = FakeSecurePlainStringStore(plainGetError: KeychainService.KeychainError.interactionNotAllowed)
        let store = makeStore(secureStrings: secureStrings)

        XCTAssertEqual(store.subagentPolicy(), .safeManaged)
        XCTAssertEqual(store.diagnostic(for: .subagent)?.kind, .keychainInteractionNotAllowed)
    }

    func testMalformedCodexPlainDocumentFailsClosed() {
        let secureStrings = FakeSecurePlainStringStore()
        let key = AgentPermissionSecureDomain.codex.storageKey
        secureStrings.plainValues[key] = "{not-json"
        let store = makeStore(secureStrings: secureStrings)

        let permissions = store.codexPermissions()

        XCTAssertEqual(permissions.permissionLevel(), .defaultPermission)
        XCTAssertEqual(permissions.bashToolEnabled, false)
        XCTAssertTrue(secureStrings.savedPlainValues.isEmpty)
        XCTAssertEqual(store.diagnostic(for: .codex)?.kind, .decodeFailed)
    }

    func testMalformedPlainDocumentFailsClosed() {
        let secureStrings = FakeSecurePlainStringStore()
        let key = AgentPermissionSecureDomain.claude.storageKey
        secureStrings.plainValues[key] = "{not-json"
        let store = makeStore(secureStrings: secureStrings)

        let permissions = store.claudePermissions()

        XCTAssertEqual(permissions.permissionLevel(), .requireApproval)
        XCTAssertEqual(permissions.bashToolEnabled, false)
        XCTAssertEqual(permissions.mcpStrictModeEnabled, true)
        XCTAssertTrue(secureStrings.savedPlainValues.isEmpty)
        XCTAssertEqual(store.diagnostic(for: .claude)?.kind, .decodeFailed)
    }

    func testClaudeBashDefaultFollowsProductOnlyWhenNothingIsSaved() throws {
        let key = AgentPermissionSecureDomain.claude.storageKey
        let savedOff = try encode(SecureClaudePermissionDocument(bashToolEnabled: false))
        for (identity, enabledByDefault) in [
            (.repoPromptCE(.release), false), (.minibrainAgent(.release), true)
        ] as [(MCPFilesystemIdentity, Bool)] {
            let empty = FakeSecurePlainStringStore()
            let off = FakeSecurePlainStringStore()
            off.plainValues[key] = savedOff
            let malformed = FakeSecurePlainStringStore()
            malformed.plainValues[key] = "{not-json"
            let unreadable = FakeSecurePlainStringStore(plainGetError: KeychainService.KeychainError.interactionNotAllowed)
            let unwritable = FakeSecurePlainStringStore(saveError: KeychainService.KeychainError.invalidData)

            for (secureStrings, expected) in [
                (empty, enabledByDefault), (off, false), (malformed, false), (unreadable, false), (unwritable, false)
            ] {
                // The second store reads whatever the first one saved.
                for _ in 0 ..< 2 {
                    let permissions = makeStore(secureStrings: secureStrings, identity: identity).claudePermissions()
                    XCTAssertEqual(permissions.bashToolEnabled, expected)
                    XCTAssertEqual(permissions.permissionLevel(), .requireApproval)
                    XCTAssertEqual(permissions.mcpStrictModeEnabled, true)
                }
            }
        }
    }

    func testUnsupportedFuturePlainSchemaFailsClosed() throws {
        let secureStrings = FakeSecurePlainStringStore()
        let key = AgentPermissionSecureDomain.codex.storageKey
        secureStrings.plainValues[key] = try encode(
            SecureCodexPermissionDocument(
                schemaVersion: SecureCodexPermissionDocument.currentSchemaVersion + 1,
                approvalPolicyRaw: CodexAgentToolPreferences.ApprovalPolicy.never.persistedValue,
                sandboxModeRaw: CodexAgentToolPreferences.SandboxMode.dangerFullAccess.persistedValue,
                bashToolEnabled: true
            )
        )
        let store = makeStore(secureStrings: secureStrings)

        let permissions = store.codexPermissions()

        XCTAssertEqual(permissions.permissionLevel(), .defaultPermission)
        XCTAssertEqual(permissions.bashToolEnabled, false)
        XCTAssertEqual(store.diagnostic(for: .codex)?.kind, .unsupportedFutureSchema)
        XCTAssertTrue(secureStrings.savedPlainValues.isEmpty)
    }

    @MainActor
    func testCodexPermissionReadInteractionDeniedFailsClosedAndMarksDiagnosticsDegraded() throws {
        let secureStrings = FakeSecurePlainStringStore(plainGetError: KeychainService.KeychainError.interactionNotAllowed)
        let store = makeStore(secureStrings: secureStrings)

        let permissions = store.codexPermissions()

        XCTAssertEqual(permissions.permissionLevel(), .defaultPermission)
        XCTAssertEqual(permissions.bashToolEnabled, false)
        XCTAssertEqual(secureStrings.plainGetAccessModes, [.nonInteractive(reason: .permissionDecision)])

        let diagnostic = try XCTUnwrap(store.diagnostic(for: .codex))
        XCTAssertEqual(diagnostic.domain, .codex)
        XCTAssertEqual(diagnostic.kind, .keychainInteractionNotAllowed)
        XCTAssertTrue(diagnostic.message.contains("codex"))
        XCTAssertFalse(diagnostic.message.contains(AgentPermissionSecureDomain.codex.storageKey))
        XCTAssertTrue(AgentPermissionStorageDiagnosticsViewModel.isDegrading(kind: diagnostic.kind))

        let viewModel = AgentPermissionStorageDiagnosticsViewModel(
            securePermissions: store,
            notificationCenter: NotificationCenter()
        )
        XCTAssertTrue(viewModel.isSecurePermissionStorageDegraded)
        XCTAssertEqual(viewModel.storageDiagnostics.map(\.kind), [.keychainInteractionNotAllowed])
    }

    func testAccessModesCapturedForPlainReadsWritesAndDeletesOnly() {
        let secureStrings = FakeSecurePlainStringStore()
        let store = makeStore(secureStrings: secureStrings)

        _ = store.codexPermissions()
        XCTAssertEqual(secureStrings.plainGetAccessModes, [.nonInteractive(reason: .permissionDecision)])
        XCTAssertEqual(secureStrings.plainSaveAccessModes, [.nonInteractive(reason: .permissionDecision)])

        XCTAssertTrue(store.updateCodexPermissions { document in
            document.bashToolEnabled = false
        })
        XCTAssertEqual(secureStrings.plainSaveAccessModes.last, .interactive)

        secureStrings.failSaveKeys = Set(AgentPermissionSecureDomain.allCases.map(\.storageKey))
        let resetResult = store.resetAgentPermissionsToSafeDefaults()

        XCTAssertFalse(resetResult.succeeded)
        XCTAssertEqual(Set(resetResult.failedDomains), Set(AgentPermissionSecureDomain.allCases))
        XCTAssertEqual(secureStrings.plainDeleteAccessModes, Array(repeating: .interactive, count: AgentPermissionSecureDomain.allCases.count))
        XCTAssertEqual(store.codexPermissions().permissionLevel(), .defaultPermission)
        XCTAssertEqual(store.codexPermissions().bashToolEnabled, false)
        XCTAssertEqual(store.diagnostic(for: .codex)?.kind, .keychainWriteFailed)

        secureStrings.failSaveKeys.removeAll()
        let restartedStore = makeStore(secureStrings: secureStrings)
        let restartedPermissions = restartedStore.codexPermissions()
        XCTAssertEqual(restartedPermissions.permissionLevel(), .autoReview)
        XCTAssertEqual(restartedPermissions.bashToolEnabled, true)
        XCTAssertNil(restartedStore.diagnostic(for: .codex))
    }

    func testUpdateWriteFailureForcesEffectiveCacheFailClosed() throws {
        let secureStrings = FakeSecurePlainStringStore()
        let key = AgentPermissionSecureDomain.codex.storageKey
        secureStrings.plainValues[key] = try encode(
            SecureCodexPermissionDocument(
                approvalPolicyRaw: CodexAgentToolPreferences.ApprovalPolicy.never.persistedValue,
                sandboxModeRaw: CodexAgentToolPreferences.SandboxMode.dangerFullAccess.persistedValue,
                approvalReviewerRaw: CodexAgentToolPreferences.ApprovalReviewer.user.persistedValue,
                bashToolEnabled: true
            )
        )
        let store = makeStore(secureStrings: secureStrings)
        XCTAssertEqual(store.codexPermissions().permissionLevel(), .fullAccess)
        XCTAssertEqual(store.codexPermissions().bashToolEnabled, true)

        secureStrings.failSaveKeys = [key]
        XCTAssertFalse(store.updateCodexPermissions { document in
            document.approvalPolicyRaw = CodexAgentToolPreferences.ApprovalPolicy.onRequest.persistedValue
        })

        let effective = store.codexPermissions()
        XCTAssertEqual(effective.permissionLevel(), .defaultPermission)
        XCTAssertEqual(effective.bashToolEnabled, false)
        XCTAssertEqual(store.diagnostic(for: .codex)?.kind, .keychainWriteFailed)
    }

    func testAntigravitySecurePreferencesIgnoreLegacyYoloDefaultsAndPostChange() throws {
        let suiteName = "AgentPermissionSecureStoreTests.Antigravity.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(AntigravityAgentToolPreferences.PermissionLevel.yolo.rawValue, forKey: "antigravityACPAgentMode")

        let secureStrings = FakeSecurePlainStringStore()
        let notificationCenter = NotificationCenter()
        let store = makeStore(secureStrings: secureStrings, notificationCenter: notificationCenter)

        XCTAssertEqual(
            AntigravityAgentToolPreferences.permissionLevel(defaults: defaults, secureStore: store),
            .autoEdit,
            "Legacy UserDefaults yolo state must not become trusted secure permission authority."
        )

        let changed = expectation(
            forNotification: .agentPermissionSecureStoreDidChange,
            object: store,
            notificationCenter: notificationCenter
        ) { notification in
            XCTAssertEqual(
                notification.userInfo?[AgentPermissionSecureStoreNotificationKey.domain] as? String,
                AgentPermissionSecureDomain.antigravity.rawValue
            )
            XCTAssertEqual(
                notification.userInfo?[AgentPermissionSecureStoreNotificationKey.writeSucceeded] as? Bool,
                true
            )
            return true
        }

        AntigravityAgentToolPreferences.setPermissionLevel(.yolo, defaults: defaults, secureStore: store)
        wait(for: [changed], timeout: 1)

        XCTAssertEqual(store.antigravityPermissions().permissionLevel(), .yolo)
        let saved = try decode(
            SecureAntigravityPermissionDocument.self,
            from: secureStrings.plainValues[AgentPermissionSecureDomain.antigravity.storageKey]
        )
        XCTAssertEqual(saved.permissionLevel(), .yolo)
    }

    func testMalformedAntigravityDocumentFailsClosed() {
        let secureStrings = FakeSecurePlainStringStore()
        secureStrings.plainValues[AgentPermissionSecureDomain.antigravity.storageKey] = "{not-json"
        let store = makeStore(secureStrings: secureStrings)

        XCTAssertEqual(store.antigravityPermissions().permissionLevel(), .autoEdit)
        XCTAssertEqual(store.diagnostic(for: .antigravity)?.kind, .decodeFailed)
        XCTAssertTrue(secureStrings.savedPlainValues.isEmpty)
    }

    func testResetIncludesDevinAndPersistsNormalSafeDefault() throws {
        let secureStrings = FakeSecurePlainStringStore()
        let store = makeStore(secureStrings: secureStrings)
        XCTAssertTrue(store.setDevinPermissionLevel(.fullApproval))

        let result = store.resetAgentPermissionsToSafeDefaults()

        XCTAssertTrue(result.succeeded)
        XCTAssertTrue(result.succeededDomains.contains(.devin))
        XCTAssertEqual(store.devinPermissions().permissionLevel(), .normal)

        let restartedStore = makeStore(secureStrings: secureStrings)
        XCTAssertEqual(restartedStore.devinPermissions().permissionLevel(), .normal)
        let saved = try decode(
            SecureDevinPermissionDocument.self,
            from: secureStrings.plainValues[AgentPermissionSecureDomain.devin.storageKey]
        )
        XCTAssertEqual(saved.permissionLevel(), .normal)
    }

    func testResetIncludesAntigravityAndPersistsSafeDefault() throws {
        let secureStrings = FakeSecurePlainStringStore()
        let store = makeStore(secureStrings: secureStrings)
        XCTAssertTrue(store.setAntigravityPermissionLevel(.yolo))

        let result = store.resetAgentPermissionsToSafeDefaults()

        XCTAssertTrue(result.succeeded)
        XCTAssertTrue(result.succeededDomains.contains(.antigravity))
        XCTAssertEqual(store.antigravityPermissions().permissionLevel(), .autoEdit)

        let restartedStore = makeStore(secureStrings: secureStrings)
        XCTAssertEqual(restartedStore.antigravityPermissions().permissionLevel(), .autoEdit)
        let saved = try decode(
            SecureAntigravityPermissionDocument.self,
            from: secureStrings.plainValues[AgentPermissionSecureDomain.antigravity.storageKey]
        )
        XCTAssertEqual(saved.permissionLevel(), .autoEdit)
    }

    @AgentSessionActor
    func testComposerPermissionRefreshDoesNotWaitForBlockedClaudeRead() async throws {
        let secureStrings = FakeSecurePlainStringStore()
        secureStrings.plainValues[AgentPermissionSecureDomain.claude.storageKey] = try encode(
            SecureClaudePermissionDocument(permissionModeRaw: ClaudeAgentToolPreferences.PermissionLevel.fullAccess.permissionMode)
        )
        secureStrings.plainValues[AgentPermissionSecureDomain.grokBuild.storageKey] = try encode(
            SecureGrokBuildPermissionDocument(permissionLevelRaw: GrokBuildAgentToolPreferences.PermissionLevel.fullAccess.rawValue)
        )
        let entered = expectation(description: "Claude secure read entered")
        let unblock = DispatchSemaphore(value: 0)
        defer { unblock.signal() }
        secureStrings.beforePlainRead = { account in
            guard account == .agentPermissionClaudeDocument else { return }
            XCTAssertFalse(Thread.isMainThread)
            entered.fulfill()
            XCTAssertEqual(unblock.wait(timeout: .now() + 5), .success)
        }
        let store = makeStore(secureStrings: secureStrings)
        let bindings = try AgentModeProviderBindingService(preferences: AgentProviderPreferenceSnapshotStore(
            defaults: XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)),
            securePermissions: store,
            codexMCPServerEntries: { [] }
        ))
        func controls(_ provider: AgentProviderKind) -> AgentProviderControlsBinding {
            bindings.controlsBinding(
                selectedAgent: provider,
                permissionProfile: .userConfigured,
                isSubagent: false,
                externallyManagedReason: nil
            )
        }

        XCTAssertEqual(controls(.claudeCode).claudeTools?.bashToolEnabled, false)
        await fulfillment(of: [entered], timeout: 3)
        XCTAssertEqual(controls(.claudeCode).claudeTools?.mcpStrictModeEnabled, true)
        XCTAssertNotNil(controls(.claudeCode).permission.externallyManagedReason)
        XCTAssertFalse(controls(.grokBuild).runtimePermission.autoApproveAllACPToolPermissions)
        XCTAssertNotNil(controls(.grokBuild).permission.externallyManagedReason)
        unblock.signal()

        // A write queued after hydration must be what a later presentation refresh sees.
        let didRevoke = await store.readOffMain {
            $0.setClaudePermissionLevel(.requireApproval)
        }
        XCTAssertTrue(didRevoke)
        XCTAssertNil(controls(.claudeCode).permission.externallyManagedReason)
        XCTAssertEqual(controls(.claudeCode).runtimePermission.claudePermissionMode, ClaudeAgentToolPreferences.PermissionLevel.requireApproval.permissionMode)
        XCTAssertTrue(controls(.grokBuild).runtimePermission.autoApproveAllACPToolPermissions)
        XCTAssertEqual(secureStrings.plainGetAccessModes, Array(repeating: .nonInteractive(reason: .permissionDecision), count: 2))

        secureStrings.beforePlainRead = nil
        store.clearCachedDocuments()
        XCTAssertNotNil(controls(.claudeCode).permission.externallyManagedReason)
        let reloaded = await store.readOffMain { $0.claudePermissions().permissionLevel().rawValue }
        XCTAssertEqual(reloaded, ClaudeAgentToolPreferences.PermissionLevel.requireApproval.rawValue)
    }

    @MainActor
    func testProviderPermissionSummariesReadSecureStoreOffMainThread() async throws {
        let secureStrings = FakeSecurePlainStringStore()
        secureStrings.plainValues[AgentPermissionSecureDomain.claude.storageKey] = try encode(
            SecureClaudePermissionDocument(permissionModeRaw: ClaudeAgentToolPreferences.PermissionLevel.fullAccess.permissionMode)
        )
        secureStrings.beforePlainRead = { _ in XCTAssertFalse(Thread.isMainThread) }
        let viewModel = try makeProviderSettings(store: makeStore(secureStrings: secureStrings))

        XCTAssertNil(viewModel.cachedSummaries(availability: .none))
        XCTAssertTrue(secureStrings.plainGetAccessModes.isEmpty)

        await viewModel.refreshSummaries(availability: .none)

        XCTAssertEqual(viewModel.cachedSummaries(availability: .none)?.map(\.providerID), AgentProviderBindingID.allCases)
        XCTAssertEqual(secureStrings.plainGetAccessModes.count, AgentProviderBindingID.allCases.count)
        XCTAssertEqual(
            viewModel.cachedSummaries(availability: .none)?.first { $0.providerID == .claude }?.warnings,
            ["Permission mode is Full Access — tools run without approval."]
        )
    }

    @MainActor
    func testSupersededProviderSummaryRefreshNeverReplacesNewestAvailability() async throws {
        let secureStrings = FakeSecurePlainStringStore()
        let store = makeStore(secureStrings: secureStrings)
        let viewModel = try makeProviderSettings(store: store)
        func codexIsAvailable() -> Bool? {
            viewModel.cachedSummaries(availability: .none)?.first { $0.providerID == .codex }?.isAvailable
        }
        await viewModel.refreshSummaries(availability: .none)
        XCTAssertEqual(codexIsAvailable(), false)

        let entered = expectation(description: "Superseded secure read entered")
        let unblock = DispatchSemaphore(value: 0)
        defer { unblock.signal() }
        secureStrings.beforePlainRead = { account in
            guard account == .agentPermissionCodexDocument else { return }
            entered.fulfill()
            XCTAssertEqual(unblock.wait(timeout: .now() + 5), .success)
        }
        store.clearCachedDocuments()
        let superseded = Task {
            await viewModel.refreshSummaries(availability: .init(codexAvailable: true))
            return codexIsAvailable()
        }
        await fulfillment(of: [entered], timeout: 3)

        // Availability returns to its original value while the other load is still blocked.
        // This main-actor task cannot run until the newest refresh has been requested.
        Task { unblock.signal() }
        await viewModel.refreshSummaries(availability: .none)

        let publishedBySuperseded = await superseded.value
        XCTAssertEqual(publishedBySuperseded, false)
        XCTAssertEqual(codexIsAvailable(), false)
    }

    @MainActor
    func testProviderSummariesHideDisconnectedControlsAndInvalidatedPermissionsBeforeReload() async throws {
        let viewModel = try makeProviderSettings(store: makeStore(secureStrings: FakeSecurePlainStringStore()))
        let connected = AgentModelCatalog.AvailabilityContext(codexAvailable: true)
        await viewModel.refreshSummaries(availability: connected)
        let loaded = try XCTUnwrap(viewModel.cachedSummaries(availability: connected))
        XCTAssertEqual(loaded.first { $0.providerID == .codex }?.isAvailable, true)
        XCTAssertNil(viewModel.cachedSummaries(availability: .none))

        viewModel.setPermissionLevel(.claude(.fullAccess))
        XCTAssertNil(viewModel.cachedSummaries(availability: connected))
        await viewModel.refreshSummaries(availability: .none)
        let current = try XCTUnwrap(viewModel.cachedSummaries(availability: .none))
        XCTAssertEqual(current.first { $0.providerID == .codex }?.isAvailable, false)
        XCTAssertEqual(current.first { $0.providerID == .claude }?.warnings, ["Permission mode is Full Access — tools run without approval."])
    }

    @MainActor
    func testCancelledProviderSummaryReadCannotPublishAfterLeavingSettings() async throws {
        let secureStrings = FakeSecurePlainStringStore()
        let viewModel = try makeProviderSettings(store: makeStore(secureStrings: secureStrings))
        let entered = expectation(description: "Permission read entered")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        secureStrings.beforePlainRead = { account in
            guard account == .agentPermissionCodexDocument else { return }
            entered.fulfill()
            XCTAssertEqual(release.wait(timeout: .now() + 5), .success)
        }
        let load = Task { await viewModel.refreshSummaries(availability: .none) }
        await fulfillment(of: [entered], timeout: 3)
        load.cancel()
        release.signal()
        await load.value
        XCTAssertNil(viewModel.cachedSummaries(availability: .none))

        await viewModel.refreshSummaries(availability: .none)
        XCTAssertNotNil(viewModel.cachedSummaries(availability: .none))
    }

    @MainActor
    func testProviderSummaryRefreshPicksUpDefaultsChangedWithoutRevisionBump() async throws {
        let viewModel = try makeProviderSettings(store: makeStore(secureStrings: FakeSecurePlainStringStore()))
        func codexSearch() -> String? {
            viewModel.cachedSummaries(availability: .none)?.first { $0.providerID == .codex }?.search
        }
        await viewModel.refreshSummaries(availability: .none)
        XCTAssertEqual(codexSearch(), "Web search allowed")
        let key = viewModel.summariesKey(availability: .none)

        // The composer edits this preference without notifying the settings view model.
        CodexAgentToolPreferences.setSearchToolEnabled(false, defaults: viewModel.defaults)
        XCTAssertEqual(viewModel.summariesKey(availability: .none), key)
        await viewModel.refreshSummaries(availability: .none)

        XCTAssertEqual(codexSearch(), "Web search disabled")
    }

    @MainActor
    func testCodexStartupConfigAwaitsAuthoritativeReadAndFailsClosedOnDenial() async {
        let secureStrings = FakeSecurePlainStringStore(plainGetError: KeychainService.KeychainError.interactionNotAllowed)
        let entered = expectation(description: "Codex secure read entered")
        let unblock = DispatchSemaphore(value: 0)
        defer { unblock.signal() }
        secureStrings.beforePlainRead = { account in
            XCTAssertEqual(account, .agentPermissionCodexDocument)
            XCTAssertFalse(Thread.isMainThread)
            entered.fulfill()
            XCTAssertEqual(unblock.wait(timeout: .now() + 5), .success)
        }
        let store = makeStore(secureStrings: secureStrings)
        let options = CodexNativeSessionController.Options.agentModeDefault(
            mcpServerEntriesProvider: { [] },
            permissionReader: .init(secureStore: store)
        )
        let configTask = Task {
            let config = await options.configOverridesProvider()
            return config["features.shell_tool"] as? Bool
        }
        await fulfillment(of: [entered], timeout: 3)
        XCTAssertNil(store.presentationDocuments(for: .codex).codex)
        unblock.signal()

        let shellEnabled = await configTask.value
        XCTAssertEqual(shellEnabled, false)
        XCTAssertEqual(secureStrings.plainGetAccessModes, [.nonInteractive(reason: .permissionDecision)])
        XCTAssertEqual(store.diagnostic(for: .codex)?.kind, .keychainInteractionNotAllowed)
    }

    #if DEBUG
        func testPreparedCodexTurnUsesCurrentOrRestrictivePermissionsWithoutReloading() async throws {
            let secureStrings = try FakeSecurePlainStringStore(
                plainPayload: encode(SecureCodexPermissionDocument(
                    sandboxModeRaw: CodexAgentToolPreferences.SandboxMode.workspaceWrite.persistedValue
                ))
            )
            let store = makeStore(secureStrings: secureStrings)
            let options = CodexNativeSessionController.Options.agentModeDefault(
                permissionReader: .init(secureStore: store),
                readsUserConfiguredRequestPermissions: true
            )
            let controller = CodexNativeSessionController(
                client: CodexAppServerClient(), runID: UUID(), tabID: UUID(), windowID: 1,
                workspacePaths: .uniform(nil), options: options,
                requestExecutor: { method, params, _ in
                    XCTAssertEqual(method, "turn/start")
                    let policy = params?["sandboxPolicy"] as? [String: Any]
                    XCTAssertEqual(policy?["type"] as? String, "readOnly")
                    return ["turn": ["id": "submission"]]
                }
            )
            controller.test_installThreadState(threadID: "thread")
            await controller.prepareUserTurnPermissions()
            XCTAssertTrue(store.setCodexPermissionLevel(.readOnly))
            secureStrings.beforePlainRead = { _ in XCTFail("Prepared send must not read the Keychain again") }

            for invalidateCache in [false, true] {
                if invalidateCache { store.clearCachedDocuments() }
                let result = try await controller.startUserTurnWithPreparedPermissions(
                    text: "request", attachments: [], model: nil, reasoningEffort: nil, serviceTier: nil
                )
                XCTAssertEqual(result.provisionalSubmissionID, "submission")
            }
            XCTAssertEqual(secureStrings.plainGetAccessModes, [.nonInteractive(reason: .permissionDecision)])
        }

        func testCodexThreadStartupUsesAuthoritativePermissionsAfterBlockedRead() async throws {
            let secureStrings = try FakeSecurePlainStringStore(
                plainPayload: encode(SecureCodexPermissionDocument(
                    sandboxModeRaw: CodexAgentToolPreferences.SandboxMode.readOnly.persistedValue
                ))
            )
            let entered = expectation(description: "Codex thread permission read entered")
            let unblock = DispatchSemaphore(value: 0)
            defer { unblock.signal() }
            secureStrings.beforePlainRead = { _ in
                XCTAssertFalse(Thread.isMainThread)
                entered.fulfill()
                XCTAssertEqual(unblock.wait(timeout: .now() + 5), .success)
            }
            let store = makeStore(secureStrings: secureStrings)
            let options = CodexNativeSessionController.Options.agentModeDefault(
                permissionReader: .init(secureStore: store),
                readsUserConfiguredRequestPermissions: true
            )
            let controller = CodexNativeSessionController(
                client: CodexAppServerClient(), runID: UUID(), tabID: UUID(), windowID: 1,
                workspacePaths: .uniform(nil), options: options,
                requestExecutor: { method, params, _ in
                    XCTAssertEqual(method, "thread/start")
                    XCTAssertEqual(params?["sandbox"] as? String, CodexAgentToolPreferences.SandboxMode.readOnly.appServerRequestValue(style: .configStyle))
                    return [:]
                }
            )
            let start = Task { _ = try await controller.test_startThreadBinding() }
            await fulfillment(of: [entered], timeout: 3)
            unblock.signal()
            try await start.value
            XCTAssertEqual(secureStrings.plainGetAccessModes, [.nonInteractive(reason: .permissionDecision)])
        }
    #endif

    @MainActor
    func testDirectPermissionSummaryMatchesAgentPermissionsAndAvoidsMCPConfigDiskRead() throws {
        let suiteName = "AgentPermissionSecureStoreTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.removePersistentDomain(forName: suiteName)

        let mcpConfigReads = OSAllocatedUnfairLock(initialState: 0)
        let secureStrings = FakeSecurePlainStringStore()
        let secureStore = makeStore(secureStrings: secureStrings)
        let snapshots = AgentProviderPreferenceSnapshotStore(
            defaults: defaults,
            securePermissions: secureStore,
            codexMCPServerEntries: {
                mcpConfigReads.withLock { $0 += 1 }
                return []
            }
        )
        let vm = AgentProviderPermissionsSettingsViewModel(
            defaults: defaults,
            bindingService: AgentModeProviderBindingService(preferences: snapshots),
            securePermissions: secureStore
        )

        // Reading one-line CLI Providers summaries must not hit Codex MCP config on disk.
        for providerID in AgentProviderBindingID.allCases {
            let summary = vm.directPermissionSummary(for: providerID)
            let expectedLabel = (providerID == .codex || providerID == .claude)
                ? "Permissions & Runtime"
                : "Permissions"
            XCTAssertEqual(summary.label, expectedLabel)
        }
        XCTAssertEqual(mcpConfigReads.withLock { $0 }, 0)

        // Parity with Agent Permissions controlsBinding across all 7 providers.
        for providerID in AgentProviderBindingID.allCases {
            let summary = vm.directPermissionSummary(for: providerID)
            let binding = try XCTUnwrap(vm.controlsBinding(for: providerID))
            XCTAssertEqual(summary.levelTitle, binding.permission.displayName)
            XCTAssertEqual(summary.isWarning, binding.permission.isWarning)
            XCTAssertEqual(summary.text, "\(summary.label): \(binding.permission.displayName)")
        }

        // Mutations update summary level, warning state, and work even without a bindingService.
        vm.setPermissionLevel(.codex(.fullAccess))
        vm.setPermissionLevel(.claude(.fullAccess))
        vm.setPermissionLevel(.devin(.fullApproval))

        let fallbackVM = AgentProviderPermissionsSettingsViewModel(
            defaults: defaults,
            bindingService: nil,
            securePermissions: secureStore
        )
        for target in [vm, fallbackVM] {
            let codex = target.directPermissionSummary(for: .codex)
            XCTAssertEqual(codex.text, "Permissions & Runtime: \(CodexAgentToolPreferences.PermissionLevel.fullAccess.displayName)")
            XCTAssertTrue(codex.isWarning)

            let claude = target.directPermissionSummary(for: .claude)
            XCTAssertEqual(claude.text, "Permissions & Runtime: \(ClaudeAgentToolPreferences.PermissionLevel.fullAccess.displayName)")
            XCTAssertTrue(claude.isWarning)

            let devin = target.directPermissionSummary(for: .devin)
            XCTAssertEqual(devin.text, "Permissions: \(DevinAgentToolPreferences.PermissionLevel.fullApproval.displayName)")
            XCTAssertTrue(devin.isWarning)
        }
    }

    private func makeStore(
        secureStrings: FakeSecurePlainStringStore,
        identity: MCPFilesystemIdentity = .current,
        notificationCenter: NotificationCenter = NotificationCenter()
    ) -> AgentPermissionSecureStore {
        AgentPermissionSecureStore(
            secureStrings: secureStrings,
            identity: identity,
            notificationCenter: notificationCenter,
            now: { Date(timeIntervalSince1970: 1234) }
        )
    }

    @MainActor
    private func makeProviderSettings(store: AgentPermissionSecureStore) throws -> AgentProviderPermissionsSettingsViewModel {
        let suiteName = "AgentPermissionSecureStoreTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        addTeardownBlock { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        return AgentProviderPermissionsSettingsViewModel(
            defaults: defaults,
            securePermissions: store,
            notificationCenter: NotificationCenter()
        )
    }

    private func encode(_ document: some Encodable) throws -> String {
        let data = try encoder.encode(document)
        return try XCTUnwrap(String(data: data, encoding: .utf8))
    }

    private func decode<Document: Decodable>(_ type: Document.Type, from payload: String?) throws -> Document {
        let payload = try XCTUnwrap(payload)
        return try decoder.decode(Document.self, from: Data(payload.utf8))
    }
}

@MainActor
final class AgentFullAccessReviewTests: XCTestCase {
    private typealias Choice = OverseerGlobalAutoApprove.Choice
    private typealias Availability = AgentModelCatalog.AvailabilityContext
    private let all = Availability(cursorAvailable: true, grokBuildAvailable: true, antigravityAvailable: true, devinAvailable: true)
    private let storage = FakeSecurePlainStringStore()
    private let center = NotificationCenter()
    private let choice = OSAllocatedUnfairLock(initialState: Choice(stored: nil, enabled: false))
    private lazy var store = AgentPermissionSecureStore(secureStrings: storage, notificationCenter: center)
    private let connection = AgentsMapConnection(recordURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    private lazy var review = AgentFullAccessReview(
        store: store, connection: connection, choice: { [choice] in choice.withLock { $0 } },
        write: { [choice] value in choice.withLock { $0 = Choice(stored: value, enabled: value ?? false) } }
    )

    func testMapChoiceRejectsNonBooleanDefaultsAndRoundTripsRemoval() {
        let key = "test.map.cu.\(UUID())"
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let preference = AppDomainRuntimeComposition.mapComputerUsePreference(key: key)
        UserDefaults.standard.set("true", forKey: key)
        XCTAssertNil(preference.read())
        UserDefaults.standard.set(1, forKey: key)
        XCTAssertNil(preference.read())
        preference.write(true)
        XCTAssertEqual(AppDomainRuntimeComposition.mapComputerUsePreference(key: key).read(), true)
        preference.write(false)
        XCTAssertEqual(preference.read(), false)
        preference.write(nil)
        XCTAssertNil(UserDefaults.standard.object(forKey: key))
    }

    func testComputerUseOnlyReviewExclusionAndUndoPreserveExactChoice() async throws {
        let original = try await preview(all)
        let other = Set(original.rows.map(\.name)).union(["Overseer"])
        XCTAssertNil(original.computerUse.stored)
        await review.apply(original, excluding: other.union([AgentFullAccessReview.mapName]), availability: { [all] in all })
        XCTAssertEqual(connection.computerUseChoice, original.computerUse)
        XCTAssertFalse(review.canUndo)
        await review.apply(original, excluding: other, availability: { [all] in all })
        XCTAssertTrue(connection.computerUseChoice.allowed)
        XCTAssertTrue(storage.plainValues.isEmpty)
        XCTAssertNil(choice.withLock { $0.stored })
        XCTAssertTrue(review.canUndo)
        await review.undo()
        XCTAssertNil(connection.computerUseChoice.stored)
        try await connection.setComputerUseAllowed(false, ifUnchanged: connection.computerUseChoice)
        let explicit = try await preview(all)
        await review.apply(explicit, excluding: other, availability: { [all] in all })
        XCTAssertTrue(connection.computerUseChoice.allowed)
        await review.undo()
        XCTAssertEqual(connection.computerUseChoice.stored, false)
    }

    func testComputerUseEditRejectsStalePreviewAndUndoSkipsANewerGrant() async throws {
        let stale = try await preview(all)
        try await connection.setComputerUseAllowed(false, ifUnchanged: stale.computerUse)
        await review.apply(stale, excluding: [], availability: { [all] in all })
        XCTAssertTrue(storage.plainValues.isEmpty)
        XCTAssertFalse(review.canUndo)
        let plan = try await preview(all)
        await review.apply(plan, excluding: [], availability: { [all] in all })
        XCTAssertTrue(connection.computerUseChoice.allowed)
        let off = try await connection.setComputerUseAllowed(false, ifUnchanged: connection.computerUseChoice)
        let renewed = try await connection.setComputerUseAllowed(true, ifUnchanged: off)
        await review.undo()
        XCTAssertEqual(connection.computerUseChoice, renewed)
        XCTAssertTrue(review.message?.contains(AgentFullAccessReview.mapName) == true)
        XCTAssertFalse(review.canUndo)
    }

    func testEntryActionTitleReflectsCurrentFullAccessState() {
        XCTAssertEqual(AgentFullAccessReviewButton.entryActionTitle(fullAccessEnabled: false), "Enable Full Access…")
        XCTAssertEqual(AgentFullAccessReviewButton.entryActionTitle(fullAccessEnabled: true), "Review Full Access…")
    }

    private func preview(_ availability: Availability) async throws -> AgentFullAccessReview.Preview {
        let result = await review.preview(availability)
        return try XCTUnwrap(result)
    }

    func testMissingPermissionsUndoMatchesColdRestartWithoutInitializingRecords() async throws {
        func levels(_ store: AgentPermissionSecureStore) -> [AgentProviderPermissionLevelID] {
            [
                .codex(store.codexPermissions().permissionLevel()), .claude(store.claudePermissions().permissionLevel()),
                .openCode(store.openCodePermissions().permissionLevel()), .cursor(store.cursorPermissions().permissionLevel()),
                .grokBuild(store.grokBuildPermissions().permissionLevel()), .antigravity(store.antigravityPermissions().permissionLevel()),
                .devin(store.devinPermissions().permissionLevel())
            ]
        }

        let plan = try await preview(all)
        let devin = try XCTUnwrap(plan.rows.first { $0.name == "Devin CLI" })
        XCTAssertEqual(devin.previous, "Provider Default (default)")
        XCTAssertTrue(storage.plainValues.isEmpty)
        XCTAssertTrue(storage.plainSaveAccessModes.isEmpty)
        XCTAssertTrue(storage.plainDeleteAccessModes.isEmpty)
        XCTAssertNil(choice.withLock { $0.stored })

        await review.apply(plan, excluding: [], availability: { [all] in all })
        XCTAssertEqual(store.devinPermissions().permissionLevel(), .fullApproval)
        await review.undo()
        let warm = levels(store)
        let policy = store.subagentPolicy()
        XCTAssertEqual(store.devinPermissions().permissionLevel(), .providerDefault)
        XCTAssertTrue(storage.plainValues.isEmpty, "Undo and warm reads must leave absent records absent")

        let restarted = AgentPermissionSecureStore(secureStrings: storage, notificationCenter: NotificationCenter())
        XCTAssertEqual(levels(restarted), warm)
        XCTAssertEqual(restarted.subagentPolicy(), policy)
    }

    func testPreviewHasNoWritesAndRoundTripsPreviousChoicesIncludingUnrelatedFields() async throws {
        store.updateCodexPermissions {
            $0.setLevel(.readOnly)
            $0.bashToolEnabled = false
            $0.mcpServerTogglesByNormalizedName = ["local": false]
        }
        store.updateClaudePermissions {
            $0.bashToolEnabled = false
            $0.mcpStrictModeEnabled = false
        }
        store.updateSubagentPermissions {
            $0.globalPolicyRaw = AgentSubagentPermissionPolicy.custom.rawValue
            $0.providerPermissionLevelsRawByProviderID = ["codex": "readOnly"]
        }
        let original = storage.plainValues
        let plan = try await preview(all)
        XCTAssertEqual(plan.rows.count, 8)
        XCTAssertEqual(plan.rows.first { $0.name == "Google Antigravity" }?.proposed, "YOLO")
        XCTAssertEqual(plan.rows.first { $0.name == "Devin CLI" }?.proposed, "Full Approval")
        XCTAssertEqual(storage.plainValues, original)
        XCTAssertFalse(review.canUndo)
        XCTAssertNil(choice.withLock { $0.stored })

        await review.apply(plan, excluding: [], availability: { [all] in all })
        XCTAssertEqual(store.codexPermissions().permissionLevel(), .fullAccess)
        XCTAssertEqual(store.codexPermissions().bashToolEnabled, false)
        XCTAssertEqual(store.codexPermissions().mcpServerTogglesByNormalizedName, ["local": false])
        XCTAssertEqual(store.claudePermissions().permissionLevel(), .fullAccess)
        XCTAssertEqual(store.claudePermissions().bashToolEnabled, false)
        XCTAssertEqual(store.claudePermissions().mcpStrictModeEnabled, false)
        XCTAssertEqual(store.antigravityPermissions().permissionLevel(), .yolo)
        XCTAssertEqual(store.devinPermissions().permissionLevel(), .fullApproval)
        XCTAssertEqual(store.grokBuildPermissions().permissionLevel(), .fullAccess)
        XCTAssertEqual(store.openCodePermissions().permissionLevel(), .fullAccess)
        XCTAssertEqual(store.cursorPermissions().permissionLevel(), .fullAccess)
        XCTAssertEqual(store.subagentPolicy(), .inheritProviderSettings)
        XCTAssertEqual(store.subagentPermissions().providerPermissionLevelsRawByProviderID, ["codex": "readOnly"])
        XCTAssertTrue(choice.withLock { $0.enabled })
        await review.undo()
        XCTAssertEqual(storage.plainValues, original)
        XCTAssertEqual(store.codexPermissions().permissionLevel(), .readOnly)
        XCTAssertNil(choice.withLock { $0.stored })
        XCTAssertFalse(review.canUndo)
    }

    func testDisconnectedProvidersStayUntouchedAndExplicitOptOutRoundTrips() async throws {
        let available = Availability(claudeCodeAvailable: false, openCodeAvailable: false)
        choice.withLock { $0 = Choice(stored: false, enabled: false) }
        let plan = try await preview(available)
        XCTAssertEqual(plan.rows.map(\.name), ["Codex CLI", "Subagents"])
        await review.apply(plan, excluding: [], availability: { available })
        XCTAssertEqual(choice.withLock { $0.stored }, true)
        XCTAssertEqual(Set(storage.plainValues.keys), [AgentPermissionSecureDomain.codex.storageKey, AgentPermissionSecureDomain.subagent.storageKey])
        await review.undo()
        XCTAssertEqual(choice.withLock { $0.stored }, false)
        XCTAssertTrue(storage.plainValues.isEmpty)
    }

    func testStaleProviderAvailabilityAndSameEffectiveButExplicitOverseerVetoEntireApply() async throws {
        let plan = try await preview(all)
        await review.apply(plan, excluding: [], availability: { .none })
        XCTAssertTrue(storage.plainSaveAccessModes.isEmpty)
        choice.withLock { $0 = Choice(stored: false, enabled: false) }
        await review.apply(plan, excluding: [], availability: { [all] in all })
        XCTAssertTrue(storage.plainSaveAccessModes.isEmpty)
        let next = try await preview(all)
        store.setDevinPermissionLevel(.smart)
        let updated = storage.plainValues
        await review.apply(next, excluding: [], availability: { [all] in all })
        XCTAssertEqual(storage.plainValues, updated)
        XCTAssertFalse(choice.withLock { $0.enabled })
        XCTAssertFalse(review.canUndo)
    }

    func testUndoSkipsLaterEditsAndOnlyRestoresSuccessfulChanges() async throws {
        let plan = try await preview(all)
        await review.apply(plan, excluding: ["Devin CLI", "Subagents"], availability: { [all] in all })
        XCTAssertNil(storage.plainValues[AgentPermissionSecureDomain.devin.storageKey])
        XCTAssertNil(storage.plainValues[AgentPermissionSecureDomain.subagent.storageKey])
        store.setCodexPermissionLevel(.readOnly)
        review.setOverseer(false)
        await review.undo()
        XCTAssertEqual(Set(storage.plainValues.keys), [AgentPermissionSecureDomain.codex.storageKey])
        XCTAssertEqual(store.codexPermissions().permissionLevel(), .readOnly)
        XCTAssertEqual(choice.withLock { $0.stored }, false)
        XCTAssertTrue(review.message?.contains("Codex CLI") == true)
    }

    func testPartialFailureStopsBeforeSubagentsAndOverseerAndLeavesUndoForSuccessfulRows() async throws {
        storage.failSaveKeys = [AgentPermissionSecureDomain.claude.storageKey]
        let plan = try await preview(all)
        await review.apply(plan, excluding: [], availability: { [all] in all })
        XCTAssertEqual(Set(storage.plainValues.keys), [AgentPermissionSecureDomain.codex.storageKey])
        XCTAssertFalse(choice.withLock { $0.enabled })
        XCTAssertTrue(review.message?.contains("Claude Code") == true)
        XCTAssertNil(connection.computerUseChoice.stored)
        XCTAssertTrue(review.canUndo)
        await review.undo()
        XCTAssertTrue(storage.plainValues.isEmpty)
    }

    func testUnsupportedDocumentsAreNeverRewrittenByReview() async throws {
        for field in ["futureFlag", "schemaVersion"] {
            var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(SecureCodexPermissionDocument())) as? [String: Any])
            json[field] = 999
            storage.plainValues[AgentPermissionSecureDomain.codex.storageKey] = try String(decoding: JSONSerialization.data(withJSONObject: json), as: UTF8.self)
            let result = await review.preview(all)
            XCTAssertNil(result)
            XCTAssertTrue(storage.plainSaveAccessModes.isEmpty)
        }
    }

    func testOneBatchRefreshPerWindowNoLiveControllerUpdatesOrPerChatStorageWork() async throws {
        let windows = OSAllocatedUnfairLock(initialState: 0)
        let hotChanges = OSAllocatedUnfairLock(initialState: 0)
        let tokens = (0 ..< 35).map { _ in
            center.addObserver(forName: .agentPermissionSecureStoreDidChange, object: nil, queue: nil) { note in
                windows.withLock { $0 += 1 }
                if note.userInfo?[AgentPermissionSecureStoreNotificationKey.domain] != nil {
                    hotChanges.withLock { $0 += 1 }
                }
            }
        }
        defer { for token in tokens {
            center.removeObserver(token)
        } }
        let plan = try await preview(all)
        XCTAssertEqual(storage.plainGetAccessModes.count, 8)
        XCTAssertTrue(storage.savedPlainValues.isEmpty)
        await review.apply(plan, excluding: [], availability: { [all] in all })
        for _ in 0 ..< 300 {
            XCTAssertEqual(store.presentationDocuments(for: .codex).codex?.permissionLevel(), .fullAccess)
            XCTAssertEqual(store.subagentPolicy(), .inheritProviderSettings)
        }
        XCTAssertEqual(storage.plainGetAccessModes.count, 16)
        XCTAssertEqual(storage.savedPlainValues.count, 8)
        XCTAssertEqual(windows.withLock { $0 }, 35)
        await review.undo()
        XCTAssertEqual(store.subagentPolicy(), .safeManaged)
        XCTAssertTrue(storage.plainValues.isEmpty)
        XCTAssertEqual(storage.plainGetAccessModes.count, 24)
        XCTAssertEqual(storage.plainDeleteAccessModes.count, 8)
        XCTAssertEqual(windows.withLock { $0 }, 70)
        XCTAssertEqual(hotChanges.withLock { $0 }, 0)
    }
}
