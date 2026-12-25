import Foundation
@testable import RepoPromptApp
import XCTest

@MainActor
final class ExperimentalSettingsNavigationTests: XCTestCase {
    func testExperimentalIsInGeneralAndSearchableByButtonName() {
        XCTAssertEqual(SettingsTab.experimental.title, "Experimental")
        XCTAssertEqual(SettingsTab.experimental.section, .general)
        XCTAssertTrue(SettingsTab.experimental.searchTags.contains("interview"))
        XCTAssertTrue(SettingsTab.experimental.searchTags.contains("computer use"))
        XCTAssertTrue(SettingsTab.experimental.searchTags.contains("code maps"))
    }

    func testOperatorPresenceIsItsOwnAgentModePage() {
        XCTAssertEqual(SettingsTab.operatorPresence.title, "Operator Presence")
        XCTAssertEqual(SettingsTab.operatorPresence.section, .agentMode)
        for term in ["operator presence", "here", "away", "inactivity", "i'm back", "i'm away", "presence-aware chats"] {
            XCTAssertEqual(SettingsTab.allCases.filter { $0.searchTags.contains(term) }, [.operatorPresence], term)
        }
    }

    func testSidebarListsEveryPageOnceInItsOwnSection() {
        for section in SettingsView.sidebarSectionOrder {
            for tab in SettingsView.tabs(in: section) {
                XCTAssertEqual(tab.section, section, tab.rawValue)
            }
        }
        let listed = SettingsView.sidebarSectionOrder.flatMap(SettingsView.tabs(in:))
        XCTAssertEqual(listed.count, Set(listed).count)
        XCTAssertEqual(Set(SettingsTab.allCases).subtracting(listed), [.copyPresets, .chatPresets])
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

    func testOperatorPresenceDefaultsOffAndReadsExistingPreferences() {
        let defaults = UserDefaults.standard
        let enabledKey = "agentModeOperatorPresenceEnabled"
        let focusKey = "agentModeOperatorPresenceAutoHereOnFocus"
        let scopeKey = "agentModeOperatorPresenceScope"
        let inactivityKey = "agentModeOperatorPresenceInactivityMinutes"
        let announceKey = "agentModeOperatorPresenceAnnounceAutomaticAway"
        let previous = [enabledKey, focusKey, scopeKey, inactivityKey, announceKey].map { ($0, defaults.object(forKey: $0)) }
        defer { previous.forEach { defaults.set($1, forKey: $0) } }

        previous.forEach { defaults.removeObject(forKey: $0.0) }
        let fresh = OperatorPresenceSettingsView()
        XCTAssertFalse(fresh.enabled)
        XCTAssertFalse(fresh.autoHereOnFocus)
        XCTAssertEqual(fresh.scope, .overseersAndOptedIn)
        XCTAssertEqual(fresh.storedMinutes, 25)
        XCTAssertFalse(fresh.announcesAway)
        XCTAssertFalse(WindowOperatorPresence.enabled)

        defaults.set(true, forKey: focusKey)
        defaults.set("optedInOnly", forKey: scopeKey)
        defaults.set(10, forKey: inactivityKey)
        defaults.set(true, forKey: announceKey)
        let disabled = OperatorPresenceSettingsView()
        XCTAssertTrue(disabled.autoHereOnFocus, "Disabling presence must retain the other preferences")
        XCTAssertEqual(disabled.scope, .optedInOnly)
        XCTAssertEqual(disabled.storedMinutes, 10)
        XCTAssertTrue(disabled.announcesAway)
        XCTAssertFalse(disabled.enabled)
        defaults.set(true, forKey: enabledKey)
        XCTAssertTrue(OperatorPresenceSettingsView().enabled)
        XCTAssertTrue(WindowOperatorPresence.enabled)
    }
}
