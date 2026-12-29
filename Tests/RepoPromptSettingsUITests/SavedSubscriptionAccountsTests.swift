@testable import RepoPromptSettingsUI
import XCTest

@MainActor
final class SavedSubscriptionAccountsTests: XCTestCase {
    func testEmptyCatalogHidesLegacyPlaceholderButReadFailureRemainsVisible() {
        XCTAssertNil(SavedSubscriptionAccounts.visibleSnapshot(for: .codex, catalog: .init()))
        XCTAssertNil(SavedSubscriptionAccounts.visibleSnapshot(for: .claudeCode, catalog: .init()))
        XCTAssertNotNil(SavedSubscriptionAccounts.visibleSnapshot(for: .codex, catalog: nil))
    }
}
