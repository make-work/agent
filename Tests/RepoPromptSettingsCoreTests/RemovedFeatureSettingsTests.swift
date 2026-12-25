import Foundation
@testable import RepoPromptSettingsCore
import XCTest

/// Model routing, automatic effort and workflow, usage limits, message rewriting and setup recommendations are gone.
/// What people saved for them must outlive every later edit.
@MainActor
final class RemovedFeatureSettingsTests: XCTestCase {
    func testSavedValuesAndSchemaVersionSurviveEditsInTheSameRecords() throws {
        let workspaceID = UUID()
        let (store, file) = try makeStore(savedDocument(workspaceID: workspaceID)) { root in
            // A field written by a newer build inside a removed group.
            var scalars = try XCTUnwrap(root["scalarPreferences"] as? [String: Any])
            var router = try XCTUnwrap(scalars["modelRouter"] as? [String: Any])
            router["futurePolicy"] = ["mode": "strict"]
            scalars["modelRouter"] = router
            root["scalarPreferences"] = scalars
        }
        let before = try removedValues(in: file, workspaceID: workspaceID)
        XCTAssertEqual(before["schemaVersion"] as? Int, GlobalSettingsDocument.workspaceRepromptActivationSchemaVersion)
        XCTAssertEqual(before.count, 30, "Every removed value must be on disk before the first edit: \(before.keys)")

        let router = try XCTUnwrap(before["scalars.modelRouter"] as? [String: Any])
        XCTAssertEqual((router["futurePolicy"] as? [String: Any])?["mode"] as? String, "strict")

        let edits: [(String, @MainActor (GlobalSettingsStore) -> Void)] = [
            ("global Oracle model", { $0.setPlanningModelRaw("edited-global-oracle") }),
            ("workspace Oracle model", { store in
                var profile = store.workspaceAgentModelsProfile(for: workspaceID) ?? .init()
                profile.planningModelRaw = "edited-workspace-oracle"
                store.setWorkspaceAgentModelsProfile(workspaceID: workspaceID, profile: profile)
            }),
            ("chat preference", { store in
                var chat = store.chatSettings(for: workspaceID)
                chat.proFileEdits = true
                store.updateChatSettings(chat)
            }),
            ("agent mode preference", { $0.setAutomaticWakesPaused(true) }),
            ("toolbar preference", { $0.setOptionalToolbarButton(.interview, shown: false) })
        ]
        for (name, edit) in edits {
            edit(store)
            XCTAssertEqual(try removedValues(in: file, workspaceID: workspaceID) as NSDictionary, before as NSDictionary, name)
        }

        let saved = try file.load()
        XCTAssertEqual(saved.scalarPreferences?.modelSelection?.planningModel, "edited-global-oracle")
        XCTAssertEqual(saved.agentModelsSettings[workspaceID]?.profile?.planningModelRaw, "edited-workspace-oracle")
        XCTAssertEqual(saved.scalarPreferences?.agentMode?.automaticWakesPaused, true)
        XCTAssertEqual(saved.scalarPreferences?.ui?.showInterviewButton, false)

        // A second launch reads the same document and must keep the values too.
        let relaunched = GlobalSettingsStore(fileStore: GlobalSettingsFileStore(fileURL: file.fileURL))
        relaunched.setPlanningModelRaw("edited-after-relaunch")
        XCTAssertEqual(try removedValues(in: file, workspaceID: workspaceID) as NSDictionary, before as NSDictionary)
    }

    func testUnrecognizedSelectionsStayExactlyAsSaved() throws {
        for raw in ["", "  ", "future-service", " Future-Service "] {
            let (store, file) = try makeStore(GlobalSettingsDocument(scalarPreferences: .init(
                agentMode: .init(autoEffortBackendRawValue: raw),
                modelRouter: .init(selectedBackendRawValue: raw, allowedProviderRawValues: ["cursor", raw, raw])
            )))
            store.setAutomaticWakesPaused(true)
            let saved = try file.load().scalarPreferences
            XCTAssertEqual(saved?.agentMode?.autoEffortBackendRawValue, raw)
            XCTAssertEqual(saved?.modelRouter?.selectedBackendRawValue, raw)
            XCTAssertEqual(saved?.modelRouter?.allowedProviderRawValues, ["cursor", raw, raw])
        }
    }

    /// An older app must refuse a document it would otherwise rewrite without these values.
    func testEachSavedValueStillRaisesTheSchemaVersion() {
        func required(_ scalars: GlobalScalarPreferences) -> Int {
            GlobalSettingsDocument(scalarPreferences: scalars).requiredSchemaVersion
        }
        XCTAssertEqual(GlobalSettingsDocument().requiredSchemaVersion, 2)
        XCTAssertEqual(required(.init(modelRouter: .init(enabled: false))), 9)
        XCTAssertEqual(required(.init(modelRouter: .init(primaryProviderRawValue: "codexExec"))), 10)
        XCTAssertEqual(required(.init(modelRouter: .init(subagentProviderRawValue: "claudeCode"))), 10)
        XCTAssertEqual(required(.init(modelRouter: .init(customInstructions: "Prefer reliable choices"))), 10)
        XCTAssertEqual(required(.init(agentMode: .init(autoEffortBackendRawValue: "jev"))), 12)
        XCTAssertEqual(required(.init(modelRoutingProfiles: .init(remoteUpdatesDisabled: true))), 12)
        XCTAssertEqual(required(.init(modelRoutingProfiles: .init(lastCheckAt: Date(timeIntervalSince1970: 0)))), 12)
        XCTAssertEqual(GlobalSettingsFileStore.preservationBlockReason(
            schemaVersion: 12, schemaLineage: GlobalSettingsDocument.schemaLineage, supportedVersion: 10
        ), .unsupportedFutureSchema(onDiskVersion: 12, supportedVersion: 10))
    }

    private func savedDocument(workspaceID: UUID) -> GlobalSettingsDocument {
        var router = GlobalScalarPreferences.ModelRouterSettings(
            enabled: true,
            selectedBackendRawValue: "jev",
            candidateRoleRawValues: ["explore", "future-role"],
            allowedProviderRawValues: ["codexExec", "future-provider"],
            primaryProviderRawValue: "codexExec",
            subagentProviderRawValue: "claudeCode",
            customInstructions: "Prefer reliable choices"
        )
        router.usageBalancingEnabled = true
        router.usageBalancingPreset = "expiringQuota"
        router.usageBalancingOverride = true
        router.usageLargerPlan = "codex"
        router.allowPaidFastRouting = true

        var agentMode = GlobalScalarPreferences.AgentModeSettings()
        agentMode.autoWorkflowEnabled = true
        agentMode.autoEffortEnabled = true
        agentMode.autoEffortBackendRawValue = "openai-decisions"
        agentMode.codexUsageQuotaEnabled = true
        agentMode.antigravityUsageQuotaEnabled = true
        agentMode.claudeUsageQuotaEnabled = false
        agentMode.usageLimitsDisplayEnabled = true
        agentMode.claudeAccountUsageGrant = .init(credentialProfileID: "fixture", grantedAt: Date(timeIntervalSince1970: 1_790_000_000))
        agentMode.claudeCLIUsageGrant = .init(credentialProfileID: "fixture", grantedAt: Date(timeIntervalSince1970: 1_790_000_000), setupCompleted: false)
        agentMode.claudeBalancingRefreshGrant = .init(credentialProfileID: "fixture", grantedAt: Date(timeIntervalSince1970: 1_790_000_000))

        var ui = GlobalScalarPreferences.UISettings()
        ui.showRepromptButton = true
        ui.showModelRouterButton = false
        ui.showAutoEffortButton = true

        var chat = ChatGlobalSettings(workspaceID: workspaceID)
        chat.mutedRecommendationIDs = ["chatModel"]
        chat.lastRecommendationWizardCompletedAt = Date(timeIntervalSince1970: 1_790_000_000)

        return GlobalSettingsDocument(
            chatSettings: [workspaceID: chat],
            agentModelsSettings: [workspaceID: .init(
                inheritanceMode: .useWorkspaceOverrides,
                profile: .init(
                    planningModelRaw: "workspace-oracle",
                    agentRepromptGuidance: "Workspace voice.",
                    agentRepromptModelRaw: "workspace-rewriter",
                    agentRepromptMode: .review,
                    agentRepromptIncludesRecentChat: true
                ),
                agentRepromptEnabled: true
            )],
            globalDefaults: .init(recommendationSchemaVersion: 1, recommendationProviderFilterRaw: ["claudeCode", "future-provider"]),
            scalarPreferences: .init(
                ui: ui,
                modelSelection: .init(
                    planningModel: "global-oracle",
                    agentRepromptGuidance: "My voice.",
                    agentRepromptModelRaw: "global-rewriter",
                    agentRepromptMode: .sendAutomatically,
                    agentRepromptIncludesRecentChat: false
                ),
                agentMode: agentMode,
                modelRouter: router,
                modelRoutingProfiles: .init(remoteUpdatesDisabled: true, lastCheckAt: Date(timeIntervalSince1970: 1_790_000_000))
            )
        )
    }

    /// Reads the raw file, so a typed field that stops being encoded shows up as missing.
    private func removedValues(in file: GlobalSettingsFileStore, workspaceID: UUID) throws -> [String: Any] {
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file.fileURL)) as? [String: Any])
        let scalars = try XCTUnwrap(root["scalarPreferences"] as? [String: Any])
        let workspaces = try XCTUnwrap(root["agentModelsSettingsByWorkspaceID"] as? [String: Any])
        let workspace = try XCTUnwrap(workspaces[workspaceID.uuidString] as? [String: Any])
        let reprompt = ["agentRepromptGuidance", "agentRepromptModelRaw", "agentRepromptMode", "agentRepromptIncludesRecentChat"]
        var result: [String: Any] = [:]
        func collect(_ label: String, _ record: Any?, _ keys: [String]) {
            let record = record as? [String: Any]
            for key in keys {
                result["\(label).\(key)"] = record?[key]
            }
        }
        result["schemaVersion"] = root["schemaVersion"]
        collect("scalars", scalars, ["modelRouter", "modelRoutingProfiles"])
        collect("agentMode", scalars["agentMode"], [
            "autoWorkflowEnabled", "autoEffortEnabled", "autoEffortBackendRawValue", "claudeBalancingRefreshGrant",
            "codexUsageQuotaEnabled", "antigravityUsageQuotaEnabled", "claudeUsageQuotaEnabled", "usageLimitsDisplayEnabled",
            "claudeAccountUsageGrant", "claudeCLIUsageGrant"
        ])
        collect("ui", scalars["ui"], ["showRepromptButton", "showModelRouterButton", "showAutoEffortButton"])
        collect("modelSelection", scalars["modelSelection"], reprompt)
        collect("workspace", workspace, ["agentRepromptEnabled", "inheritanceMode"])
        collect("workspaceProfile", workspace["profile"], reprompt)
        collect("globalDefaults", root["globalDefaults"], ["recommendationProviderFilterRaw", "recommendationSchemaVersion"])
        let chats = root["chatSettingsByWorkspaceID"] as? [String: Any]
        collect("chat", chats?[workspaceID.uuidString], ["mutedRecommendationIDs", "lastRecommendationWizardCompletedAt"])
        return result
    }

    private func makeStore(
        _ document: GlobalSettingsDocument,
        editingSavedFile edit: (inout [String: Any]) throws -> Void = { _ in }
    ) throws -> (GlobalSettingsStore, GlobalSettingsFileStore) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let file = GlobalSettingsFileStore(fileURL: root.appendingPathComponent("globalSettings.json"))
        try file.save(document)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file.fileURL)) as? [String: Any])
        try edit(&json)
        try JSONSerialization.data(withJSONObject: json).write(to: file.fileURL, options: .atomic)
        let reopened = GlobalSettingsFileStore(fileURL: file.fileURL)
        let store = GlobalSettingsStore(fileStore: reopened)
        XCTAssertNil(store.persistenceBlockReason)
        return (store, reopened)
    }
}
