import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
@testable import RepoPromptApp
import RepoPromptCodexProvider
import XCTest

final class AgentAutomationTurnAuditTests: XCTestCase {
    func testSessionRoundTripJoinsAuditToExistingUsageTurnID() throws {
        let turnID = UUID()
        let audit = AgentAutomationTurnAudit(
            turnID: turnID,
            createdAt: Date(timeIntervalSince1970: 100),
            router: .init(
                configured: true,
                eligible: true,
                judgmentRequested: true,
                decision: .selected,
                chosenModelRaw: "gpt-6-sol",
                chosenEffortRaw: "medium",
                application: .turnAccepted
            ),
            autoEffort: .init(configured: false, eligible: false, judgmentRequested: false, decision: .disabled),
            acceptedProviderRaw: "codexExec",
            acceptedModelRaw: "gpt-6-sol",
            acceptedEffortRaw: "low",
            providerTurnAccepted: true
        )
        let usage = AgentTokenUsagePersist(turnID: turnID, promptTokens: 12, completionTokens: 3)
        let session = AgentSession(
            providerTokenUsageByTurn: [usage],
            automationTurnAudit: [audit]
        )
        let encoded = try JSONEncoder().encode(session)
        let decoded = try JSONDecoder().decode(AgentSession.self, from: encoded)

        XCTAssertEqual(decoded.automationTurnAudit, [audit])
        XCTAssertEqual(decoded.automationTurnAudit.first?.router.chosenEffortRaw, "medium")
        XCTAssertEqual(decoded.automationTurnAudit.first?.acceptedEffortRaw, "low")
        XCTAssertEqual(decoded.providerTokenUsageByTurn.first?.turnID, turnID)
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("promptExcerpt"))
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("providerEffective"))
    }

    func testVersionOneAuditWithoutCodexDeliveryStillDecodes() throws {
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(makeSelectedAudit())) as? [String: Any]
        )
        object["schemaVersion"] = 1
        object.removeValue(forKey: "codexDelivery")
        let decoded = try JSONDecoder().decode(
            AgentAutomationTurnAudit.self,
            from: JSONSerialization.data(withJSONObject: object)
        )
        XCTAssertNil(decoded.codexDelivery)
        XCTAssertEqual(decoded.schemaVersion, 1)
    }

    func testLegacySessionWithoutAuditDecodesAsEmpty() throws {
        let encoded = try JSONEncoder().encode(AgentSession())
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        object.removeValue(forKey: "automationTurnAudit")
        let legacy = try JSONSerialization.data(withJSONObject: object)
        let decoded = try JSONDecoder().decode(AgentSession.self, from: legacy)
        XCTAssertTrue(decoded.automationTurnAudit.isEmpty)
    }

    func testCodexSteerAndQueuedFallbackSeparateLocalAndProviderAcceptance() {
        var audit = makeSelectedAudit()
        audit.recordCodexQueuedFallback()
        XCTAssertEqual(audit.codexDelivery, .queuedFallback)
        XCTAssertFalse(audit.providerDispatchAttempted)
        XCTAssertFalse(audit.providerTurnAccepted)

        audit.recordCodexDispatch(.fallbackStart)
        XCTAssertTrue(audit.providerDispatchAttempted)
        XCTAssertFalse(audit.providerTurnAccepted)
        audit.recordCodexStartAccepted(effortRaw: "high")
        XCTAssertTrue(audit.providerTurnAccepted)
        XCTAssertEqual(audit.acceptedEffortRaw, "high")

        var steer = makeSelectedAudit()
        steer.recordCodexDispatch(.steer)
        steer.recordCodexSteerAccepted()
        XCTAssertEqual(steer.codexDelivery, .steer)
        XCTAssertTrue(steer.providerTurnAccepted)
        XCTAssertEqual(steer.acceptedEffortRaw, "low")
    }

    func testManagedAuthReplayUpdatesPhysicalDispatchWithoutInventingEffectiveEffort() {
        var audit = makeSelectedAudit()
        audit.recordCodexDispatch(.start)
        audit.recordCodexDispatch(.managedAuthReplay)
        audit.recordCodexStartAccepted(effortRaw: "medium")
        XCTAssertEqual(audit.codexDelivery, .managedAuthReplay)
        XCTAssertTrue(audit.providerTurnAccepted)
        XCTAssertEqual(audit.acceptedEffortRaw, "medium")
    }

    @AgentSessionActor
    func testRemovingRejectedOptimisticUserTurnRemovesOnlyItsAudit() async {
        let session = AgentModeViewModel.TabSession(tabID: UUID())
        let rejected = AgentChatItem.user("rejected", sequenceIndex: session.nextSequenceIndex)
        session.appendItem(rejected)
        var audit = makeSelectedAudit()
        audit = AgentAutomationTurnAudit(
            turnID: rejected.id,
            createdAt: rejected.timestamp,
            router: audit.router,
            autoEffort: audit.autoEffort
        )
        session.appendAutomationAudit(audit)
        XCTAssertNotNil(session.removeItem(at: 0))
        XCTAssertTrue(session.automationTurnAudit.isEmpty)
    }

    private func makeSelectedAudit() -> AgentAutomationTurnAudit {
        AgentAutomationTurnAudit(
            turnID: UUID(),
            createdAt: Date(timeIntervalSince1970: 100),
            router: .init(
                configured: true, eligible: true, judgmentRequested: true,
                decision: .selected, chosenModelRaw: "gpt-6-sol", chosenEffortRaw: "medium"
            ),
            autoEffort: .init(
                configured: true, eligible: true, judgmentRequested: true,
                decision: .selected, chosenModelRaw: "gpt-6-sol", chosenEffortRaw: "high"
            ),
            acceptedEffortRaw: "low"
        )
    }

    func testAuditRetentionIsBoundedWithoutFabricatingUsage() {
        let records = (0 ..< 140).map { index in
            AgentAutomationTurnAudit(
                turnID: UUID(),
                createdAt: Date(timeIntervalSince1970: TimeInterval(index)),
                router: .init(configured: false, eligible: false, judgmentRequested: false, decision: .disabled),
                autoEffort: .init(configured: true, eligible: false, judgmentRequested: false, decision: .ineligible)
            )
        }
        let retained = AgentAutomationTurnAudit.retain(records)
        XCTAssertEqual(retained.count, AgentAutomationTurnAudit.retainedTurnLimit)
        XCTAssertEqual(retained.first?.turnID, records[12].turnID)
        XCTAssertFalse(retained.last?.providerTurnAccepted ?? true)
    }
}

@MainActor
final class DiscoveredModelEffortTests: XCTestCase {
    func testCodexDynamicMapperRetainsUnknownRawEffortsThroughOptionProjection() {
        let remote = CodexAppServerClient.RemoteModel(
            id: "future-codex",
            model: "future-codex",
            displayName: "Future Codex",
            description: "",
            isDefault: false,
            supportedReasoningEfforts: [
                .init(reasoningEffort: "high", description: ""),
                .init(reasoningEffort: "future-depth", description: "")
            ],
            defaultReasoningEffort: "future-depth"
        )
        let mapped = CodexDynamicModelMapper.options(from: [remote])
        XCTAssertFalse(mapped.isEmpty)
        XCTAssertTrue(mapped.allSatisfy {
            $0.supportedReasoningEffortRawValues == ["high", "future-depth", "future-depth"]
        })
        let projected = AgentCodexModelRegistry(invalidate: { AgentModelCatalogRuntime.shared.invalidate(.codexExec) }).resolvedOptions(
            staticOptions: [], preferredLiveModels: [remote]
        )
        XCTAssertTrue(projected.contains {
            $0.rawValue == "future-codex-high"
                && $0.effortVariant?.baseModelRaw == "future-codex"
                && $0.supportedReasoningEffortRawValues.contains("future-depth")
        })
    }

    func testCodexStoreRoundTripsUnknownRawEffortAndDefault() throws {
        let suite = "DiscoveredCodexRawEffort.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let remote = CodexAppServerClient.RemoteModel(
            id: "future-codex", model: "future-codex", displayName: "Future Codex",
            description: "", isDefault: false,
            supportedReasoningEfforts: [
                .init(reasoningEffort: "high", description: ""),
                .init(reasoningEffort: "future-depth", description: "")
            ],
            defaultReasoningEffort: "future-depth"
        )
        CodexDynamicModelStore.save([remote], defaults: defaults)
        let loaded = try XCTUnwrap(CodexDynamicModelStore.load(defaults: defaults).first)
        XCTAssertEqual(loaded.supportedReasoningEfforts.map(\.reasoningEffort), ["high", "future-depth"])
        XCTAssertEqual(loaded.defaultReasoningEffort, "future-depth")
        let projected = CodexDynamicModelStore.modelOptions(defaults: defaults)
        XCTAssertTrue(projected.allSatisfy { $0.supportedReasoningEffortRawValues.contains("future-depth") })
    }

    func testFastCodexVariantsRetainServiceTierInTheirBaseModel() throws {
        let remote = CodexAppServerClient.RemoteModel(
            id: "gpt-6-sol",
            model: "gpt-6-sol",
            displayName: "GPT-6 Sol",
            description: "",
            isDefault: false,
            supportedReasoningEfforts: [.init(reasoningEffort: "high", description: "")],
            defaultReasoningEffort: "high"
        )
        let options = AgentCodexModelRegistry(invalidate: { AgentModelCatalogRuntime.shared.invalidate(.codexExec) }).resolvedOptions(
            staticOptions: [], preferredLiveModels: [remote]
        )
        let fast = try XCTUnwrap(options.first { $0.rawValue == "gpt-6-sol-fast-high" })
        XCTAssertEqual(fast.effortVariant?.baseModelRaw, "gpt-6-sol-fast")
    }

    func testACPCatalogRoundTripsUnknownRawEffort() throws {
        let suite = "DiscoveredRawEffort.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let source = ACPDiscoveredSessionModels(
            options: [AgentModelOption(
                rawValue: "acp-future",
                displayName: "acp-future",
                description: nil,
                isPlaceholderDefault: false,
                isProviderDefault: false,
                supportedReasoningEffortRawValues: ["future-depth", "high"],
                defaultReasoningEffortRawValue: "future-depth"
            )],
            currentModelRaw: "acp-future"
        )
        ACPDynamicModelStore.save(source, for: .openCode, defaults: defaults)
        let loaded = try XCTUnwrap(ACPDynamicModelStore.load(providerID: .openCode, defaults: defaults))
        XCTAssertEqual(loaded.options.first?.supportedReasoningEffortRawValues, ["future-depth", "high"])
        XCTAssertEqual(loaded.options.first?.defaultReasoningEffortRawValue, "future-depth")
    }
}
