import Combine
import Foundation
import RepoPromptAIContracts
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import RepoPromptSettingsCore
import XCTest

@MainActor
final class ExperimentalSettingsNavigationTests: XCTestCase {
    func testSidebarOrderAndLabels() {
        let sections = SettingsView.sidebarSectionOrder
        XCTAssertEqual(sections.map(\.rawValue), ["Setup", "Agents", "Content", "App"])
        XCTAssertEqual(sections.map { $0.tabs.map(\.title) }, [
            ["Setup Wizard", "Providers", "Default Models", "Permissions", "minibrain Map", "MCP Server", "Remote Access"],
            ["Chats", "Workflows", "Context Builder", "Auto-wake", "My Presence"],
            ["Workspaces", "Files & Folders", "Prompts"],
            ["Appearance", "Notifications", "Keyboard Shortcuts", "Updates"]
        ])
    }

    func testOldPagesFindTheControlsAtTheirNewHomes() {
        XCTAssertEqual(SettingsView.searchResults(for: " Overview "), [.setupWizard])
        XCTAssertEqual(Set(SettingsView.searchResults(for: "Advanced")), [.packaging, .workspaceLinks, .filesAndFolders, .chats, .keyboardShortcuts])
        XCTAssertEqual(Set(SettingsView.searchResults(for: "Experimental")), [.appearance, .chats, .contextBuilder, .operatorPresence, .remote, .agentsMap])
        let cases: [(String, SettingsTab)] = [
            ("Interview", .appearance), ("computer use", .appearance), ("handoff", .chats), ("idle threshold", .chats),
            ("default subagent wait", .chats), ("MCP-created chats", .chats), ("provider conversation cleanup", .chats),
            ("environment variables", .environment), ("project hooks", .projectHooks), ("url opener", .workspaceLinks),
            (".repo_ignore", .filesAndFolders), ("path display", .packaging), ("saved prompts", .packaging),
            ("model config", .modelOverrides), ("copy prompt order", .promptOrder), ("quota", .cliProviders)
        ]
        for (query, page) in cases {
            XCTAssertTrue(SettingsView.searchResults(for: query).contains(page), query)
        }
        XCTAssertEqual(SettingsView.searchResults(for: "Chat Presets"), [.chatPresets])
        XCTAssertEqual(SettingsView.searchResults(for: "Copy Presets"), [.copyPresets])
        XCTAssertTrue(SettingsView.searchResults(for: "  ").isEmpty)
    }

    func testExplicitRequestWinsOverRememberedDetailAndLegacyAliasesRemainAddressable() throws {
        let suite = "SettingsNavigation.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = SettingsWindowModel(preferences: defaults)
        XCTAssertEqual(first.selectedTab, .setupWizard)
        first.selectedTab = .openRouter
        XCTAssertEqual(SettingsWindowModel(preferences: defaults).selectedTab, .openRouter)
        let requested = SettingsWindowModel(selectedTab: .chatPresets, preferences: defaults)
        XCTAssertEqual(requested.selectedTab, .chatPresets)
        XCTAssertEqual(requested.selectedTab.sidebarTab, .workflowPresets)
        requested.selectedTab = .experimental
        XCTAssertEqual(SettingsWindowModel(preferences: defaults).selectedTab, .chatPresets)
        defaults.set("future-page", forKey: "settings.lastPage")
        XCTAssertEqual(SettingsWindowModel(preferences: defaults).selectedTab, .setupWizard)
        XCTAssertEqual(defaults.string(forKey: "settings.lastPage"), "future-page")
    }

    func testOperatorPresenceIsItsOwnAgentModePage() {
        XCTAssertEqual(SettingsTab.operatorPresence.title, "My Presence")
        XCTAssertEqual(SettingsTab.operatorPresence.section, .agents)
        for term in ["operator presence", "here", "away", "inactivity", "i'm here", "i'm away"] {
            XCTAssertEqual(SettingsTab.allCases.filter { $0.searchTags.contains(term) }, [.operatorPresence], term)
        }
        for query in ["Share my presence", "excluding subagents", "opted-in chats", "Automatic status", "focus Agent", "Wake idle agents"] {
            XCTAssertTrue(SettingsView.searchResults(for: query).contains(.operatorPresence), query)
        }
    }

    func testAgentsMapIsSearchableInSetup() {
        XCTAssertTrue(SettingsView.tabs(in: .setup).contains(.agentsMap))
        XCTAssertEqual(SettingsTab.agentsMap.title, "minibrain Map")
        XCTAssertEqual(OptionalFeature.agentsMapLiveState.name, "minibrain Map live updates")
        XCTAssertEqual(AgentsMapConfirmation.title, "Connect minibrain Map?")
        XCTAssertEqual(
            AgentsMapConfirmation.explanation,
            "Map can send messages, start chats, answer questions and stop turns. Approve permission requests in Agent."
        )
        XCTAssertEqual(SettingsView.searchResults(for: "minibrain Map"), [.agentsMap])
        XCTAssertEqual(SettingsView.searchResults(for: "agents map"), [.agentsMap])
        XCTAssertTrue(SettingsView.searchResults(for: "connection").contains(.agentsMap))
    }

    func testAutomaticWakesIsItsOwnAgentModePage() {
        XCTAssertEqual(SettingsTab.automaticWakes.title, "Auto-wake")
        XCTAssertEqual(SettingsTab.automaticWakes.section, .agents)
        XCTAssertTrue(SettingsView.tabs(in: .agents).contains(.automaticWakes))
        for term in ["automatic wakes", "wake settings", "auto-wake", "keep-alive", "pause all automatic wakes", "automatic turns per linked pair", "turn limit"] {
            XCTAssertEqual(SettingsTab.allCases.filter { $0.searchTags.contains(term) }, [.automaticWakes], term)
        }
        XCTAssertEqual(AutomaticWakesSettingsView.summary(paused: true, turnLimit: 0), "Paused")
        XCTAssertEqual(AutomaticWakesSettingsView.summary(paused: false, turnLimit: 0), "Active · Unlimited turns per pair")
        XCTAssertEqual(AutomaticWakesSettingsView.summary(paused: false, turnLimit: 1), "Active · 1 turn per pair")
        XCTAssertEqual(AutomaticWakesSettingsView.summary(paused: false, turnLimit: 12), "Active · 12 turns per pair")
        XCTAssertTrue(AutomaticLinkTurnLimitSettingRow.helpText.contains("Both directions share one limit"))
    }

    func testPairLimitEditorKeepsExistingCustomLimitUntilValidSubmission() {
        typealias Editor = AutomaticLinkTurnLimitSettingRow.Editor
        var editor = Editor()
        XCTAssertEqual(editor.selection(for: 0), .unlimited)
        XCTAssertEqual(editor.selection(for: 17), .custom)
        XCTAssertNil(editor.select(.custom, current: 10))
        XCTAssertEqual(editor.selection(for: 10), .custom)
        for bad in ["", "-1", "2.5", "5x", String(Int.max) + "0"] {
            editor.draft = bad
            XCTAssertNil(editor.submit())
            XCTAssertTrue(editor.invalid)
            XCTAssertEqual(editor.draft, bad)
        }
        editor.draft = " 17 "
        XCTAssertEqual(editor.submit(), 17)
        XCTAssertEqual(Editor.presets, [5, 10, 20, 50])
        for value in Editor.presets {
            XCTAssertEqual(editor.select(.preset(value), current: 17), value)
            XCTAssertEqual(editor.selection(for: value), .preset(value))
        }
        XCTAssertNil(editor.select(.custom, current: 17))
        editor.draft = "99"
        XCTAssertEqual(editor.select(.unlimited, current: 17), 0)
        XCTAssertNil(editor.draft)
    }

    func testPauseBurstSchedulesOneActorHopPerWindowAndNeverChangesPairLimit() throws {
        let id = UUID().uuidString
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(id)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try GlobalSettingsStore(
            defaults: XCTUnwrap(UserDefaults(suiteName: id)),
            fileStore: GlobalSettingsFileStore(fileURL: root.appendingPathComponent("settings.json"))
        )
        store.setAutomaticLinkTurnLimit(17, commit: false)
        let windows = (0 ..< 35).map { _ in AutomaticWakePauseDelivery() }
        var hops = 0
        var limitChanges = 0
        let limit = store.automaticLinkTurnLimitChanges.sink { _ in limitChanges += 1 }
        let tokens = windows.map { delivery in
            store.automaticWakePauseChanges.sink { paused in
                if delivery.enqueue(paused: paused) { hops += 1 }
            }
        }
        defer {
            limit.cancel()
            tokens.forEach { $0.cancel() }
        }
        // Hold the fake executor while toggles race. A final Resume cannot erase the pause fence.
        for _ in 0 ..< 10 {
            store.setAutomaticWakesPaused(true, commit: false)
            store.setAutomaticWakesPaused(false, commit: false)
        }
        XCTAssertEqual(hops, 35)
        for window in windows {
            XCTAssertTrue(window.blocksAdmission)
            XCTAssertEqual(window.take(), .pauseThenResume)
            XCTAssertNil(window.take())
            XCTAssertFalse(window.blocksAdmission)
        }
        store.setAutomaticWakesPaused(false, commit: false)
        XCTAssertEqual(hops, 35)
        store.setAutomaticWakesPaused(true, commit: false)
        XCTAssertEqual(hops, 70)
        XCTAssertTrue(windows.allSatisfy { $0.take() == .pause })
        XCTAssertEqual(limitChanges, 0)
        XCTAssertEqual(store.sessionSettings().automaticLinkTurnLimit, 17)
    }

    func testSidebarListsEveryPageOnceInItsOwnSection() {
        for section in SettingsView.sidebarSectionOrder {
            for tab in SettingsView.tabs(in: section) {
                XCTAssertEqual(tab.section, section, tab.rawValue)
            }
        }
        let listed = SettingsView.sidebarSectionOrder.flatMap(SettingsView.tabs(in:))
        XCTAssertEqual(listed.count, Set(listed).count)
        let routed = listed.flatMap(\.pages)
        XCTAssertEqual(routed.count, Set(routed).count)
        XCTAssertEqual(Set(SettingsTab.allCases).subtracting(routed), [.advanced, .experimental, .agentMode, .copyPresets, .chatPresets])
        for page in routed {
            XCTAssertTrue(listed.contains(page.sidebarTab), page.rawValue)
            XCTAssertTrue(page.sidebarTab.pages.contains(page), page.rawValue)
        }
    }

    func testOperatorPresenceOverviewSummaryFollowsStoredPreferences() {
        let summary = OperatorPresenceSettingsView.summary
        XCTAssertEqual(summary(false, 10), "Off")
        XCTAssertEqual(summary(true, 10), "On · Away after 10 minutes of inactivity")
        XCTAssertEqual(summary(true, 0), "On · Never set Away for inactivity")
        XCTAssertEqual(summary(true, 7), "On · Away after 25 minutes of inactivity", "An unsupported value uses the default")
    }

    func testOperatorPresencePreferencesAreClosedAndNeverReplaceUnreadableChatModes() throws {
        typealias Preferences = OperatorPresencePreferences
        let suite = "OperatorPresencePreferencesTests"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(Preferences(defaults).inactivityMinutes, 25)
        XCTAssertEqual(Preferences(defaults).scope, .overseersAndOptedIn)
        XCTAssertFalse(Preferences(defaults).announcesAway)
        for (stored, minutes) in [(5, 5), (10, 10), (15, 15), (25, 25), (45, 45), (60, 60), (0, nil), (7, 25), (-1, 25)] as [(Int, Int?)] {
            defaults.set(stored, forKey: Preferences.inactivityKey)
            XCTAssertEqual(Preferences(defaults).inactivityMinutes, minutes)
        }
        defaults.set("allAgents", forKey: Preferences.scopeKey)
        XCTAssertEqual(Preferences(defaults).scope, .allAgents)
        defaults.set("everyone", forKey: Preferences.scopeKey)
        XCTAssertEqual(Preferences(defaults).scope, .overseersAndOptedIn)

        let known = UUID(), unknown = UUID()
        defaults.set([known.uuidString: "on", unknown.uuidString: "later"], forKey: Preferences.sessionModesKey)
        let index = OperatorPresenceCoordinator(defaults: defaults)
        XCTAssertEqual(index.mode(for: known), .on)
        XCTAssertNil(index.mode(for: unknown))
        XCTAssertEqual(index.mode(for: UUID()), .auto, "Another session never inherits On")
        XCTAssertTrue(index.records.isEmpty)
        defaults.set("damaged", forKey: Preferences.sessionModesKey)
        let damaged = OperatorPresenceCoordinator(defaults: defaults)
        XCTAssertNil(damaged.mode(for: known))
        XCTAssertEqual(defaults.string(forKey: Preferences.sessionModesKey), "damaged")
    }

    func testSwitchingOperatorPresenceOffKeepsItsOtherPreferences() {
        let defaults = UserDefaults.standard
        let settings = GlobalSettingsStore.shared
        let keys = [
            "agentModeOperatorPresenceEnabled", "agentModeOperatorPresenceAutoHereOnFocus", "agentModeOperatorPresenceScope",
            "agentModeOperatorPresenceInactivityMinutes", "agentModeOperatorPresenceAnnounceAutomaticAway"
        ]
        let previous = keys.map { ($0, defaults.object(forKey: $0)) }
        let wasOn = settings.optionalFeatures().isOn(.operatorPresence)
        defer {
            settings.setFeatures([.operatorPresence: wasOn])
            previous.forEach { defaults.set($1, forKey: $0) }
        }

        keys.forEach { defaults.removeObject(forKey: $0) }
        let fresh = OperatorPresenceSettingsView()
        XCTAssertFalse(fresh.autoHereOnFocus)
        XCTAssertEqual(fresh.scope, .overseersAndOptedIn)
        XCTAssertEqual(fresh.storedMinutes, 25)
        XCTAssertFalse(fresh.announcesAway)

        defaults.set(true, forKey: keys[1])
        defaults.set("allAgents", forKey: keys[2])
        defaults.set(10, forKey: keys[3])
        defaults.set(true, forKey: keys[4])
        for isOn in [false, true] {
            settings.setFeatures([.operatorPresence: isOn])
            let view = OperatorPresenceSettingsView()
            XCTAssertEqual(view.enabled, isOn)
            XCTAssertTrue(view.autoHereOnFocus)
            XCTAssertEqual(view.scope, .allAgents)
            XCTAssertEqual(view.storedMinutes, 10)
            XCTAssertTrue(view.announcesAway)
        }
    }

    func testNonProviderSwitchesAreSearchableWhereTheyAreEdited() {
        let destinations: [OptionalFeature: SettingsTab] = [
            .mobileRemote: .remote, .contextBuilder: .contextBuilder, .spotlight: .chats,
            .operatorPresence: .operatorPresence, .agentsMapLiveState: .agentsMap,
            .history: .chats, .branchSwitcher: .appearance
        ]
        XCTAssertEqual(Set(destinations.keys), Set(OptionalFeature.allCases.filter { !$0.isProvider }))
        for (feature, page) in destinations {
            XCTAssertTrue(SettingsView.searchResults(for: feature.name).contains(page), feature.name)
            let off = OptionalFeatureSnapshot(stored: [feature: false])
            XCTAssertTrue(off.refusal(for: feature)?.contains("Settings → \(page.title)") == true)
        }
    }

    func testProviderNamesRouteToOwningSettingsTabs() {
        let expected: [(OptionalFeature, SettingsTab)] = [
            (.openCode, .cliProviders), (.cursor, .cliProviders), (.devin, .cliProviders),
            (.grokBuild, .cliProviders), (.codex, .cliProviders),
            (.claudeCode, .cliProviders),
            (.antigravity, .cliProviders),
            (.glmZAI, .cliProviders),
            (.kimiCode, .cliProviders),
            (.customClaudeCompatible, .cliProviders),
            (.openRouter, .openRouter), (.customEndpoint, .customProvider),
            (.azure, .apiGeneral), (.otherHTTP, .apiGeneral)
        ]
        XCTAssertEqual(Set(expected.map(\.0)), Set(OptionalFeature.allCases.filter(\.isProvider)))
        for (feature, tab) in expected {
            let results = SettingsView.searchResults(for: feature.name)
            XCTAssertTrue(results.contains(tab), feature.name)
            XCTAssertFalse(results.contains(.experimental), feature.name)
        }
        XCTAssertTrue(SettingsView.searchResults(for: "compatible backends").contains(.cliProviders))
        for binding in AgentProviderBindingID.allCases {
            let results = SettingsView.searchResults(for: binding.displayName)
            XCTAssertTrue(results.contains(.cliProviders), binding.displayName)
            XCTAssertFalse(results.contains(.experimental), binding.displayName)
        }
    }

    func testProviderAliasesFindOnlyTheirSetupPages() {
        XCTAssertEqual(SettingsView.searchResults(for: "Kimi"), [.cliProviders])
        XCTAssertEqual(SettingsView.searchResults(for: "OpenCode CLI"), [.cliProviders])
        XCTAssertEqual(SettingsView.searchResults(for: "Other API providers"), [.apiGeneral])
        XCTAssertEqual(SettingsView.searchResults(for: "OpenRouter"), [.openRouter])
    }

    func testLegacyLinksKeepTheirSubpageAndScope() throws {
        for (id, owner) in [
            ("agentMode", SettingsTab.setupWizard), ("apiGeneral", .cliProviders), ("openRouter", .cliProviders),
            ("customProvider", .cliProviders), ("modelOverrides", .agentModels), ("modelPresets", .agentModels),
            ("permissions", .mcp), ("mcpTools", .mcp), ("managePresets", .manageWorkspaces),
            ("promptOrder", .workflowPresets), ("copyPresets", .workflowPresets), ("chatPresets", .workflowPresets)
        ] {
            let page = try XCTUnwrap(SettingsTab(rawValue: id))
            XCTAssertEqual(page.sidebarTab, owner, id)
            XCTAssertEqual(SettingsWindowModel(selectedTab: page).selectedTab, page, id)
        }
    }
}
