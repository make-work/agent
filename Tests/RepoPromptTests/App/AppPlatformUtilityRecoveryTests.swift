// Modified by Make Work Ltd.

import AppKit
import CryptoKit
import Darwin
import Foundation
import RepoPromptAgentRuntime
@testable import RepoPromptApp
import RepoPromptSecureStorage
import RepoPromptShared
import XCTest

final class AppDeepLinkOversightTests: XCTestCase {
    private let a = "80000000-0000-4000-8000-00000000000A"
    private let b = "80000000-0000-4000-8000-00000000000B"

    func testAcceptsEverySchemeAndPreservesFirstSeenOrder() throws {
        let link = "op=link:\(a):\(b)"
        let unlink = "op=unlink:\(b):\(a)"
        let observer = try XCTUnwrap(UUID(uuidString: a))
        let target = try XCTUnwrap(UUID(uuidString: b))
        let forward = AgentOversightDeepLinkOperation(action: .link, pair: .init(observer: observer, target: target))
        let reverse = AgentOversightDeepLinkOperation(action: .unlink, pair: forward.pair.reverse)
        XCTAssertEqual(try parse("?\(link)"), .route(.agentOversight([forward])))
        let batch = try parse("?\(unlink)&\(link)")
        XCTAssertEqual(batch, .route(.agentOversight([reverse, forward])))
        for scheme in AppDeepLinkURLScheme.supported {
            XCTAssertEqual(try parse("?\(unlink)&\(link)&\(link.lowercased())", scheme: scheme), batch, scheme)
        }
        XCTAssertNotEqual(try parse("?\(link)&\(unlink)"), batch)
    }

    func testRejectsEntireInvalidBatchIncludingRawCountBeforeDeduplication() throws {
        let link = "op=link:\(a):\(b)"
        for query in [
            "",
            "?",
            "?op",
            "?op=",
            "?\(link)&extra=1",
            "?\(link)&op=",
            "?op=link:bad:\(b)",
            "?op=link:\(a)%00junk:\(b)",
            "?op=link:\(a):\(b)%00junk",
            "?op=unlink:\(a):\(a.lowercased())",
            "?op=other:\(a):\(b)",
            "?\(link)&op=unlink:\(a):\(b)",
            "?" + Array(repeating: link, count: 26).joined(separator: "&")
        ] {
            XCTAssertEqual(try parse(query), .invalidOversightRoute, query)
        }
        XCTAssertEqual(try parse("?" + Array(repeating: link, count: 25).joined(separator: "&")), try parse("?\(link)"))
    }

    private func parse(_ query: String, scheme: String = AppDeepLinkURLScheme.canonical) throws -> AppDeepLinkURLParseResult {
        try AppDeepLinkRoute.parse(url: XCTUnwrap(URL(string: "\(scheme)://agent/oversight\(query)")))
    }
}

final class AppPlatformUtilityRecoveryTests: XCTestCase {
    @MainActor
    func testMissingAgentLinkTabDoesNotTouchAnyWindow() async {
        let workspace = WorkspaceModel(name: "Destination", repoPaths: [])
        let route = AgentSessionDeepLinkRoute(windowID: nil, workspaceID: workspace.id, tabID: UUID(), sessionID: UUID())
        var focused: [Int] = []
        var switches = 0
        var cancellations = 0
        var placementWrites = 0
        let result = await AppDeepLinkRouter.routeAgentSessionTarget(route, candidates: { () -> [AppDeepLinkRouter.AgentSessionCandidate<Int>] in
            [.canSwitch(1), .canSwitch(2)]
        }, resolveWorkspace: {
            workspace
        }, navigate: { window, _ in
            focused.append(window)
            switches += 1
            cancellations += 1
            placementWrites += 1
            return .tabUnavailable
        })
        XCTAssertEqual(result, .tabUnavailable)
        XCTAssertTrue(focused.isEmpty)
        XCTAssertEqual(switches, 0)
        XCTAssertEqual(cancellations, 0)
        XCTAssertEqual(placementWrites, 0)
    }

    @MainActor
    func testAgentLinkPrefersShowingWindowForActiveAndStashedTabs() async {
        let tab = ComposeTabState(name: "Destination tab")
        var workspace = WorkspaceModel(name: "Destination", repoPaths: [])
        let route = AgentSessionDeepLinkRoute(windowID: 1, workspaceID: workspace.id, tabID: tab.id, sessionID: UUID())
        for stashed in [false, true] {
            workspace.composeTabs = stashed ? [] : [tab]
            workspace.stashedTabs = stashed ? [StashedTab(tab: tab)] : []
            var visited: [Int] = []
            let result = await AppDeepLinkRouter.routeAgentSessionTarget(route, candidates: { () -> [AppDeepLinkRouter.AgentSessionCandidate<Int>] in
                [.canSwitch(1), .showing(2, workspace)]
            }, resolveWorkspace: {
                XCTFail("A matching live window does not need a workspace read")
                return nil
            }, navigate: { window, destination in
                visited.append(window)
                XCTAssertEqual(destination.stashedTabs.first?.tab.id, stashed ? tab.id : nil)
                return .routed
            })
            XCTAssertEqual(result, .routed)
            XCTAssertEqual(visited, [2])
        }
    }

    @MainActor
    func testAgentLinkDoesNotTryAnotherWindowAfterSwitchAttempt() async {
        let tab = ComposeTabState(name: "Destination tab")
        var workspace = WorkspaceModel(name: "Destination", repoPaths: [])
        workspace.composeTabs = [tab]
        let route = AgentSessionDeepLinkRoute(windowID: nil, workspaceID: workspace.id, tabID: tab.id, sessionID: UUID())
        let outcomes: [AgentSessionRouteResult] = [.workspaceSwitchBlocked("Declined"), .tabUnavailable, .routed]
        for outcome in outcomes {
            var switchRequests: [Int] = []
            let result = await AppDeepLinkRouter.routeAgentSessionTarget(route, candidates: { () -> [AppDeepLinkRouter.AgentSessionCandidate<Int>] in
                [.canSwitch(1), .canSwitch(2)]
            }, resolveWorkspace: {
                workspace
            }, navigate: { window, _ in
                // The fake switch either declines or commits before the tab disappears.
                switchRequests.append(window)
                return outcome
            })
            XCTAssertEqual(result, outcome)
            XCTAssertEqual(switchRequests, [1])
        }
    }

    @MainActor
    func testAgentLinkSwitchesToAnInactiveEphemeralWorkspaceUsingItsOwningWindow() async {
        let tab = ComposeTabState(name: "Temporary tab")
        var workspace = WorkspaceModel(name: "Temporary workspace", repoPaths: [])
        workspace.isEphemeral = true
        workspace.stashedTabs = [StashedTab(tab: tab)]
        var visited: [Int] = []
        let cases: [(UUID, AgentSessionRouteResult)] = [(tab.id, .routed), (UUID(), .tabUnavailable)]
        for (tabID, expectedResult) in cases {
            let route = AgentSessionDeepLinkRoute(windowID: 1, workspaceID: workspace.id, tabID: tabID, sessionID: UUID())
            let result = await AppDeepLinkRouter.routeAgentSessionTarget(route, candidates: {
                [.canSwitch(2, localEphemeralWorkspace: workspace)]
            }, resolveWorkspace: {
                XCTFail("The temporary workspace belongs to its window's local catalog")
                return nil
            }, navigate: { (window: Int, destination) in
                visited.append(window)
                XCTAssertEqual(destination.stashedTabs.first?.tab.id, tab.id)
                return .routed
            })
            XCTAssertEqual(result, expectedResult)
        }
        XCTAssertEqual(visited, [2])
    }

    @MainActor
    func testAgentLinkTreatsUnreadableWorkspaceAsUnavailable() async {
        let route = AgentSessionDeepLinkRoute(windowID: nil, workspaceID: UUID(), tabID: UUID())
        let result = await AppDeepLinkRouter.routeAgentSessionTarget(route, candidates: { () -> [AppDeepLinkRouter.AgentSessionCandidate<Int>] in
            [.canSwitch(1), .canSwitch(2)]
        }, resolveWorkspace: { nil }, navigate: { _, _ in
            XCTFail("An unreadable destination cannot authorize navigation")
            return .routed
        })
        XCTAssertEqual(result, .workspaceUnavailable)
    }

    @MainActor
    func testDelegateExposesOpenURLsSelector() {
        XCTAssertTrue(AppDelegate.instancesRespond(to: #selector(NSApplicationDelegate.application(_:open:))))
    }

    @MainActor
    func testQueuedURLWindowWaitsForOpenerAndCoalescesUntilRegistration() {
        let opener = AppWindowOpener.shared
        opener.resetForTesting()
        defer { opener.resetForTesting() }
        var opened = 0
        opener.requestWindowForQueuedURLs(hasLiveWindows: true, hasPendingURLs: true)
        opener.requestWindowForQueuedURLs(hasLiveWindows: false, hasPendingURLs: false)
        XCTAssertEqual(opener.pendingDockWindowRequestCount, 0)
        opener.requestWindowForQueuedURLs(hasLiveWindows: false, hasPendingURLs: true)
        opener.requestWindowForQueuedURLs(hasLiveWindows: false, hasPendingURLs: true)
        XCTAssertTrue(opener.pendingURLWindowRequest)
        opener.install { _ in opened += 1 }
        opener.install { _ in opened += 1 }
        XCTAssertEqual(opened, 1)
        opener.requestWindowForQueuedURLs(hasLiveWindows: false, hasPendingURLs: true)
        XCTAssertEqual(opened, 1)
        opener.mainWindowRegistered()
        opener.requestWindowForQueuedURLs(hasLiveWindows: false, hasPendingURLs: true)
        XCTAssertEqual(opened, 2)
    }

    @MainActor
    func testRegistrationRetiresURLBootstrapButPreservesExplicitWindowRequest() {
        let opener = AppWindowOpener.shared
        opener.resetForTesting()
        defer { opener.resetForTesting() }
        var opened = 0
        opener.requestWindowForQueuedURLs(hasLiveWindows: false, hasPendingURLs: true)
        opener.mainWindowRegistered()
        opener.install { _ in opened += 1 }
        XCTAssertEqual(opened, 0)
        opener.resetForTesting()
        opener.requestWindowForQueuedURLs(hasLiveWindows: false, hasPendingURLs: true)
        opener.requestMainWindowFromDock()
        opener.mainWindowRegistered()
        opener.install { _ in opened += 1 }
        XCTAssertEqual(opened, 1)
    }

    @MainActor
    func testEitherWindowInstallerDrainsPendingRequestsOnlyOnce() {
        let opener = AppWindowOpener.shared
        defer { opener.resetForTesting() }
        for commandsFirst in [true, false] {
            for urlRequest in [true, false] {
                opener.resetForTesting()
                var commandsOpened = 0
                var windowOpened = 0
                let commandsInstall = { opener.install { _ in commandsOpened += 1 } }
                let windowInstall = { opener.install { _ in windowOpened += 1 } }
                if urlRequest {
                    opener.requestWindowForQueuedURLs(hasLiveWindows: false, hasPendingURLs: true)
                } else {
                    opener.requestMainWindowFromDock()
                }
                if commandsFirst {
                    commandsInstall()
                    windowInstall()
                } else {
                    windowInstall()
                    commandsInstall()
                }
                XCTAssertEqual(commandsOpened, commandsFirst ? 1 : 0)
                XCTAssertEqual(windowOpened, commandsFirst ? 0 : 1)
            }
        }
    }

    @MainActor
    func testForwardOpenURLsPreservesOrderAndDuplicates() async throws {
        let first = try XCTUnwrap(URL(string: "repoprompt-ce://prompt?content=first"))
        let second = try XCTUnwrap(URL(string: "repoprompt://open/example"))
        var received: [URL] = []

        await AppDelegate.forwardOpenURLs([first, second, first]) { url in
            received.append(url)
        }

        XCTAssertEqual(received, [first, second, first])
    }

    func testSparkleUpdaterManagerRunsOnMainActorFromDetachedCaller() async {
        let (detachedCallerWasOnMainThread, managerRanOnMainThread) = await Task.detached {
            let detachedCallerWasOnMainThread = Thread.isMainThread
            let managerRanOnMainThread = await SparkleUpdaterManager.debugMainActorIsolationProbe()
            return (detachedCallerWasOnMainThread, managerRanOnMainThread)
        }.value

        XCTAssertFalse(detachedCallerWasOnMainThread)
        XCTAssertTrue(managerRanOnMainThread)
    }

    func testPassiveAppcastPredicateRunsOnMainActorFromDetachedCaller() async throws {
        let suiteName = "PassiveAppcastActorTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let now = Date(timeIntervalSince1970: 1234)

        let (callerWasOnMainThread, predicateWasOnMainThread) = await Task.detached {
            let callerWasOnMainThread = Thread.isMainThread
            // Leave isolation contextual: an explicit @MainActor closure would mask
            // a regression that removes the helper parameter's actor annotation.
            let predicateWasOnMainThread = await SparkleUpdaterManager.debugPerformPassiveCheckDryRun(
                check: { Thread.isMainThread },
                now: now,
                defaults: defaults
            )
            return (callerWasOnMainThread, predicateWasOnMainThread)
        }.value

        XCTAssertFalse(callerWasOnMainThread)
        XCTAssertTrue(predicateWasOnMainThread)
        XCTAssertEqual(defaults.double(forKey: SparkleUpdaterManager.debugLastCheckKey), now.timeIntervalSince1970)
    }

    func testPassiveAppcastCheckRecordsTimestampOnlyAfterSuccess() async throws {
        let suiteName = "PassiveAppcastSettlementTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let key = SparkleUpdaterManager.debugLastCheckKey
        let previousCheck = 1234.0
        let now = Date(timeIntervalSince1970: 5678)

        for succeeds in [false, true] {
            defaults.set(previousCheck, forKey: key)
            let result = await SparkleUpdaterManager.debugPerformPassiveCheckDryRun(
                check: {
                    XCTAssertEqual(defaults.double(forKey: key), previousCheck)
                    return succeeds
                },
                now: now,
                defaults: defaults
            )

            XCTAssertEqual(result, succeeds)
            XCTAssertEqual(defaults.double(forKey: key), succeeds ? now.timeIntervalSince1970 : previousCheck)
        }
    }

    func testSparkleAlphaPinIsExclusiveToMinibrain() {
        let legacy = MakeWorkReleasePolicy.productionPolicy(for: .repoPromptCE(.release))
        let minibrain = MakeWorkReleasePolicy.productionPolicy(for: .minibrainAgent(.release))
        let root = "https://raw.githubusercontent.com/make-work/agent-updates"
        XCTAssertEqual(legacy.feedURLString, "\(root)/main/stable/appcast.xml")
        XCTAssertNil(legacy.alphaFeedURLString)
        XCTAssertEqual(minibrain.feedURLString, "\(root)/minibrain-agent/stable/appcast.xml")
        XCTAssertEqual(minibrain.alphaFeedURLString, "\(root)/minibrain-agent/alpha/appcast.xml")
        XCTAssertEqual(MakeWorkReleasePolicy.production, MCPFilesystemIdentity.current.product == .minibrainAgent ? minibrain : legacy)
    }

    func testMakeWorkReleasePinsMatchInfoPlistTemplateAndArtifactPolicy() throws {
        let checkout = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let plistData = try Data(contentsOf: checkout.appendingPathComponent("AppBundle/Info.plist.template"))
        let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any])
        let artifactScript = try String(
            contentsOf: checkout.appendingPathComponent("Scripts/makework_artifact.py"),
            encoding: .utf8
        )
        let policy = MakeWorkReleasePolicy.production
        XCTAssertEqual(plist["SUFeedURL"] as? String, "__UPDATE_FEED__", "Packaging fills in the feed for the product it builds")
        XCTAssertEqual(plist["SUPublicEDKey"] as? String, policy.publicEd25519)
        XCTAssertTrue(artifactScript.contains("FEED = '\(policy.feedURLString)'"))
        XCTAssertTrue(artifactScript.contains("PUBLIC_KEY = '\(policy.publicEd25519)'"))
        XCTAssertEqual(plist["SUVerifyUpdateBeforeExtraction"] as? Bool, true)
        XCTAssertEqual(plist["SURequireSignedFeed"] as? Bool, true)
        XCTAssertEqual((plist["SUSignedFeedFailureExpirationInterval"] as? NSNumber)?.int64Value, 0)
        XCTAssertEqual(plist["SUEnableAutomaticChecks"] as? Bool, false)
        XCTAssertEqual(plist["SUAutomaticallyUpdate"] as? Bool, false)
        XCTAssertEqual(plist["SUAllowsAutomaticUpdates"] as? Bool, false)
    }

    func testCanonicalSessionLookupURLRoundTripsAndOmitsMissingWorkspace() throws {
        let workspaceID = try XCTUnwrap(UUID(uuidString: "11111111-1111-1111-1111-111111111111"))
        let sessionID = try XCTUnwrap(UUID(uuidString: "33333333-3333-3333-3333-333333333333"))
        XCTAssertNil(AgentSessionDeepLink.canonicalSessionURL(workspaceID: nil, sessionID: sessionID))
        let url = try XCTUnwrap(AgentSessionDeepLink.canonicalSessionURL(workspaceID: workspaceID, sessionID: sessionID))
        XCTAssertEqual(url.absoluteString, "\(AppDeepLinkURLScheme.canonical)://agent/session?workspace_id=\(workspaceID)&session_id=\(sessionID)")
        guard case let .route(.sessionLookup(route)) = AppDeepLinkRoute.parse(url: url) else {
            return XCTFail("Expected session lookup route")
        }
        XCTAssertEqual(route.workspaceID, workspaceID)
        XCTAssertEqual(route.sessionID, sessionID)
        XCTAssertFalse(route.opensWorkspace)
        XCTAssertNil(route.windowID)
        XCTAssertNil(route.interactionID)
    }

    func testAgentSessionDeepLinkURLRoundTripsAndRejectsInvalidScopedRoutes() throws {
        let route = try AgentSessionDeepLinkRoute(
            windowID: 7,
            workspaceID: XCTUnwrap(UUID(uuidString: "11111111-1111-1111-1111-111111111111")),
            tabID: XCTUnwrap(UUID(uuidString: "22222222-2222-2222-2222-222222222222")),
            sessionID: XCTUnwrap(UUID(uuidString: "33333333-3333-3333-3333-333333333333"))
        )

        XCTAssertEqual(route.url.scheme, AppDeepLinkURLScheme.canonical)
        XCTAssertEqual(AppDeepLinkRoute.parse(url: route.url), .route(.agentSession(route)))

        let sessionID = try XCTUnwrap(route.sessionID)
        for scheme in AppDeepLinkURLScheme.supported {
            let link = try XCTUnwrap(URL(string: "\(scheme)://agent/session?workspace_id=\(route.workspaceID.uuidString)&tab_id=\(route.tabID.uuidString)&session_id=\(sessionID.uuidString)&window_id=7"))
            XCTAssertEqual(AppDeepLinkRoute.parse(url: link), .route(.agentSession(route)), scheme)
        }

        let missingWorkspace = try XCTUnwrap(URL(string: "\(AppDeepLinkURLScheme.canonical)://agent/session?tab_id=\(route.tabID.uuidString)"))
        let malformedSession = try XCTUnwrap(URL(string: "\(AppDeepLinkURLScheme.canonical)://agent/session?workspace_id=\(route.workspaceID.uuidString)&tab_id=\(route.tabID.uuidString)&session_id=not-a-uuid"))
        let unsupportedAgentPath = try XCTUnwrap(URL(string: "\(AppDeepLinkURLScheme.canonical)://agent/other?workspace_id=\(route.workspaceID.uuidString)&tab_id=\(route.tabID.uuidString)"))

        XCTAssertEqual(AppDeepLinkRoute.parse(url: missingWorkspace), .invalidScopedRoute)
        XCTAssertEqual(AppDeepLinkRoute.parse(url: malformedSession), .invalidScopedRoute)
        XCTAssertEqual(AppDeepLinkRoute.parse(url: unsupportedAgentPath), .invalidScopedRoute)
    }

    @MainActor
    func testWorkspaceURLParsingAndSilentQueue() async throws {
        let workspace = UUID()
        let tab = UUID()
        let session = UUID()
        let base = "\(AppDeepLinkURLScheme.canonical)://workspace/open?workspace_id=\(workspace)"
        let manager = WindowStatesManager.makeForTesting(windowSessionFileURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let router = AppDeepLinkRouter(windowStatesManager: manager)
        for (suffix, expectedTab, expectedSession) in [("", nil, nil), ("&tab_id=\(tab)", tab, nil), ("&tab_id=\(tab)&session_id=\(session)", tab, session)] {
            let url = try XCTUnwrap(URL(string: base + suffix))
            guard case let .route(.workspace(route)) = AppDeepLinkRoute.parse(url: url) else { return XCTFail("Expected workspace route") }
            XCTAssertEqual(route.workspaceID, workspace)
            XCTAssertEqual(route.tabID, expectedTab)
            XCTAssertEqual(route.sessionID, expectedSession)
        }
        for suffix in ["&workspace_id=\(workspace)", "&tab_id", "&tab_id=bad", "&session_id=bad&tab_id=\(tab)"] {
            let url = try XCTUnwrap(URL(string: base + suffix))
            XCTAssertEqual(AppDeepLinkRoute.parse(url: url), .invalidWorkspaceRoute)
            await router.route(url: url)
        }
        XCTAssertTrue(manager.pendingURLs.isEmpty)
        let url = try XCTUnwrap(URL(string: base))
        let other = try XCTUnwrap(URL(string: "\(AppDeepLinkURLScheme.canonical)://workspace/open?workspace_id=\(UUID())"))
        let batch = [url, other]
        var trace = WorkspaceRevealTrace()
        XCTAssertNil(router.receiveOpenURLs(batch, trace: trace))
        let invalid = try XCTUnwrap(URL(string: base + "&tab_id=bad"))
        XCTAssertNil(router.receiveOpenURLs([invalid], trace: .init()))
        await AppDelegate.forwardOpenURLs(batch) { item in
            await router.route(url: item, preferredLegacyWindow: nil, trace: trace)
            trace.advance()
        }
        XCTAssertEqual(manager.pendingURLs, batch)
    }

    @MainActor
    func testTablessSessionURLsValidateAndQueueForMainScene() async throws {
        let workspace = UUID()
        let session = UUID()
        let interaction = UUID()
        let manager = WindowStatesManager.makeForTesting(windowSessionFileURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let router = AppDeepLinkRouter(windowStatesManager: manager)
        for scheme in AppDeepLinkURLScheme.supported {
            for endpoint in ["workspace/open", "agent/session"] {
                let base = "\(scheme)://\(endpoint)?workspace_id=\(workspace)&session_id=\(session)&window_id=23"
                let url = try XCTUnwrap(URL(string: base + "&interaction_id=\(interaction)"))
                guard case let .route(.sessionLookup(route)) = AppDeepLinkRoute.parse(url: url) else {
                    return XCTFail("Expected a session lookup route")
                }
                XCTAssertEqual(route.workspaceID, workspace)
                XCTAssertEqual(route.sessionID, session)
                XCTAssertEqual(route.windowID, 23)
                XCTAssertEqual(route.interactionID, endpoint == "agent/session" ? interaction : nil)
                await router.route(url: url)
                XCTAssertEqual(manager.pendingURLs.last, url)
                for suffix in ["&session_id=\(session)", "&workspace_id=bad", "&window_id=bad"] {
                    let invalid = try XCTUnwrap(URL(string: base + suffix))
                    XCTAssertEqual(AppDeepLinkRoute.parse(url: invalid), .invalidSessionLookupRoute)
                    await router.route(url: invalid)
                    XCTAssertEqual(manager.pendingURLs.last, url)
                }
            }
        }
        XCTAssertEqual(manager.pendingURLs.count, 2 * AppDeepLinkURLScheme.supported.count)
        let missing = try XCTUnwrap(URL(string: "\(AppDeepLinkURLScheme.canonical)://agent/session?workspace_id=\(workspace)"))
        XCTAssertEqual(AppDeepLinkRoute.parse(url: missing), .invalidScopedRoute)
        var notification = AgentSessionDeepLinkRoute(workspaceID: workspace, tabID: UUID(), sessionID: session).notificationUserInfo
        notification.removeValue(forKey: AppDeepLinkRouteUserInfoKey.tabID)
        XCTAssertNil(AppDeepLinkRoute.parse(notificationUserInfo: notification))
    }

    @MainActor
    func testWorkspaceLinkRoutingAtWindowAndChatScale() async {
        struct Window {
            let id: Int
            let activeWorkspace: Int
            let chats: [Int]
        }
        for existing in [false, true] {
            let workspace = 100
            let chats = Array(0 ..< 300)
            var windows = (0 ..< 35).map { Window(id: $0, activeWorkspace: existing && $0 == 34 ? workspace : $0, chats: chats) }
            var reads = 0
            var inspections = 0
            var opened = 0
            var focused: [Int] = []
            let clock = ContinuousClock()
            let start = clock.now
            await AppDeepLinkRouter.routeWorkspaceTarget(resolve: {
                reads += 1
                return workspace
            }, matchingWindow: {
                AppDeepLinkRouter.preferredWorkspaceWindow(windows) { window in
                    inspections += 1
                    return window.activeWorkspace == workspace ? (0, window.id, window.id) : nil
                }
            }, open: { id in
                opened += 1
                let window = Window(id: 35, activeWorkspace: id, chats: chats)
                windows.append(window)
                return window
            }, show: { window in
                XCTAssertEqual(window.activeWorkspace, workspace)
                focused.append(window.id)
            })
            XCTAssertLessThanOrEqual(start.duration(to: clock.now), .seconds(1))
            XCTAssertEqual(reads, 1)
            XCTAssertEqual(inspections, 35)
            XCTAssertEqual(opened, existing ? 0 : 1)
            XCTAssertEqual(windows.count, existing ? 35 : 36)
            XCTAssertEqual(focused, [existing ? 34 : 35])
        }
    }

    func testCanonicalAndLegacySchemesRouteOpeners() throws {
        XCTAssertFalse(AppDeepLinkURLScheme.isSupported("https"))
        XCTAssertFalse(AppDeepLinkURLScheme.isSupported(nil))
        for scheme in AppDeepLinkURLScheme.supported {
            XCTAssertTrue(AppDeepLinkURLScheme.isSupported(scheme))
            XCTAssertTrue(AppDeepLinkURLScheme.isSupported(scheme.uppercased()))
            for opener in [
                "open//Users/example/Project?workspace=Review&files=Sources/App.swift,README.md&prompt=Review%20this&focus=true&ephemeral=true",
                "open//Users/example/Project?persist=false",
                "prompt?title=Review&content=Review%20the%20selection&focus=true"
            ] {
                let url = try XCTUnwrap(URL(string: "\(scheme)://\(opener)"))
                XCTAssertEqual(AppDeepLinkRoute.parse(url: url), .route(.legacyURL(url)), url.absoluteString)
            }
        }

        let unsupportedScheme = try XCTUnwrap(URL(string: "https://open//Users/example/Project"))
        XCTAssertEqual(AppDeepLinkRoute.parse(url: unsupportedScheme), .unsupported)
    }

    @MainActor
    func testAgentSessionURLQueuesWhenNoLiveWindowsAreRegistered() async throws {
        let manager = WindowStatesManager.shared
        let originalWindows = manager.allWindows
        let originalPendingURLs = manager.pendingURLs
        manager.allWindows = []
        manager.pendingURLs = []
        defer {
            manager.allWindows = originalWindows
            manager.pendingURLs = originalPendingURLs
        }

        let route = try AgentSessionDeepLinkRoute(
            workspaceID: XCTUnwrap(UUID(uuidString: "11111111-1111-1111-1111-111111111111")),
            tabID: XCTUnwrap(UUID(uuidString: "22222222-2222-2222-2222-222222222222")),
            sessionID: XCTUnwrap(UUID(uuidString: "33333333-3333-3333-3333-333333333333"))
        )

        await AppDeepLinkRouter(windowStatesManager: manager).route(url: route.url)

        XCTAssertEqual(manager.pendingURLs, [route.url])
    }

    @MainActor
    func testInAppAgentSessionRouteReturnsResultWithoutQueueingURL() async throws {
        let manager = WindowStatesManager.shared
        let originalWindows = manager.allWindows
        let originalPendingURLs = manager.pendingURLs
        manager.allWindows = []
        manager.pendingURLs = []
        defer {
            manager.allWindows = originalWindows
            manager.pendingURLs = originalPendingURLs
        }

        let route = try AgentSessionDeepLinkRoute(
            workspaceID: XCTUnwrap(UUID(uuidString: "11111111-1111-1111-1111-111111111111")),
            tabID: XCTUnwrap(UUID(uuidString: "22222222-2222-2222-2222-222222222222")),
            sessionID: XCTUnwrap(UUID(uuidString: "33333333-3333-3333-3333-333333333333"))
        )

        let result = await AppDeepLinkRouter(windowStatesManager: manager).route(agentSession: route)

        XCTAssertEqual(result, .workspaceUnavailable)
        XCTAssertEqual(manager.pendingURLs, [])
    }

    func testAppcastParserSelectsHighestInlineVersionAndKeepsMetadata() throws {
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
            <channel>
                <item>
                    <title>Version 2.1.9</title>
                    <sparkle:shortVersionString>2.1.9</sparkle:shortVersionString>
                    <sparkle:version>319</sparkle:version>
                    <enclosure url="https://example.com/RepoPrompt-2.1.9.zip" />
                </item>
                <item>
                    <title>Tip build 320 · v2.1.20 · commit abc1234def56</title>
                    <sparkle:shortVersionString>2.1.20</sparkle:shortVersionString>
                    <sparkle:version>320</sparkle:version>
                    <pubDate>Tue, 21 Apr 2026 12:28:34 +0000</pubDate>
                    <sparkle:releaseNotesLink>https://example.com/release-notes.html</sparkle:releaseNotesLink>
                    <sparkle:minimumSystemVersion>14.0</sparkle:minimumSystemVersion>
                    <enclosure url="https://example.com/RepoPrompt-2.1.20.zip" />
                </item>
            </channel>
        </rss>
        """

        let version = try XCTUnwrap(AppcastParser().parse(data: Data(xml.utf8), context: Self.permissiveAppcastContext))

        XCTAssertEqual(version.version, "2.1.20")
        XCTAssertEqual(version.buildNumber, "320")
        XCTAssertEqual(version.title, "Tip build 320 · v2.1.20 · commit abc1234def56")
        XCTAssertEqual(AvailableUpdateNotice.shortCommitSHA(fromTipTitle: version.title), "abc1234def56")
        XCTAssertEqual(version.releaseNotesURL, "https://example.com/release-notes.html")
        XCTAssertEqual(version.downloadURL, "https://example.com/RepoPrompt-2.1.20.zip")
        XCTAssertEqual(version.minimumSystemVersion, "14.0")
        XCTAssertNotNil(version.date)
    }

    func testMakeWorkAdmissionPolicyAndCanonicalAssetPredicate() {
        let policy = MakeWorkReleasePolicy.production
        let validInfo: [String: Any] = [
            "SUFeedURL": policy.feedURLString,
            "SUPublicEDKey": policy.publicEd25519,
            "SUVerifyUpdateBeforeExtraction": kCFBooleanTrue as Any,
            "SURequireSignedFeed": kCFBooleanTrue as Any,
            "SUSignedFeedFailureExpirationInterval": NSNumber(value: 0),
            "SUEnableAutomaticChecks": kCFBooleanFalse as Any,
            "SUAutomaticallyUpdate": kCFBooleanFalse as Any,
            "SUAllowsAutomaticUpdates": kCFBooleanFalse as Any,
            "CFBundleVersion": "45"
        ]
        XCTAssertEqual(
            policy.evaluateAdmission(infoDictionary: validInfo, isMakeWorkSigned: true, isDebugBuild: false, isUnitTestProcess: false),
            .admitted(installedBuild: 45)
        )
        XCTAssertFalse(policy.evaluateAdmission(infoDictionary: validInfo, isMakeWorkSigned: true, isDebugBuild: true, isUnitTestProcess: false).isAdmitted)
        XCTAssertFalse(policy.evaluateAdmission(infoDictionary: validInfo, isMakeWorkSigned: true, isDebugBuild: false, isUnitTestProcess: true).isAdmitted)
        XCTAssertFalse(policy.evaluateAdmission(infoDictionary: validInfo, isMakeWorkSigned: false, isDebugBuild: false, isUnitTestProcess: false).isAdmitted)

        let badInfoMutations: [[String: Any]] = [
            ["SUFeedURL": "https://github.com/repoprompt/repoprompt-ce-updates/releases/latest/download/appcast.xml"],
            ["SUFeedURL": policy.feedURLString + " "],
            ["SUPublicEDKey": policy.publicEd25519 + " "],
            ["SUVerifyUpdateBeforeExtraction": kCFBooleanFalse as Any],
            ["SURequireSignedFeed": kCFBooleanFalse as Any],
            ["SUSignedFeedFailureExpirationInterval": kCFBooleanFalse as Any],
            ["SUSignedFeedFailureExpirationInterval": NSNumber(value: 0.0)],
            ["SUSignedFeedFailureExpirationInterval": NSNumber(value: 1)],
            ["SUEnableAutomaticChecks": kCFBooleanTrue as Any],
            ["SUAutomaticallyUpdate": kCFBooleanTrue as Any],
            ["SUAllowsAutomaticUpdates": kCFBooleanTrue as Any],
            ["CFBundleVersion": "0"],
            ["CFBundleVersion": "045"],
            ["CFBundleVersion": "10000"],
            ["CFBundleVersion": "45.0.0"],
            ["CFBundleVersion": "45 "]
        ]
        for mutation in badInfoMutations {
            var info = validInfo
            for (key, value) in mutation {
                info[key] = value
            }
            let result = policy.evaluateAdmission(infoDictionary: info, isMakeWorkSigned: true, isDebugBuild: false, isUnitTestProcess: false)
            XCTAssertFalse(result.isAdmitted, "Expected rejection for \(mutation)")
            XCTAssertNotNil(result.disabledReason)
        }

        XCTAssertTrue(policy.isCanonicalReleaseAssetURL(URL(string: "https://github.com/make-work/agent/releases/download/v1.10.0-b45-a1b2c3d4/MakeWork-signed.zip")))
        XCTAssertFalse(policy.isCanonicalReleaseAssetURLString("//github.com/make-work/agent/releases/download/v1.10.0-b45-a1b2c3d4/MakeWork-signed.zip"))
        let invalidAssetURLs = [
            "http://github.com/make-work/agent/releases/download/v1.10.0-b45-a1b2c3d4/MakeWork-signed.zip",
            "https://GITHUB.COM/make-work/agent/releases/download/v1.10.0-b45-a1b2c3d4/MakeWork-signed.zip",
            "https://user@github.com/make-work/agent/releases/download/v1.10.0-b45-a1b2c3d4/MakeWork-signed.zip",
            "https://github.com:443/make-work/agent/releases/download/v1.10.0-b45-a1b2c3d4/MakeWork-signed.zip",
            "https://github.com/make-work/agent-evil/releases/download/v1.10.0-b45-a1b2c3d4/MakeWork-signed.zip",
            "https://github.com/make-work/agent/releases/download/v1.10.0-b45-a1b2c3d4/MakeWork-signed.zip?x=1",
            "https://github.com/make-work/agent/releases/download/v1.10.0-b45-a1b2c3d4/MakeWork-signed.zip#frag",
            "https://github.com/make-work/agent/releases/download/v1%2E10/MakeWork-signed.zip",
            "https://github.com/make-work/agent/releases/download/a/b/MakeWork-signed.zip",
            "https://github.com/make-work/agent/releases/download/tip-abcdef123456/MakeWork-signed.zip",
            "https://github.com/make-work/agent/releases/download/TIP-1/MakeWork-signed.zip",
            "https://github.com/make-work/agent/releases/download/v1.0.0/MakeWork-signed.pkg",
            "https://github.com/make-work/agent/releases/download/deadbeef/MakeWork-signed.zip",
            "https://github.com/make-work/agent/releases/download/v1..2/MakeWork-signed.zip",
            "https://github.com/make-work/agent/releases/download/v1.lock/MakeWork-signed.zip",
            "https://github.com/make-work/agent/releases/download/HEAD/MakeWork-signed.zip",
            "//github.com/make-work/agent/releases/download/v1.10.0-b45-a1b2c3d4/MakeWork-signed.zip"
        ]
        for raw in invalidAssetURLs {
            XCTAssertFalse(policy.isCanonicalReleaseAssetURL(URL(string: raw)), "Expected rejection for \(raw)")
            XCTAssertFalse(policy.isCanonicalReleaseAssetURLString(raw), "Expected raw rejection for \(raw)")
        }
        // Scheme-relative URL resolves to canonical https:// against the production feed, so raw validation is required.
        let schemeRelative = "//github.com/make-work/agent/releases/download/v1.10.0-b45-a1b2c3d4/MakeWork-signed.zip"
        let resolvedAgainstFeed = URL(string: schemeRelative, relativeTo: URL(string: policy.feedURLString))?.absoluteURL
        XCTAssertTrue(policy.isCanonicalReleaseAssetURL(resolvedAgainstFeed))
        XCTAssertFalse(policy.isCanonicalReleaseAssetURLString(schemeRelative))
        XCTAssertFalse(policy.isCanonicalReleaseAssetURL(nil))
    }

    func testAppcastParserPrefersHighestBuildNumberForSameMarketingVersion() throws {
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
            <channel>
                <item>
                    <sparkle:shortVersionString>1.0.27</sparkle:shortVersionString>
                    <sparkle:version>28</sparkle:version>
                    <enclosure url="https://example.com/RepoPrompt-1.0.27-28.zip" />
                </item>
                <item>
                    <sparkle:shortVersionString>1.0.27</sparkle:shortVersionString>
                    <sparkle:version>412</sparkle:version>
                    <enclosure url="https://example.com/RepoPrompt-1.0.27-412.zip" />
                </item>
            </channel>
        </rss>
        """

        let version = try XCTUnwrap(AppcastParser().parse(data: Data(xml.utf8), context: Self.permissiveAppcastContext))

        XCTAssertEqual(version.version, "1.0.27")
        XCTAssertEqual(version.buildNumber, "412")
    }

    private static let permissiveAppcastContext = AppcastEligibilityContext(
        currentBuildNumber: "1",
        osVersion: SparkleBuildVersion(major: 99, minor: 0, patch: 0)
    )

    func testTipBuildVersionSortsBetweenAdjacentStableBuilds() throws {
        let currentStable = try XCTUnwrap(SparkleBuildVersion("28"))
        let tip = try XCTUnwrap(SparkleBuildVersion("28.7.95"))
        let nextStable = try XCTUnwrap(SparkleBuildVersion("29"))

        XCTAssertGreaterThan(tip, currentStable)
        XCTAssertGreaterThan(nextStable, tip)
        XCTAssertEqual(SparkleBuildVersion("28"), SparkleBuildVersion("28.0.0"))
        XCTAssertNil(SparkleBuildVersion("28.7.95.1"))
    }

    func testUpdateStatusDoesNotClaimLatestBeforeSuccessfulCheck() {
        XCTAssertEqual(
            SparkleUpdaterManager.updateStatusText(availableUpdate: nil, checkState: .notChecked),
            "Updates have not been checked yet"
        )
        XCTAssertEqual(
            SparkleUpdaterManager.updateStatusText(availableUpdate: nil, checkState: .failed),
            "Unable to check for updates"
        )
        XCTAssertEqual(
            SparkleUpdaterManager.updateStatusText(availableUpdate: nil, checkState: .succeeded),
            "You have the latest version"
        )
        XCTAssertEqual(SparkleUpdaterManager.updateCheckMenuTitle(checkState: .checking), "Checking for Updates…")
        XCTAssertEqual(SparkleUpdaterManager.updateCheckMenuTitle(checkState: .failed), "Check for Updates… (Last Check Failed)")
    }

    func testStableUpdateNoticeUsesBuildAndRelaunchWording() {
        let notice = AvailableUpdateNotice(
            channel: .stable, version: "1.10.0", buildNumber: " 81 ", shortCommitSHA: nil,
            date: nil, releaseNotes: nil, downloadURL: nil
        )
        XCTAssertEqual(notice.toolbarLabel, "Update to build 81")
        XCTAssertEqual(notice.availabilityStatus, "Build 81 is available")
        XCTAssertEqual(notice.menuInstallTitle, "Update & Relaunch to build 81…")
        XCTAssertEqual(notice.installButtonTitle, "Update & Relaunch to build 81…")
        XCTAssertEqual(notice.availableTooltip, "Build 81 is available — click to update and relaunch")
        XCTAssertEqual(notice.notReadyTooltip, "Build 81 is available, but updates are not ready yet")
        XCTAssertEqual(notice.accessibilityLabel, "Build 81 is available")
        XCTAssertTrue(notice.accessibilityHint.localizedCaseInsensitiveContains("relaunch"))
    }

    func testUpdateNoticeNamesTheReleaseFromItsTag() {
        func notice(_ channel: UpdateChannel, tag: String) -> AvailableUpdateNotice {
            AvailableUpdateNotice(
                channel: channel, version: "1.10.0", buildNumber: "90", shortCommitSHA: nil, date: nil, releaseNotes: nil,
                downloadURL: URL(string: "https://github.com/make-work/agent/releases/download/\(tag)/MakeWork-signed.zip")
            )
        }
        let alpha = notice(.alpha, tag: "v1.10.0-b89.2-b0e8a8b0")
        XCTAssertEqual(alpha.toolbarLabel, "Update to 89-alpha.2")
        XCTAssertEqual(alpha.availabilityStatus, "Version 89-alpha.2 is available")
        XCTAssertEqual(alpha.menuInstallTitle, "Update & Relaunch to 89-alpha.2…")
        // Promotion keeps the alpha's tag and download.
        let stable = notice(.stable, tag: "v1.10.0-b89.2-b0e8a8b0")
        XCTAssertEqual(stable.toolbarLabel, "Update to 89")
        XCTAssertEqual(stable.availabilityStatus, "Version 89 is available")
        XCTAssertEqual(stable.menuInstallTitle, "Update & Relaunch to 89…")
        // Older and custom tags name only the build.
        for tag in ["v1.10.0-b88-b0e8a8b0", "v1.10.0"] {
            XCTAssertEqual(notice(.alpha, tag: tag).toolbarLabel, "Update to alpha build 90")
        }
    }

    func testTipAndMissingBuildLabelsDoNotFallBackToMarketingVersions() {
        func notice(_ channel: UpdateChannel, _ build: String?) -> AvailableUpdateNotice {
            AvailableUpdateNotice(
                channel: channel, version: "1.10.0", buildNumber: build, shortCommitSHA: "abcdef1",
                date: nil, releaseNotes: nil, downloadURL: nil
            )
        }
        let tip = notice(.tip, "81")
        XCTAssertEqual(tip.toolbarLabel, "Tip build 81")
        XCTAssertEqual(tip.menuInstallTitle, "Install Tip Build 81…")
        XCTAssertEqual(tip.availabilityStatus, "Tip build 81 is available")
        XCTAssertEqual(notice(.tip, nil).toolbarLabel, "Tip update")
        XCTAssertEqual(notice(.stable, " ").toolbarLabel, "Update")
        XCTAssertEqual(notice(.stable, nil).installButtonTitle, "Update & Relaunch…")
    }

    @MainActor
    func testSparkleUpToDateDialogUsesInstalledBuild() {
        let display = SparkleVersionDisplay()
        XCTAssertTrue(display.responds(to: NSSelectorFromString("formatBundleDisplayVersion:withBundleVersion:matchingUpdate:")))
        XCTAssertEqual(display.formatBundleDisplayVersion("1.10.0", withBundleVersion: "81", matchingUpdate: nil), "build 81")
    }

    @MainActor
    func testSparkleUpdateDialogUsesBothBuilds() {
        var installed: NSString = "1.10.0"
        let available = SparkleVersionDisplay.apply(
            availableBuild: "82", installedBuild: "81", toInstalledDisplayVersion: &installed
        )
        XCTAssertEqual(available, "build 82")
        XCTAssertEqual(installed, "build 81")
    }

    @MainActor
    func testSparkleDialogUsesReleaseNamesAndInstalledRelease() {
        func url(_ tag: String) -> URL {
            URL(string: "https://github.com/make-work/agent/releases/download/\(tag)/MakeWork-signed.zip")!
        }
        var installed: NSString = "1.10.0"
        let alphaAddress = url("v1.10.0-b92.1-b0e8a8b0")
        let alpha = SparkleVersionDisplay.apply(
            availableBuild: "93", channel: .alpha, availableDownloadURL: alphaAddress,
            installedBuild: "92", installedRelease: "91", toInstalledDisplayVersion: &installed
        )
        XCTAssertEqual(alpha, "92-alpha.1")
        XCTAssertEqual(installed, "91")

        let stable = SparkleVersionDisplay.apply(
            availableBuild: "93", channel: .stable, availableDownloadURL: alphaAddress,
            installedBuild: "92", installedRelease: nil, toInstalledDisplayVersion: &installed
        )
        XCTAssertEqual(stable, "92")
        XCTAssertEqual(installed, "build 92")

        let bareAddress = url("v1.10.0-b93-b0e8a8b0")
        let bareAlpha = SparkleVersionDisplay.apply(
            availableBuild: "93", channel: .alpha, availableDownloadURL: bareAddress,
            installedBuild: "92", installedRelease: "  ", toInstalledDisplayVersion: &installed
        )
        XCTAssertEqual(bareAlpha, "alpha build 93")
        XCTAssertEqual(installed, "build 92")

        let bareStable = SparkleVersionDisplay.apply(
            availableBuild: "93", channel: .stable, availableDownloadURL: bareAddress,
            installedBuild: "92", installedRelease: "91", toInstalledDisplayVersion: &installed
        )
        XCTAssertEqual(bareStable, "build 93")
        XCTAssertEqual(installed, "91")

        XCTAssertEqual(SparkleVersionDisplay.installedLabel(bundleVersion: "92", release: "91"), "91")
        XCTAssertEqual(SparkleVersionDisplay.installedLabel(bundleVersion: "92", release: nil), "build 92")
    }

    @MainActor
    func testCleanCorruptPreferencesDoesNotWriteWhenUnadmitted() throws {
        let suiteName = "SparkleAdmissionCleanPrefsTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.set(123, forKey: "SUSkippedVersion")
        SparkleUpdaterManager.cleanCorruptPreferences(admitted: false, defaults: defaults)
        XCTAssertEqual(defaults.object(forKey: "SUSkippedVersion") as? Int, 123)

        SparkleUpdaterManager.cleanCorruptPreferences(admitted: true, defaults: defaults)
        XCTAssertNil(defaults.object(forKey: "SUSkippedVersion"))
    }

    private static let alphaPreferenceKey = "RepoPromptIncludeAlphaReleases"

    @MainActor
    func testSparkleFrameworkEndToEndSignedFeedAdmissionAndLifecycle() async throws {
        let harness = try SparkleFrameworkTestHarness()
        defer { harness.cleanup() }

        // 1. Unadmitted manager writes no preferences and never calls the feed.
        let unadmittedSuite = "SparkleUnadmitted-\(UUID().uuidString)"
        let unadmittedDefaults = try XCTUnwrap(UserDefaults(suiteName: unadmittedSuite))
        defer { unadmittedDefaults.removePersistentDomain(forName: unadmittedSuite) }
        unadmittedDefaults.set(true, forKey: "SUEnableAutomaticChecks")
        unadmittedDefaults.set(true, forKey: Self.alphaPreferenceKey)
        unadmittedDefaults.set("tip", forKey: IdentityTransitionDiagnostics.updateChannelUserDefaultsKey)
        let unadmittedDelegate = SparkleUpdateFeedDelegate(policy: harness.policy)
        let unadmittedUpdater = SparkleUpdaterType(
            hostBundle: harness.bundle,
            applicationBundle: harness.bundle,
            userDriver: harness.userDriver,
            delegate: unadmittedDelegate
        )
        let unadmittedManager = SparkleUpdaterManager(
            updater: unadmittedUpdater,
            feedDelegate: unadmittedDelegate,
            policy: harness.policy,
            admission: .rejected("Debug disabled"),
            defaults: unadmittedDefaults,
            launchCheckDelay: nil
        )
        unadmittedManager.startUpdater()
        unadmittedManager.automaticallyChecksForUpdates = true
        XCTAssertFalse(unadmittedManager.canChangeUpdateChannel)
        XCTAssertFalse(unadmittedManager.includeAlphaReleases)
        unadmittedManager.includeAlphaReleases = true
        XCTAssertFalse(unadmittedManager.includeAlphaReleases)
        unadmittedManager.includeAlphaReleases = false
        XCTAssertTrue(unadmittedDefaults.bool(forKey: Self.alphaPreferenceKey))
        XCTAssertTrue(unadmittedDelegate.allowedChannels(for: unadmittedUpdater).isEmpty)
        unadmittedManager.checkForUpdates(silent: true)
        unadmittedManager.checkForUpdates(silent: false)
        XCTAssertFalse(unadmittedManager.sparkleConfigurationValid)
        XCTAssertFalse(unadmittedManager.automaticallyChecksForUpdates)
        XCTAssertEqual(unadmittedManager.updatesDisabledMessage, "Debug disabled")
        XCTAssertNil(unadmittedDefaults.object(forKey: SparkleUpdaterManager.debugPassiveAppcastChecksKey))
        XCTAssertNil(unadmittedDefaults.object(forKey: SparkleUpdaterManager.debugLastCheckKey))
        XCTAssertEqual(unadmittedDefaults.object(forKey: "SUEnableAutomaticChecks") as? Bool, true)
        XCTAssertEqual(harness.server.requestCount, 0)
        XCTAssertEqual(unadmittedDelegate.feedURLString(for: unadmittedUpdater), harness.policy.feedURLString)

        // 2. Admitted manager ignores stale Tip / SUFeedURL defaults, disables Sparkle scheduling,
        // rejects automatic background work, and discovers a valid signed Release update.
        harness.defaults.set("tip", forKey: IdentityTransitionDiagnostics.updateChannelUserDefaultsKey)
        harness.defaults.set("https://evil.test/appcast.xml", forKey: "SUFeedURL")
        harness.defaults.set(true, forKey: "SUEnableAutomaticChecks")
        harness.defaults.set(true, forKey: "SUAutomaticallyUpdate")
        // Synchronous no-op start releases reservation immediately without wedging.
        var simulateNoOp = true
        let manager = harness.makeManager { updater in
            if !simulateNoOp {
                updater.checkForUpdateInformation()
            }
        }
        XCTAssertEqual(manager.updateChannel, .stable)
        XCTAssertFalse(manager.includeAlphaReleases)
        XCTAssertTrue(harness.delegate.allowedChannels(for: harness.updater).isEmpty)
        XCTAssertTrue(manager.automaticallyChecksForUpdates)
        XCTAssertFalse(harness.defaults.bool(forKey: "SUEnableAutomaticChecks"))
        XCTAssertFalse(harness.defaults.bool(forKey: "SUAutomaticallyUpdate"))

        // Before startUpdater(), checks are no-ops and do not wedge.
        XCTAssertFalse(manager.performPassiveProbe())
        XCTAssertFalse(manager.beginInteractiveCheck())

        manager.startUpdater()
        XCTAssertTrue(manager.canInstallAvailableUpdate)
        XCTAssertThrowsError(try harness.delegate.updater(harness.updater, mayPerform: .updatesInBackground))
        XCTAssertThrowsError(try harness.delegate.updater(harness.updater, mayPerform: .updateInformation))

        // No-op start (Sparkle returns without starting a session) releases reservation immediately.
        XCTAssertFalse(manager.performPassiveProbe())
        XCTAssertFalse(harness.updater.sessionInProgress)
        XCTAssertEqual(manager.appcastCheckState, .notChecked)
        XCTAssertTrue(manager.canInitiateUpdateCheck)
        simulateNoOp = false

        // Activation right after launch is throttled by the launch anchor (no duplicate fetch).
        manager.performActivationUpdateCheckIfNeeded(now: harness.now)
        XCTAssertEqual(harness.server.requestCount, 0)

        let firstNow = Date(timeIntervalSince1970: 2_000_000)
        harness.now = firstNow
        harness.server.nextBody = harness.signedFeed(items: [harness.releaseItemXML(build: 46, marketing: "1.10.1")])
        XCTAssertTrue(manager.performPassiveProbe())
        try await harness.waitUntil { !harness.updater.sessionInProgress && manager.appcastCheckState == .succeeded }
        XCTAssertEqual(harness.server.requestPaths, ["/stable/appcast.xml"])
        XCTAssertEqual(manager.availableUpdate?.channel, .stable)
        XCTAssertEqual(manager.availableUpdate?.buildNumber, "46")
        XCTAssertEqual(manager.availableUpdate?.version, "1.10.1")
        XCTAssertEqual(harness.defaults.double(forKey: SparkleUpdaterManager.debugLastCheckKey), firstNow.timeIntervalSince1970)

        // 3. Real Sparkle.framework 2.9.2 zero-expiration unsigned-feed proof + positive control:
        // First, let a positive-control harness (SUSignedFeedFailureExpirationInterval = 1) record Sparkle's exact
        // failed-signing date key in Bundle.main's defaults (SUInitialFailedFeedSigningValidationDate_<bundleID>),
        // backdate that key past expiry, and prove Sparkle falls back to didFinishLoadingAppcast(.failed)
        // when the interval is nonzero.
        let positiveControl = try SparkleFrameworkTestHarness(installedBuild: 45, signedFeedFailureExpirationInterval: 1)
        defer { positiveControl.cleanup() }
        let controlManager = positiveControl.makeManager()
        positiveControl.installDelegateObserver()
        controlManager.startUpdater()
        let controlUnsignedFeed = positiveControl.unsignedFeed(items: [positiveControl.releaseItemXML(build: 47, marketing: "1.10.2")])
        positiveControl.server.nextBody = controlUnsignedFeed
        XCTAssertTrue(controlManager.performPassiveProbe())
        try await positiveControl.waitUntil { !positiveControl.updater.sessionInProgress && controlManager.appcastCheckState == .failed }
        XCTAssertEqual(positiveControl.loadedAppcastCount, 0)
        let controlFirstError = try XCTUnwrap(positiveControl.lastCycleError as NSError?)
        XCTAssertEqual(controlFirstError.domain, debugSparkleErrorDomain)
        XCTAssertEqual(controlFirstError.code, debugSparkleAppcastParseErrorCode)
        XCTAssertNotNil(
            UserDefaults.standard.object(forKey: positiveControl.signedFeedFailureDateKey) as? Date,
            "Expected Sparkle to record its initial failed signing validation date key"
        )
        let expiredDate = Date(timeIntervalSince1970: 1)
        UserDefaults.standard.set(expiredDate, forKey: positiveControl.signedFeedFailureDateKey)
        XCTAssertTrue(controlManager.performPassiveProbe())
        try await positiveControl.waitUntil { !positiveControl.updater.sessionInProgress && controlManager.appcastCheckState == .failed }
        XCTAssertEqual(positiveControl.loadedAppcastCount, 1)
        XCTAssertEqual(positiveControl.lastLoadedSigningStatus, .failed)
        XCTAssertNil(controlManager.availableUpdate)

        // Now seed the exact same expired signing-failure key format into the zero-expiration harness and prove
        // SUSignedFeedFailureExpirationInterval = 0 still fails inside Sparkle with SUSparkleErrorDomain /
        // SUAppcastParseError BEFORE didFinishLoadingAppcast or shouldProceedWithUpdate is called.
        harness.installDelegateObserver()
        UserDefaults.standard.set(expiredDate, forKey: harness.signedFeedFailureDateKey)
        harness.now = firstNow.addingTimeInterval(4000)
        let unsignedFeed = harness.unsignedFeed(items: [harness.releaseItemXML(build: 47, marketing: "1.10.2")])
        harness.server.nextBody = unsignedFeed
        XCTAssertTrue(manager.performPassiveProbe())
        try await harness.waitUntil { !harness.updater.sessionInProgress && manager.appcastCheckState == .failed }
        XCTAssertEqual(harness.loadedAppcastCount, 0)
        XCTAssertEqual(harness.shouldProceedCount, 0)
        let unsignedError = try XCTUnwrap(harness.lastCycleError as NSError?)
        XCTAssertEqual(unsignedError.domain, debugSparkleErrorDomain)
        XCTAssertEqual(unsignedError.code, debugSparkleAppcastParseErrorCode)
        XCTAssertEqual(manager.availableUpdate?.buildNumber, "46")
        XCTAssertEqual(harness.defaults.double(forKey: SparkleUpdaterManager.debugLastCheckKey), firstNow.timeIntervalSince1970)

        // 4a. Malformed nonempty <sparkle:channel> (Sparkle maps item.channel to nil while retaining propertiesDictionary)
        // and scheme-relative enclosure URL are both rejected via raw item properties.
        harness.server.nextBody = harness.signedFeed(items: [
            harness.releaseItemXML(build: 47, marketing: "1.10.2", extraXML: "<sparkle:channel>bad channel!</sparkle:channel>")
        ])
        XCTAssertTrue(manager.performPassiveProbe())
        try await harness.waitUntil { !harness.updater.sessionInProgress && manager.appcastCheckState == .failed }
        let badChannelItem = try XCTUnwrap(harness.lastLoadedItem)
        XCTAssertNil(badChannelItem.channel)
        XCTAssertEqual(badChannelItem.propertiesDictionary["sparkle:channel"] as? String, "bad channel!")
        XCTAssertEqual(manager.availableUpdate?.buildNumber, "46")
        XCTAssertEqual(harness.defaults.double(forKey: SparkleUpdaterManager.debugLastCheckKey), firstNow.timeIntervalSince1970)

        let schemeRelativeURL = "//github.com/make-work/agent/releases/download/v1.10.2-b47-12345678/MakeWork-signed.zip"
        harness.server.nextBody = harness.signedFeed(items: [
            harness.releaseItemXML(build: 47, marketing: "1.10.2", url: schemeRelativeURL)
        ])
        XCTAssertTrue(manager.performPassiveProbe())
        try await harness.waitUntil { !harness.updater.sessionInProgress && manager.appcastCheckState == .failed }
        let schemeRelativeItem = try XCTUnwrap(harness.lastLoadedItem)
        XCTAssertEqual(MakeWorkReleasePolicy.rawEnclosureURLString(from: schemeRelativeItem), schemeRelativeURL)
        XCTAssertEqual(manager.availableUpdate?.buildNumber, "46")
        XCTAssertEqual(harness.defaults.double(forKey: SparkleUpdaterManager.debugLastCheckKey), firstNow.timeIntervalSince1970)

        // 4b. Malformed, multi-item, empty, named-channel, package, bad URL, inferred-version,
        // dotted-build, lower-B-higher-marketing, and stale-replay signed feeds all fail closed and preserve notice 46 + timestamp.
        let rejectedSignedFeeds: [Data] = [
            harness.signedFeed(items: []),
            harness.signedFeed(items: [
                harness.releaseItemXML(build: 47, marketing: "1.10.2"),
                harness.releaseItemXML(build: 48, marketing: "1.10.3")
            ]),
            harness.signedFeed(items: [harness.releaseItemXML(build: 47, marketing: "1.10.2", extraXML: "<sparkle:channel>tip</sparkle:channel>")]),
            harness.signedFeed(items: [harness.releaseItemXML(build: 47, marketing: "1.10.2", extraXML: "<sparkle:channel>alpha</sparkle:channel>")]),
            harness.signedFeed(items: [harness.releaseItemXML(build: 47, marketing: "1.10.2", installationType: "package")]),
            harness.signedFeed(items: [harness.releaseItemXML(build: 47, marketing: "1.10.2", url: "https://github.com/make-work/agent-evil/releases/download/v1.10.2-b47-12345678/MakeWork-signed.zip")]),
            harness.signedFeed(items: [harness.releaseItemXML(build: 47, marketing: "1.10.2", includeVersionTag: false)]),
            harness.signedFeed(items: [harness.releaseItemXML(build: nil, rawVersion: "47.0.0", marketing: "1.10.2")]),
            harness.signedFeed(items: [harness.releaseItemXML(build: 45, marketing: "9.9.9")]),
            harness.signedFeed(items: [harness.releaseItemXML(build: 44, marketing: "9.9.9")])
        ]
        for badFeed in rejectedSignedFeeds {
            harness.server.nextBody = badFeed
            XCTAssertTrue(manager.performPassiveProbe())
            try await harness.waitUntil { !harness.updater.sessionInProgress && manager.appcastCheckState == .failed }
            XCTAssertEqual(manager.availableUpdate?.buildNumber, "46")
            XCTAssertEqual(harness.defaults.double(forKey: SparkleUpdaterManager.debugLastCheckKey), firstNow.timeIntervalSince1970)
        }

        // Advance verified notice to 47, then verify stale 46 replay preserves 47.
        let secondNow = firstNow.addingTimeInterval(8000)
        harness.now = secondNow
        harness.server.nextBody = harness.signedFeed(items: [harness.releaseItemXML(build: 47, marketing: "1.10.2")])
        XCTAssertTrue(manager.performPassiveProbe())
        try await harness.waitUntil { !harness.updater.sessionInProgress && manager.appcastCheckState == .succeeded }
        XCTAssertEqual(manager.availableUpdate?.buildNumber, "47")
        XCTAssertEqual(harness.defaults.double(forKey: SparkleUpdaterManager.debugLastCheckKey), secondNow.timeIntervalSince1970)

        harness.now = secondNow.addingTimeInterval(4000)
        harness.server.nextBody = harness.signedFeed(items: [harness.releaseItemXML(build: 46, marketing: "1.10.1")])
        XCTAssertTrue(manager.performPassiveProbe())
        try await harness.waitUntil { !harness.updater.sessionInProgress && manager.appcastCheckState == .failed }
        XCTAssertEqual(manager.availableUpdate?.buildNumber, "47")
        XCTAssertEqual(harness.defaults.double(forKey: SparkleUpdaterManager.debugLastCheckKey), secondNow.timeIntervalSince1970)

        // 5. Unsupported OS on signed build 48 clears notice as a verified no-update.
        let thirdNow = secondNow.addingTimeInterval(8000)
        harness.now = thirdNow
        harness.server.nextBody = harness.signedFeed(items: [harness.releaseItemXML(build: 48, marketing: "1.10.3", minOS: "99.0")])
        XCTAssertTrue(manager.performPassiveProbe())
        try await harness.waitUntil { !harness.updater.sessionInProgress && manager.appcastCheckState == .succeeded }
        XCTAssertNil(manager.availableUpdate)
        XCTAssertEqual(harness.defaults.double(forKey: SparkleUpdaterManager.debugLastCheckKey), thirdNow.timeIntervalSince1970)

        // 5b. With no outstanding offer, older stable build 44 is neutral, not a passive success.
        // Matching build 45 still verifies that the installed build is up to date.
        harness.now = thirdNow.addingTimeInterval(4000)
        harness.server.nextBody = harness.signedFeed(items: [harness.releaseItemXML(build: 44, marketing: "1.9.9")])
        XCTAssertTrue(manager.performPassiveProbe())
        try await harness.waitUntil { !harness.updater.sessionInProgress && manager.appcastCheckState == .noNewerStableBuild }
        XCTAssertEqual(manager.updateCheckMenuTitle, "Check for Updates… (No newer stable build)")
        XCTAssertEqual(manager.updateStatusText, "No newer stable build")
        XCTAssertNil(manager.availableUpdate)
        XCTAssertEqual(harness.defaults.double(forKey: SparkleUpdaterManager.debugLastCheckKey), thirdNow.timeIntervalSince1970)

        let upToDateNow = thirdNow.addingTimeInterval(5000)
        harness.now = upToDateNow
        harness.server.nextBody = harness.signedFeed(items: [harness.releaseItemXML(build: 45, marketing: "1.10.0")])
        XCTAssertTrue(manager.performPassiveProbe())
        try await harness.waitUntil { !harness.updater.sessionInProgress && manager.appcastCheckState == .succeeded }
        XCTAssertNil(manager.availableUpdate)
        XCTAssertEqual(harness.defaults.double(forKey: SparkleUpdaterManager.debugLastCheckKey), upToDateNow.timeIntervalSince1970)

        // 6. Opt-out during an in-flight probe invalidates writes while waiting for cycle completion.
        let fourthNow = upToDateNow.addingTimeInterval(8000)
        harness.now = fourthNow
        harness.server.holdNextResponse()
        harness.server.nextBody = harness.signedFeed(items: [harness.releaseItemXML(build: 49, marketing: "1.10.4")])
        XCTAssertTrue(manager.performPassiveProbe())
        try await harness.waitUntil { harness.server.isHoldingResponse }
        XCTAssertFalse(manager.performPassiveProbe())
        manager.automaticallyChecksForUpdates = false
        harness.server.releaseHeldResponse()
        try await harness.waitUntil { !harness.updater.sessionInProgress }
        XCTAssertNil(manager.availableUpdate)
        XCTAssertEqual(harness.defaults.double(forKey: SparkleUpdaterManager.debugLastCheckKey), upToDateNow.timeIntervalSince1970)

        // 7. Manual refocus keeps the session. Skipping clears both the notice and its replay guard.
        let beforeManual = harness.server.requestCount
        manager.automaticallyChecksForUpdates = true
        harness.server.nextBody = harness.signedFeed(items: [harness.releaseItemXML(build: 49, marketing: "1.10.4")])
        XCTAssertTrue(manager.beginInteractiveCheck())
        try await harness.waitUntil { harness.userDriver.pendingChoiceReply != nil }
        XCTAssertEqual(manager.availableUpdate?.buildNumber, "49")
        XCTAssertEqual(harness.server.requestPaths.dropFirst(beforeManual), ["/stable/appcast.xml"])
        let focusBefore = harness.userDriver.focusCount
        XCTAssertTrue(manager.beginInteractiveCheck())
        XCTAssertGreaterThan(harness.userDriver.focusCount, focusBefore)
        harness.userDriver.reply(.skip)
        try await harness.waitUntil { !harness.updater.sessionInProgress }
        XCTAssertNil(manager.availableUpdate)
        harness.serveRelease("45")
        try await finishSparkleCycle(harness) { XCTAssertTrue(manager.performPassiveProbe()) }
        XCTAssertEqual(manager.appcastCheckState, .succeeded, "Skipped build 49 must not block a verified no-update at build 45")
        XCTAssertEqual(harness.defaults.double(forKey: SparkleUpdaterManager.debugLastCheckKey), fourthNow.timeIntervalSince1970)
        harness.now.addTimeInterval(1) // Make any timestamp write during cancellation or a foreign callback observable.

        // 8. Interactive cancellation settles reservation without error or notice corruption.
        harness.server.holdNextResponse()
        harness.server.nextBody = harness.signedFeed(items: [harness.releaseItemXML(build: 50, marketing: "1.10.5")])
        XCTAssertTrue(manager.beginInteractiveCheck())
        try await harness.waitUntil { harness.userDriver.pendingCancellation != nil }
        harness.userDriver.cancel()
        harness.server.releaseHeldResponse()
        try await harness.waitUntil { !harness.updater.sessionInProgress }
        XCTAssertNil(manager.availableUpdate)

        // 9. Resumed / unverified / foreign callbacks never publish or count as verified probe success,
        // and Sparkle's imported restart notification constant routes only for the owning updater.
        let foreignUpdater = SparkleUpdaterType(
            hostBundle: harness.bundle,
            applicationBundle: harness.bundle,
            userDriver: harness.userDriver,
            delegate: nil
        )
        var restartNotifications = 0
        let restartToken = NotificationCenter.default.addObserver(
            forName: .appWillRestartForUpdate,
            object: nil,
            queue: .main
        ) { _ in restartNotifications += 1 }
        defer { NotificationCenter.default.removeObserver(restartToken) }
        XCTAssertEqual(
            SparkleUpdaterManager.debugSparkleWillRestartNotificationName.rawValue,
            "SUUpdaterWillRestartNotificationName"
        )
        NotificationCenter.default.post(
            name: SparkleUpdaterManager.debugSparkleWillRestartNotificationName,
            object: foreignUpdater
        )
        XCTAssertEqual(restartNotifications, 0)
        NotificationCenter.default.post(
            name: SparkleUpdaterManager.debugSparkleWillRestartNotificationName,
            object: harness.updater
        )
        XCTAssertEqual(restartNotifications, 1)

        // Direct resumed callback without didFinishLoadingAppcast / shouldProceedWithUpdate does not publish or write timestamp.
        let unverifiedItem = SparkleAppcastItemType.empty()
        harness.delegate.updater(harness.updater, didFindValidUpdate: unverifiedItem)
        harness.delegate.updater(foreignUpdater, didFindValidUpdate: unverifiedItem)
        XCTAssertNil(manager.availableUpdate)
        XCTAssertEqual(harness.defaults.double(forKey: SparkleUpdaterManager.debugLastCheckKey), fourthNow.timeIntervalSince1970)
    }

    @MainActor
    func testSparkleAlphaPreferenceRoutesProbesAndLabelsPromotion() async throws {
        let harness = try SparkleFrameworkTestHarness(installedBuild: 99)
        defer { harness.cleanup() }

        // Recreate the manager over the same isolated defaults before starting the updater.
        harness.defaults.set("true", forKey: Self.alphaPreferenceKey)
        let preferences = harness.makeManager(installedBuild: 99)
        XCTAssertFalse(preferences.includeAlphaReleases, "Only an explicit Boolean opts in")
        preferences.includeAlphaReleases = true
        let manager = harness.makeManager(installedBuild: 99)
        harness.installDelegateObserver()
        manager.startUpdater()
        XCTAssertTrue(manager.includeAlphaReleases)
        XCTAssertEqual(harness.delegate.allowedChannels(for: harness.updater), ["alpha"])
        XCTAssertFalse(harness.updater.automaticallyDownloadsUpdates)
        XCTAssertTrue(harness.server.requestPaths.isEmpty)

        // Same neutral asset and numeric build across promotion; titles deliberately claim the opposite.
        let recommendations: [(UpdateChannel, String, String)] = [
            (.alpha, "Stable build 7", "alpha build 100"), (.stable, "Alpha build 999", "build 100")
        ]
        for (channel, title, label) in recommendations {
            harness.serveRelease("100", channel: channel == .alpha ? "alpha" : nil, title: title)
            try await finishSparkleCycle(harness) { manager.checkForUpdates(silent: true) }
            let notice = try XCTUnwrap(manager.availableUpdate)
            XCTAssertEqual(notice.channel, channel)
            XCTAssertEqual(notice.buildNumber, "100")
            XCTAssertEqual(notice.toolbarLabel, "Update to \(label)")
            XCTAssertEqual(notice.menuInstallTitle, "Update & Relaunch to \(label)…")
            XCTAssertEqual(manager.updateStatusText, channel == .alpha ? "Alpha build 100 is available" : "Build 100 is available")
            XCTAssertEqual(notice.accessibilityLabel, manager.updateStatusText)
            XCTAssertTrue(manager.includeAlphaReleases, "Promotion must not change the feed preference")
            XCTAssertNil(harness.userDriver.pendingChoiceReply)

            var installed: NSString = "1.10.0"
            let native = try SparkleVersionDisplay().formatUpdateVersion(
                fromUpdate: XCTUnwrap(harness.lastLoadedItem),
                andBundleDisplayVersion: &installed, withBundleVersion: "99"
            )
            XCTAssertEqual(native, label)
            XCTAssertEqual(installed, "build 99")
        }
        XCTAssertEqual(harness.server.requestPaths, ["/alpha/appcast.xml", "/alpha/appcast.xml"])
    }

    @MainActor
    func testSparkleAlphaRejectsWrongChannelsAndDowngrades() async throws {
        let harness = try SparkleFrameworkTestHarness(installedBuild: 100)
        defer { harness.cleanup() }
        let manager = harness.makeManager(installedBuild: 100)
        harness.installDelegateObserver()
        manager.startUpdater()
        manager.includeAlphaReleases = true

        // A higher marketing version must not turn 99 into an upgrade from 100, even after opt-out.
        let rejected: [(String, String?)] = [
            ("101", "beta"), ("102", "Alpha"), ("103", "bad channel!"),
            ("101.1", "alpha"), ("99", "alpha"), ("99", nil)
        ]
        for (build, channel) in rejected {
            if channel == nil { manager.includeAlphaReleases = false }
            harness.serveRelease(build, channel: channel, marketing: "9.9.9")
            try await finishSparkleCycle(harness) { XCTAssertTrue(manager.performPassiveProbe()) }
            XCTAssertEqual(harness.server.requestPaths.last, channel == nil ? "/stable/appcast.xml" : "/alpha/appcast.xml")
            XCTAssertEqual(harness.lastLoadedSigningStatus, .succeeded)
            XCTAssertEqual(harness.lastLoadedItem?.versionString, build)
            let expectedState: SparkleAppcastCheckState = channel == nil ? .noNewerStableBuild : .failed
            XCTAssertEqual(manager.appcastCheckState, expectedState, "\(build) / \(channel ?? "stable")")
            XCTAssertNil(manager.availableUpdate)
            XCTAssertNil(harness.defaults.object(forKey: SparkleUpdaterManager.debugLastCheckKey))
        }
        XCTAssertEqual(harness.loadedAppcastCount, rejected.count)
    }

    @MainActor
    func testSparkleAlphaRejectsStaleOfferAfterSwitchingFeeds() async throws {
        // A promoted stable offer on the alpha feed must protect that feed, not the stable one.
        for label: String? in ["alpha", nil] {
            let harness = try SparkleFrameworkTestHarness(installedBuild: 45)
            defer { harness.cleanup() }
            let manager = harness.makeManager(installedBuild: 45)
            harness.installDelegateObserver()
            manager.startUpdater()
            manager.includeAlphaReleases = true
            harness.serveRelease("47", channel: label)
            try await finishSparkleCycle(harness) { XCTAssertTrue(manager.performPassiveProbe()) }
            XCTAssertEqual(manager.availableUpdate?.buildNumber, "47")
            XCTAssertEqual(manager.availableUpdate?.channel, label == nil ? .stable : .alpha)

            manager.includeAlphaReleases = false
            XCTAssertNil(manager.availableUpdate)
            harness.now.addTimeInterval(1)
            harness.serveRelease("46")
            try await finishSparkleCycle(harness) { XCTAssertTrue(manager.performPassiveProbe()) }
            XCTAssertEqual(manager.availableUpdate?.buildNumber, "46")
            XCTAssertEqual(manager.availableUpdate?.channel, .stable)
            let lastSuccess = harness.now.timeIntervalSince1970
            let key = SparkleUpdaterManager.debugLastCheckKey
            XCTAssertEqual(harness.defaults.double(forKey: key), lastSuccess)

            manager.includeAlphaReleases = true
            XCTAssertNil(manager.availableUpdate, "Switching back must not restore the old offer")
            harness.now.addTimeInterval(1)
            harness.serveRelease("46", channel: "alpha")
            try await finishSparkleCycle(harness) { XCTAssertTrue(manager.performPassiveProbe()) }
            XCTAssertEqual(harness.server.requestPaths, ["/alpha/appcast.xml", "/stable/appcast.xml", "/alpha/appcast.xml"])
            XCTAssertEqual(harness.lastLoadedSigningStatus, .succeeded)
            XCTAssertEqual(harness.shouldProceedCount, 3)
            XCTAssertEqual(harness.approvedCount, 2)
            XCTAssertEqual(manager.appcastCheckState, .failed)
            XCTAssertNil(manager.availableUpdate)
            XCTAssertEqual(harness.defaults.double(forKey: key), lastSuccess)
        }
    }

    @MainActor
    func testSparkleAlphaRevocationDrainsWithoutPublishing() async throws {
        let harness = try SparkleFrameworkTestHarness()
        defer { harness.cleanup() }
        let manager = harness.makeManager()
        harness.installDelegateObserver()
        manager.startUpdater()
        manager.includeAlphaReleases = true
        harness.serveRelease("46", channel: "alpha")
        try await finishSparkleCycle(harness) { manager.checkForUpdates(silent: true) }
        XCTAssertEqual(manager.availableUpdate?.channel, .alpha)
        let lastSuccess = harness.now.timeIntervalSince1970
        let key = SparkleUpdaterManager.debugLastCheckKey
        XCTAssertEqual(harness.defaults.double(forKey: key), lastSuccess)
        harness.now.addTimeInterval(1) // Distinguish a stale write without crossing the activation throttle.

        for (silent, optBackIn) in [(true, false), (true, true), (false, true)] {
            manager.includeAlphaReleases = true
            let held = expectation(description: "Alpha request reached the server")
            harness.server.holdNextResponse(held)
            // An unchannelled promotion is eligible even under Sparkle's stable filter.
            harness.serveRelease("47")
            let count = harness.server.requestCount
            let proceeds = harness.shouldProceedCount
            manager.checkForUpdates(silent: silent)
            await fulfillment(of: [held], timeout: 5)
            XCTAssertEqual(harness.server.requestPaths.last, "/alpha/appcast.xml")
            XCTAssertTrue(manager.canChangeUpdateChannel)
            for enabled in optBackIn ? [false, true] : [false] {
                manager.includeAlphaReleases = enabled
                XCTAssertEqual(manager.includeAlphaReleases, enabled)
                XCTAssertNil(manager.availableUpdate)
                XCTAssertEqual(manager.appcastCheckState, .notChecked)
                XCTAssertEqual(harness.delegate.feedURLString(for: harness.updater), harness.policy.feedURLString)
                XCTAssertTrue(harness.delegate.allowedChannels(for: harness.updater).isEmpty)
                XCTAssertThrowsError(try harness.delegate.updater(harness.updater, mayPerform: silent ? .updateInformation : .updates))
                XCTAssertFalse(manager.beginInteractiveCheck())
                XCTAssertFalse(manager.performPassiveProbe())
            }
            try await finishSparkleCycle(harness) { harness.server.releaseHeldResponse() }
            XCTAssertEqual(harness.shouldProceedCount, proceeds + 1)
            XCTAssertEqual(harness.approvedCount, 1, "Only the initial recommendation may pass the proceed gate")
            XCTAssertEqual(harness.server.requestCount, count + 1)
            XCTAssertEqual(manager.includeAlphaReleases, optBackIn)
            XCTAssertEqual(harness.delegate.allowedChannels(for: harness.updater), optBackIn ? ["alpha"] : [])
            XCTAssertNil(manager.availableUpdate)
            XCTAssertEqual(manager.appcastCheckState, .notChecked)
            XCTAssertEqual(harness.defaults.double(forKey: key), lastSuccess)
            manager.installUpdate() // A queued click on the revoked offer must not launch another check.
            XCTAssertFalse(harness.updater.sessionInProgress)
        }

        // A passive item may also be revoked after approval, just before its discovery callback.
        let found = try XCTUnwrap(harness.delegate.didFindValidUpdate)
        var revokedBuild: String?
        harness.delegate.didFindValidUpdate = { updater, item in
            revokedBuild = item.versionString
            XCTAssertTrue(manager.canChangeUpdateChannel)
            manager.includeAlphaReleases = false
            manager.includeAlphaReleases = true
            found(updater, item)
        }
        harness.serveRelease("48", channel: "alpha")
        try await finishSparkleCycle(harness) { XCTAssertTrue(manager.performPassiveProbe()) }
        XCTAssertEqual(revokedBuild, "48")
        XCTAssertNil(manager.availableUpdate)
        XCTAssertEqual(manager.appcastCheckState, .notChecked)
        XCTAssertEqual(harness.defaults.double(forKey: key), lastSuccess)
    }

    @MainActor
    func testSparkleAlphaInteractiveLockEndsOnDismissCancelAndError() async throws {
        let harness = try SparkleFrameworkTestHarness()
        defer { harness.cleanup() }
        let manager = harness.makeManager()
        manager.automaticallyChecksForUpdates = false
        manager.startUpdater()
        XCTAssertFalse(manager.performPassiveProbe())
        let proceed = try XCTUnwrap(harness.delegate.shouldProceedWithUpdate)
        harness.delegate.shouldProceedWithUpdate = { updater, item, check in
            XCTAssertTrue(manager.canChangeUpdateChannel)
            try proceed(updater, item, check)
            XCTAssertFalse(manager.canChangeUpdateChannel, "Lock before handing control to the native prompt")
        }

        let finish = try XCTUnwrap(harness.delegate.didFinishUpdateCycle)
        harness.delegate.didFinishUpdateCycle = { updater, check, error in
            XCTAssertFalse(manager.canChangeUpdateChannel, "Dismissing the prompt is not yet terminal")
            finish(updater, check, error)
        }
        let endings: [(error: Error?, state: SparkleAppcastCheckState)] = [
            (nil, .succeeded), (URLError(.cancelled), .notChecked), (URLError(.badServerResponse), .failed)
        ]
        for (index, ending) in endings.enumerated() {
            manager.includeAlphaReleases = true
            harness.serveRelease(String(46 + index), channel: "alpha")
            let shown = expectation(description: "Explicit update choice requested")
            harness.userDriver.offerShown = shown
            manager.checkForUpdates()
            await fulfillment(of: [shown], timeout: 5)
            XCTAssertEqual(harness.server.requestPaths.last, "/alpha/appcast.xml")
            XCTAssertEqual(manager.availableUpdate?.channel, .alpha)
            XCTAssertFalse(manager.canChangeUpdateChannel)
            manager.includeAlphaReleases = false
            XCTAssertTrue(manager.includeAlphaReleases)
            XCTAssertTrue(harness.defaults.bool(forKey: Self.alphaPreferenceKey))
            try await finishSparkleCycle(harness, terminalError: ending.error) { harness.userDriver.reply(.dismiss) }
            XCTAssertEqual(manager.appcastCheckState, ending.state)
            XCTAssertTrue(manager.canChangeUpdateChannel)
            manager.includeAlphaReleases = false
            XCTAssertFalse(manager.includeAlphaReleases)
            XCTAssertFalse(harness.defaults.bool(forKey: Self.alphaPreferenceKey))
            XCTAssertNil(manager.availableUpdate)
        }
        XCTAssertEqual(harness.server.requestCount, endings.count)
        XCTAssertNil(harness.defaults.object(forKey: SparkleUpdaterManager.debugLastCheckKey))
    }

    /// Wait for the real cycle boundary. Substitute only the terminal result to exercise
    /// post-prompt cancellation/failure without ever agreeing to download or install.
    @MainActor
    private func finishSparkleCycle(
        _ harness: SparkleFrameworkTestHarness, terminalError: Error? = nil, _ action: () -> Void
    ) async throws {
        let finished = expectation(description: "Sparkle cycle finished")
        let finish = try XCTUnwrap(harness.delegate.didFinishUpdateCycle)
        harness.delegate.didFinishUpdateCycle = { updater, check, error in
            if terminalError != nil { XCTAssertNil(error) }
            finish(updater, check, terminalError ?? error)
            finished.fulfill()
        }
        defer { harness.delegate.didFinishUpdateCycle = finish }
        action()
        await fulfillment(of: [finished], timeout: 5)
    }

    @MainActor
    func testUpdateAvailableToolbarStateObserverEnablesAfterPassiveProbeAndTracksTransitions() async throws {
        XCTAssertTrue(
            SparkleUpdaterManager.canInstallAvailableUpdate(
                updaterStarted: true,
                sparkleConfigurationValid: true,
                canCheckForUpdates: true
            )
        )
        XCTAssertFalse(
            SparkleUpdaterManager.canInstallAvailableUpdate(
                updaterStarted: false,
                sparkleConfigurationValid: true,
                canCheckForUpdates: true
            )
        )
        XCTAssertFalse(
            SparkleUpdaterManager.canInstallAvailableUpdate(
                updaterStarted: true,
                sparkleConfigurationValid: false,
                canCheckForUpdates: true
            )
        )
        XCTAssertFalse(
            SparkleUpdaterManager.canInstallAvailableUpdate(
                updaterStarted: true,
                sparkleConfigurationValid: true,
                canCheckForUpdates: false
            )
        )

        let harness = try SparkleFrameworkTestHarness(installedBuild: 62)
        defer { harness.cleanup() }

        let manager = harness.makeManager(installedBuild: 62)
        let observer = UpdateAvailableToolbarStateObserver(sparkleManager: manager)
        XCTAssertEqual(observer.snapshot, .hidden)

        // Before startUpdater(), updaterStarted is false so install remains disabled even if canCheckForUpdates is toggled.
        manager.canCheckForUpdates = true
        XCTAssertFalse(manager.canInstallAvailableUpdate)

        manager.startUpdater()
        XCTAssertTrue(manager.updaterStarted)
        XCTAssertTrue(manager.canInstallAvailableUpdate)

        // Reproduce the live passive-probe race: availableUpdate is published while canCheckForUpdates == false,
        // then canCheckForUpdates flips false -> true as the probe finishes.
        harness.server.holdNextResponse()
        harness.server.nextBody = harness.signedFeed(items: [harness.releaseItemXML(build: 64, marketing: "1.10.0")])
        XCTAssertTrue(manager.performPassiveProbe())
        try await harness.waitUntil { harness.server.isHoldingResponse && !manager.canCheckForUpdates }
        harness.server.releaseHeldResponse()

        try await harness.waitUntil {
            !harness.updater.sessionInProgress && manager.appcastCheckState == .succeeded && manager.canCheckForUpdates
        }
        let sameMarketingNotice = try XCTUnwrap(manager.availableUpdate)
        XCTAssertEqual(sameMarketingNotice.version, "1.10.0")
        XCTAssertEqual(sameMarketingNotice.buildNumber, "64")
        XCTAssertEqual(sameMarketingNotice.toolbarLabel, "Update to build 64")

        try await harness.waitUntil {
            observer.snapshot == .available(notice: sameMarketingNotice, canPerformAction: true)
        }
        XCTAssertEqual(observer.snapshot, .available(notice: sameMarketingNotice, canPerformAction: true))

        // Flipping canCheckForUpdates false -> true must disable and re-enable the pill reliably.
        manager.canCheckForUpdates = false
        try await harness.waitUntil {
            observer.snapshot == .available(notice: sameMarketingNotice, canPerformAction: false)
        }
        XCTAssertEqual(observer.snapshot, .available(notice: sameMarketingNotice, canPerformAction: false))

        manager.canCheckForUpdates = true
        try await harness.waitUntil {
            observer.snapshot == .available(notice: sameMarketingNotice, canPerformAction: true)
        }
        XCTAssertEqual(observer.snapshot, .available(notice: sameMarketingNotice, canPerformAction: true))

        // A marketing version change must leave the build visible.
        harness.server.nextBody = harness.signedFeed(items: [harness.releaseItemXML(build: 65, marketing: "1.11.0")])
        XCTAssertTrue(manager.performPassiveProbe())
        try await harness.waitUntil {
            !harness.updater.sessionInProgress && manager.availableUpdate?.buildNumber == "65" && manager.canCheckForUpdates
        }
        let newerMarketingNotice = try XCTUnwrap(manager.availableUpdate)
        XCTAssertEqual(newerMarketingNotice.toolbarLabel, "Update to build 65")
        try await harness.waitUntil {
            observer.snapshot == .available(notice: newerMarketingNotice, canPerformAction: true)
        }
        XCTAssertEqual(observer.snapshot, .available(notice: newerMarketingNotice, canPerformAction: true))

        // Clearing availableUpdate returns the pill to .hidden.
        harness.server.nextBody = harness.signedFeed(items: [harness.releaseItemXML(build: 66, marketing: "1.12.0", minOS: "99.0")])
        XCTAssertTrue(manager.performPassiveProbe())
        try await harness.waitUntil {
            !harness.updater.sessionInProgress && manager.availableUpdate == nil
        }
        try await harness.waitUntil { observer.snapshot == .hidden }
        XCTAssertEqual(observer.snapshot, .hidden)
    }
}

@MainActor
final class TestSparkleUserDriver: NSObject, SparkleUserDriverProtocol {
    var focusCount = 0
    var pendingChoiceReply: ((SparkleUserUpdateChoiceType) -> Void)?
    var pendingCancellation: (() -> Void)?
    var offerShown: XCTestExpectation?

    func reply(_ choice: SparkleUserUpdateChoiceType) {
        let handler = pendingChoiceReply
        pendingChoiceReply = nil
        handler?(choice)
    }

    func cancel() {
        let handler = pendingCancellation
        pendingCancellation = nil
        handler?()
    }

    func show(_ request: SparkleUpdatePermissionRequestType, reply: @escaping (SparkleUpdatePermissionResponseType) -> Void) {
        reply(SparkleUpdatePermissionResponseType(automaticUpdateChecks: false, sendSystemProfile: false))
    }

    func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) {
        pendingCancellation = cancellation
    }

    func showUpdateFound(with appcastItem: SparkleAppcastItemType, state: SparkleUserUpdateStateType, reply: @escaping (SparkleUserUpdateChoiceType) -> Void) {
        pendingCancellation = nil
        pendingChoiceReply = reply
        offerShown?.fulfill()
    }

    func showUpdateReleaseNotes(with downloadData: SparkleDownloadDataType) {}
    func showUpdateReleaseNotesFailedToDownloadWithError(_ error: Error) {}
    func showUpdateNotFoundWithError(_ error: Error, acknowledgement: @escaping () -> Void) {
        acknowledgement()
    }

    func showUpdaterError(_ error: Error, acknowledgement: @escaping () -> Void) {
        acknowledgement()
    }

    func showDownloadInitiated(cancellation: @escaping () -> Void) {
        pendingCancellation = cancellation
    }

    func showDownloadDidReceiveExpectedContentLength(_ expectedContentLength: UInt64) {}
    func showDownloadDidReceiveData(ofLength length: UInt64) {}
    func showDownloadDidStartExtractingUpdate() {}
    func showExtractionReceivedProgress(_ progress: Double) {}
    func showReady(toInstallAndRelaunch reply: @escaping (SparkleUserUpdateChoiceType) -> Void) {
        reply(.dismiss)
    }

    func showInstallingUpdate(withApplicationTerminated applicationTerminated: Bool, retryTerminatingApplication: @escaping () -> Void) {}
    func showUpdateInstalledAndRelaunched(_ relaunched: Bool, acknowledgement: @escaping () -> Void) {
        acknowledgement()
    }

    func dismissUpdateInstallation() {
        pendingCancellation = nil
        pendingChoiceReply = nil
    }

    func showUpdateInFocus() {
        focusCount += 1
    }
}

private final class LoopbackAppcastServer: @unchecked Sendable {
    private let lock = NSLock()
    private let listenFD: Int32
    private var stopped = false
    private var _requestPaths: [String] = []
    private var _nextBody = Data()
    private var _holdGate: DispatchSemaphore?
    private var _heldResponse: XCTestExpectation?
    private var _isHolding = false
    let port: UInt16

    var requestPaths: [String] {
        lock.withLock { _requestPaths }
    }

    var requestCount: Int {
        requestPaths.count
    }

    var nextBody: Data {
        get { lock.withLock { _nextBody } }
        set { lock.withLock { _nextBody = newValue } }
    }

    var isHoldingResponse: Bool {
        lock.withLock { _isHolding }
    }

    init() throws {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, Darwin.listen(fd, 8) == 0 else {
            Darwin.close(fd)
            throw POSIXError(.EIO)
        }
        var boundAddr = sockaddr_in()
        var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &boundAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &addrLen)
            }
        }
        listenFD = fd
        port = UInt16(bigEndian: boundAddr.sin_port)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.serveLoop()
        }
    }

    func holdNextResponse(_ held: XCTestExpectation? = nil) {
        lock.withLock {
            _holdGate = DispatchSemaphore(value: 0)
            _heldResponse = held
            _isHolding = false
        }
    }

    func releaseHeldResponse() {
        let gate = lock.withLock { () -> DispatchSemaphore? in
            let current = _holdGate
            _holdGate = nil
            _heldResponse = nil
            _isHolding = false
            return current
        }
        gate?.signal()
    }

    func stop() {
        releaseHeldResponse()
        lock.withLock { stopped = true }
        Darwin.shutdown(listenFD, SHUT_RDWR)
        Darwin.close(listenFD)
    }

    private func serveLoop() {
        while !lock.withLock({ stopped }) {
            let client = Darwin.accept(listenFD, nil, nil)
            guard client >= 0 else { break }
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.handle(client)
            }
        }
    }

    private func handle(_ client: Int32) {
        defer { Darwin.close(client) }
        var buffer = [UInt8](repeating: 0, count: 4096)
        var request = Data()
        while !request.contains(10), request.count < buffer.count {
            let count = Darwin.read(client, &buffer, buffer.count)
            guard count > 0 else { return }
            request.append(contentsOf: buffer.prefix(count))
        }
        let fields = String(decoding: request, as: UTF8.self).split(separator: " ", maxSplits: 2)
        guard fields.count == 3, fields[0] == "GET" else { return }
        let path = String(fields[1].prefix { $0 != "?" })
        let (body, gate, held) = lock.withLock { () -> (Data, DispatchSemaphore?, XCTestExpectation?) in
            _requestPaths.append(path)
            guard !_isHolding, let gate = _holdGate else { return (_nextBody, nil, nil) }
            _isHolding = true
            return (_nextBody, gate, _heldResponse)
        }
        held?.fulfill()
        gate?.wait()
        let header = "HTTP/1.1 200 OK\r\nContent-Type: application/xml; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        var response = Data(header.utf8)
        response.append(body)
        response.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var sent = 0
            while sent < raw.count {
                let n = Darwin.write(client, base.advanced(by: sent), raw.count - sent)
                if n <= 0 { break }
                sent += n
            }
        }
    }
}

@MainActor
private final class SparkleFrameworkTestHarness {
    let tempDir: URL
    let bundle: Bundle
    let suiteName: String
    let defaults: UserDefaults
    let signer: Curve25519.Signing.PrivateKey
    let server: LoopbackAppcastServer
    let policy: MakeWorkReleasePolicy
    let userDriver: TestSparkleUserDriver
    let delegate: SparkleUpdateFeedDelegate
    let updater: SparkleUpdaterType
    var now = Date(timeIntervalSince1970: 1_000_000)
    var loadedAppcastCount = 0
    var shouldProceedCount = 0
    var approvedCount = 0
    var lastLoadedSigningStatus: SparkleAppcastSigningStatusType?
    var lastLoadedItem: SparkleAppcastItemType?
    var lastCycleError: Error?

    init(installedBuild: Int = 45, signedFeedFailureExpirationInterval: Int = 0) throws {
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("SparkleHarness-\(UUID().uuidString)")
        let appURL = tempDir.appendingPathComponent("RepoPrompt CE.app")
        let contentsURL = appURL.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contentsURL, withIntermediateDirectories: true)

        signer = Curve25519.Signing.PrivateKey()
        let publicKeyBase64 = signer.publicKey.rawRepresentation.base64EncodedString()
        server = try LoopbackAppcastServer()
        let feedURL = "http://127.0.0.1:\(server.port)/stable/appcast.xml"
        policy = MakeWorkReleasePolicy(
            feedURLString: feedURL,
            alphaFeedURLString: "http://127.0.0.1:\(server.port)/alpha/appcast.xml",
            publicEd25519: publicKeyBase64,
            releaseDownloadPrefix: MakeWorkReleasePolicy.production.releaseDownloadPrefix,
            releaseAssetFilename: MakeWorkReleasePolicy.production.releaseAssetFilename
        )
        suiteName = "dev.minibrain.agent.test.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            throw NSError(domain: "SparkleHarness", code: 1)
        }
        self.defaults = defaults

        let plist: [String: Any] = [
            "CFBundleIdentifier": suiteName,
            "CFBundleName": "RepoPrompt CE",
            "CFBundleExecutable": "RepoPrompt",
            "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": "1.10.0",
            "CFBundleVersion": String(installedBuild),
            "LSMinimumSystemVersion": "14.0",
            "SUFeedURL": feedURL,
            "SUPublicEDKey": publicKeyBase64,
            "SUVerifyUpdateBeforeExtraction": true,
            "SURequireSignedFeed": true,
            "SUSignedFeedFailureExpirationInterval": signedFeedFailureExpirationInterval,
            "SUEnableAutomaticChecks": false,
            "SUAutomaticallyUpdate": false,
            "SUAllowsAutomaticUpdates": false
        ]
        let plistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try plistData.write(to: contentsURL.appendingPathComponent("Info.plist"))
        guard let bundle = Bundle(url: appURL) else {
            throw NSError(domain: "SparkleHarness", code: 2)
        }
        self.bundle = bundle
        userDriver = TestSparkleUserDriver()
        delegate = SparkleUpdateFeedDelegate(policy: policy)
        updater = SparkleUpdaterType(
            hostBundle: bundle,
            applicationBundle: bundle,
            userDriver: userDriver,
            delegate: delegate
        )
    }

    func installDelegateObserver() {
        loadedAppcastCount = 0
        shouldProceedCount = 0
        approvedCount = 0
        lastLoadedSigningStatus = nil
        lastLoadedItem = nil
        lastCycleError = nil
        let existingLoad = delegate.didFinishLoadingAppcast
        delegate.didFinishLoadingAppcast = { [weak self] updater, appcast in
            self?.loadedAppcastCount += 1
            self?.lastLoadedSigningStatus = appcast.signingValidationStatus
            self?.lastLoadedItem = appcast.items.first
            existingLoad?(updater, appcast)
        }
        let existingProceed = delegate.shouldProceedWithUpdate
        delegate.shouldProceedWithUpdate = { [weak self] updater, item, check in
            self?.shouldProceedCount += 1
            try existingProceed?(updater, item, check)
            self?.approvedCount += 1
        }
        let existingFinish = delegate.didFinishUpdateCycle
        delegate.didFinishUpdateCycle = { [weak self] updater, check, error in
            self?.lastCycleError = error
            existingFinish?(updater, check, error)
        }
    }

    func makeManager(
        installedBuild: Int = 45,
        invokeProbe: @escaping (SparkleUpdaterType) -> Void = { $0.checkForUpdateInformation() }
    ) -> SparkleUpdaterManager {
        SparkleUpdaterManager(
            updater: updater,
            feedDelegate: delegate,
            policy: policy,
            admission: .admitted(installedBuild: installedBuild),
            defaults: defaults,
            clock: { [unowned self] in now },
            launchCheckDelay: nil,
            invokeProbe: invokeProbe
        )
    }

    func releaseItemXML(
        build: Int?,
        rawVersion: String? = nil,
        marketing: String,
        url: String? = nil,
        minOS: String = "14.0",
        installationType: String = "application",
        includeVersionTag: Bool = true,
        title: String? = nil,
        extraXML: String = ""
    ) -> String {
        let versionString = rawVersion ?? build.map(String.init) ?? "46"
        let tag = "v\(marketing)-b\(versionString)-12345678"
        let resolvedURL = url ?? "https://github.com/make-work/agent/releases/download/\(tag)/MakeWork-signed.zip"
        let dummySignature = Data(repeating: 7, count: 64).base64EncodedString()
        let versionLine = includeVersionTag ? "<sparkle:version>\(versionString)</sparkle:version>" : ""
        let displayTitle = title ?? "Make Work Agent \(marketing) (\(versionString))"
        return """
        <item>
        <title>\(displayTitle)</title>
        <pubDate>Thu, 01 Jan 2026 00:00:00 GMT</pubDate>
        \(versionLine)
        <sparkle:shortVersionString>\(marketing)</sparkle:shortVersionString>
        <sparkle:minimumSystemVersion>\(minOS)</sparkle:minimumSystemVersion>
        \(extraXML)
        <enclosure url="\(resolvedURL)" length="12345" type="application/octet-stream" sparkle:installationType="\(installationType)" sparkle:edSignature="\(dummySignature)"/>
        </item>
        """
    }

    func serveRelease(_ build: String, channel: String? = nil, title: String? = nil, marketing: String = "1.10.0") {
        let item = releaseItemXML(
            build: nil, rawVersion: build, marketing: marketing, title: title,
            extraXML: channel.map { "<sparkle:channel>\($0)</sparkle:channel>" } ?? ""
        )
        server.nextBody = signedFeed(items: [item])
    }

    func unsignedFeed(items: [String]) -> Data {
        let body = """
        <?xml version="1.0" encoding="utf-8"?>
        <rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
        <channel><title>Make Work Agent</title>
        \(items.joined(separator: "\n"))
        </channel></rss>
        """
        return Data(body.utf8)
    }

    func signedFeed(items: [String]) -> Data {
        let prefix = unsignedFeed(items: items)
        let signature = try! signer.signature(for: prefix).base64EncodedString()
        let trailer = "<!-- sparkle-signatures:\nedSignature: \(signature)\nlength: \(prefix.count)\n-->\n"
        var signed = prefix
        signed.append(Data(trailer.utf8))
        return signed
    }

    func waitUntil(timeout: TimeInterval = 5, condition: @escaping @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() >= deadline {
                XCTFail("Timed out waiting for Sparkle test condition")
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    var signedFeedFailureDateKey: String {
        "SUInitialFailedFeedSigningValidationDate_\(suiteName)"
    }

    func cleanup() {
        server.stop()
        UserDefaults.standard.removeObject(forKey: signedFeedFailureDateKey)
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: tempDir)
    }
}

/// Throttle decision behind the activation-triggered passive appcast re-check (#110).
final class SparkleActivationUpdateCheckTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_000_000)

    func testMinimumIntervalIsAboutHourlyAndWellBelowPeriodicTimer() {
        XCTAssertEqual(SparkleUpdaterManager.activationCheckMinimumInterval, 60 * 60)
    }

    func testNeverCheckedAndNeverAttemptedChecksImmediately() {
        XCTAssertTrue(SparkleUpdaterManager.shouldPerformActivationCheck(
            lastSuccessfulCheckTimestamp: 0,
            lastAttempt: nil,
            now: now
        ))
    }

    func testRecentAttemptThrottlesEvenWithoutSuccessfulCheck() {
        // A failing feed must not be hammered on every focus change.
        XCTAssertFalse(SparkleUpdaterManager.shouldPerformActivationCheck(
            lastSuccessfulCheckTimestamp: 0,
            lastAttempt: now.addingTimeInterval(-10 * 60),
            now: now
        ))
    }

    func testRecentSuccessfulCheckThrottlesWithoutInMemoryAttempt() {
        XCTAssertFalse(SparkleUpdaterManager.shouldPerformActivationCheck(
            lastSuccessfulCheckTimestamp: now.addingTimeInterval(-30 * 60).timeIntervalSince1970,
            lastAttempt: nil,
            now: now
        ))
    }

    func testStaleCheckAndStaleAttemptAllowRecheck() {
        XCTAssertTrue(SparkleUpdaterManager.shouldPerformActivationCheck(
            lastSuccessfulCheckTimestamp: now.addingTimeInterval(-2 * 60 * 60).timeIntervalSince1970,
            lastAttempt: now.addingTimeInterval(-2 * 60 * 60),
            now: now
        ))
    }

    func testExactMinimumIntervalBoundaryAllowsRecheck() {
        let interval: TimeInterval = 600
        XCTAssertTrue(SparkleUpdaterManager.shouldPerformActivationCheck(
            lastSuccessfulCheckTimestamp: now.addingTimeInterval(-interval).timeIntervalSince1970,
            lastAttempt: now.addingTimeInterval(-interval),
            now: now,
            minimumInterval: interval
        ))
        XCTAssertFalse(SparkleUpdaterManager.shouldPerformActivationCheck(
            lastSuccessfulCheckTimestamp: now.addingTimeInterval(-interval + 1).timeIntervalSince1970,
            lastAttempt: nil,
            now: now,
            minimumInterval: interval
        ))
    }

    // MARK: - Admission and dispatch (production coordinator)

    @MainActor
    private final class EnqueueCounter {
        var count = 0
    }

    @MainActor
    private func makeCoordinator(
        interval: TimeInterval = SparkleUpdaterManager.activationCheckMinimumInterval
    ) -> (SparkleActivationCheckCoordinator, @MainActor () -> Int) {
        let counter = EnqueueCounter()
        let coordinator = SparkleActivationCheckCoordinator(minimumInterval: interval) { counter.count += 1 }
        return (coordinator, { counter.count })
    }

    private func eligible(
        inFlight: Bool = false,
        enabled: Bool = true,
        lastSuccess: TimeInterval = 0
    ) -> SparkleActivationCheckCoordinator.Eligibility {
        .init(passiveChecksEnabled: enabled, checkInFlight: inFlight, lastSuccessfulCheckTimestamp: lastSuccess)
    }

    @MainActor
    func testTwoActivationsInOneTurnEnqueueExactlyOneCheck() {
        let (coordinator, enqueued) = makeCoordinator()
        // Neither the in-flight state nor the persisted timestamp changes between these calls,
        // exactly as when the enqueued check task has not started yet.
        XCTAssertTrue(coordinator.activationDidOccur(now: now, eligibility: eligible()))
        XCTAssertFalse(coordinator.activationDidOccur(now: now, eligibility: eligible()))
        XCTAssertEqual(enqueued(), 1)
        XCTAssertEqual(coordinator.lastAttempt, now, "Admission is reserved before the check runs")
    }

    @MainActor
    func testFailedAttemptStillThrottlesUntilTheIntervalElapses() {
        let interval: TimeInterval = 600
        let (coordinator, enqueued) = makeCoordinator(interval: interval)
        XCTAssertTrue(coordinator.activationDidOccur(now: now, eligibility: eligible()))
        // The check failed: no persisted success timestamp.
        XCTAssertFalse(coordinator.activationDidOccur(now: now.addingTimeInterval(interval - 1), eligibility: eligible()))
        XCTAssertTrue(coordinator.activationDidOccur(now: now.addingTimeInterval(interval), eligibility: eligible()))
        XCTAssertEqual(enqueued(), 2)
    }

    @MainActor
    func testLaunchAndTimerAttemptsAnchorTheActivationThrottle() {
        let interval: TimeInterval = 600
        let (coordinator, enqueued) = makeCoordinator(interval: interval)
        coordinator.recordPassiveAttempt(at: now)
        XCTAssertFalse(coordinator.activationDidOccur(now: now.addingTimeInterval(60), eligibility: eligible()))
        coordinator.recordPassiveAttempt(at: now.addingTimeInterval(interval))
        XCTAssertFalse(coordinator.activationDidOccur(now: now.addingTimeInterval(interval + 60), eligibility: eligible()))
        XCTAssertEqual(enqueued(), 0)
    }

    @MainActor
    func testInFlightOrDisabledChecksAreRefusedWithoutConsumingAdmission() {
        let (coordinator, enqueued) = makeCoordinator()
        XCTAssertFalse(coordinator.activationDidOccur(now: now, eligibility: eligible(inFlight: true)))
        XCTAssertFalse(coordinator.activationDidOccur(now: now, eligibility: eligible(enabled: false)))
        XCTAssertNil(coordinator.lastAttempt, "A refused request must not anchor the throttle")
        XCTAssertEqual(enqueued(), 0)
        // Once the manual/in-flight check is gone, activation is admitted again.
        XCTAssertTrue(coordinator.activationDidOccur(now: now, eligibility: eligible()))
        XCTAssertEqual(enqueued(), 1)
    }

    @MainActor
    func testRecentPersistedSuccessRefusesActivationWithoutAnchoring() {
        let (coordinator, enqueued) = makeCoordinator()
        let recentSuccess = now.addingTimeInterval(-30 * 60).timeIntervalSince1970
        XCTAssertFalse(coordinator.activationDidOccur(now: now, eligibility: eligible(lastSuccess: recentSuccess)))
        XCTAssertNil(coordinator.lastAttempt)
        XCTAssertEqual(enqueued(), 0)
    }
}
