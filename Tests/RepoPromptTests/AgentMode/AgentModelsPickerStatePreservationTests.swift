import AppKit
import Combine
import RepoPromptAIContracts
@testable import RepoPromptApp
import RepoPromptDesignSystem
import RepoPromptSecureStorage
import RepoPromptSettingsCore
import RepoPromptShared
import SwiftUI
import XCTest

@MainActor
final class AgentModelsPickerStatePreservationTests: XCTestCase {
    func testPickerActionPreservesDirtyOverlaysAndPersistsOnlyModelSelection() async throws {
        let store = try makeStore()
        let workspaceID = UUID()
        store.setWorkspaceAgentModelsProfile(workspaceID: workspaceID, profile: profile(.gpt56SolLow))
        let window = makeWindow(store: store, workspaceID: workspaceID)
        let other = makeWindow(store: store, workspaceID: workspaceID, windowID: -575)
        await finishNotificationDelivery()
        let persistedCopy = try encoded(store.copySettings(for: workspaceID))
        let persistedChat = store.chatSettings(for: workspaceID)
        let dirty = try dirtyOverlays(window, workspaceID: workspaceID)
        let otherDirty = try dirtyOverlays(other, workspaceID: workspaceID)
        let global = store.globalAgentModelsProfile()

        var broadEvents = 0
        var scopedEvents = 0
        let broad = NotificationCenter.default.publisher(for: .recommendationsDidApply)
            .filter { $0.userInfo?[AgentModelsSettingsNotification.sourceWorkspaceIDKey] as? UUID == workspaceID }
            .sink { _ in broadEvents += 1 }
        let scoped = NotificationCenter.default.publisher(for: .agentModelsSettingsDidChange)
            .filter { ($0.object as? GlobalSettingsStore) === store }
            .filter { $0.userInfo?[AgentModelsSettingsNotification.workspaceIDKey] as? UUID == workspaceID }
            .sink { _ in scopedEvents += 1 }
        defer { broad.cancel()
            scoped.cancel()
        }

        _ = NSApplication.shared // Establish AppKit's action dispatcher; do not launch a visible app.
        let settings = AgentModelsSettingsViewModel(
            apiSettingsVM: window.api,
            workspaceID: workspaceID,
            settingsManager: window.settings,
            settingsStore: store
        )
        XCTAssertEqual(settings.editingScope, .workspace(workspaceID))
        for (index, model) in [AgentModel.gpt56SolHigh, .gpt56SolMedium].enumerated() {
            let picker = try XCTUnwrap(settings.rolePickers.first { $0.role == .explore })
            let menu = NSMenu.stableMenu(from: settings.roleModelMenuItems(for: picker, windowID: -574))
            let codexMenu = try XCTUnwrap(menu.items.first { $0.title == AgentProviderKind.codexExec.displayName }?.submenu)
            let option = try XCTUnwrap(
                AgentModelCatalog.options(for: .codexExec, availability: settings.availability, surface: .headless)
                    .first { $0.rawValue == model.rawValue }
            )
            let item = try XCTUnwrap(actionItem(titled: option.displayName, in: codexMenu))
            let owner = try XCTUnwrap(item.menu)
            XCTAssertTrue(item.isEnabled)
            owner.performActionForItem(at: owner.index(of: item))
            await finishNotificationDelivery()

            XCTAssertEqual(broadEvents, 0, "A picker action must not make windows reload everything.")
            XCTAssertEqual(scopedEvents, index + 1, "One profile publication per explicit selection")
            XCTAssertEqual(settings.profileSnapshot.mcpAgentRoleOverrides?["explore"], "codexExec:\(model.rawValue)")
            XCTAssertEqual(settings.selectedContextBuilderSelection?.modelRaw, model.rawValue)
            XCTAssertEqual(window.prompt.contextBuilderAgentModelRaw, model.rawValue)
            XCTAssertEqual(other.prompt.contextBuilderAgentModelRaw, model.rawValue)
            try assertOverlays(window, workspaceID: workspaceID, equal: dirty)
            try assertOverlays(other, workspaceID: workspaceID, equal: otherDirty)
            XCTAssertEqual(store.globalAgentModelsProfile(), global)
        }
        await store.settleDeferredProfileSavesForTermination()
        XCTAssertTrue(store.reloadFromDisk(), "Verify the actual saved profile, not only its in-memory projection.")
        let saved = store.effectiveAgentModelsProfile(workspaceID: workspaceID)
        XCTAssertEqual(saved.contextBuilderModelsByAgent?["codexExec"], AgentModel.gpt56SolMedium.rawValue)
        XCTAssertEqual(saved.mcpAgentRoleOverrides?["explore"], "codexExec:\(AgentModel.gpt56SolMedium.rawValue)")
        XCTAssertEqual(try encoded(store.copySettings(for: workspaceID)), persistedCopy)
        XCTAssertEqual(store.chatSettings(for: workspaceID), persistedChat)
    }

    func testDefaultModelsPreviews() throws {
        let base = ProcessInfo.processInfo.environment["RUNNER_TEMP"].map { URL(fileURLWithPath: $0) } ?? FileManager.default.temporaryDirectory
        let directory = base.appendingPathComponent("default-models-previews", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = try makeStore()
        let id = UUID()
        let fixture = makeWindow(store: store, workspaceID: id)
        func editorText(in view: NSView) -> [String] {
            if let editor = view as? NSTextView { return [editor.string] }
            return view.subviews.flatMap { editorText(in: $0) }
        }
        // Native detail widths after the sidebar and separator: 960 − 215 − 1, 860 − 260 − 1.
        let previews: [(String, CGFloat, CGFloat)] = [("global", 744, 700), ("workspace", 599, 620)]
        for (name, width, height) in previews {
            if name == "workspace" {
                var local = profile(.gpt56SolLow)
                local.modelGuidance = "Use a fast model for inventories.\nReserve high effort for design."
                local.mcpAgentRoleOverrides = ["explore": "codexExec:\(AgentModel.gpt56SolHigh.rawValue)"]
                store.setWorkspaceAgentModelsProfile(workspaceID: id, profile: local)
            }
            let before = store.effectiveAgentModelsProfile(workspaceID: id)
            let page = AgentModelsSettingsView(
                promptVM: fixture.prompt, apiSettingsVM: fixture.api, windowID: -574, workspaceID: id,
                workspaceName: "Design system — shared components and accessibility for desktop and mobile applications",
                settingsManager: fixture.settings
            )
            let host = NSHostingView(rootView: page.frame(width: width, height: height).background(Color(nsColor: .windowBackgroundColor)))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height), styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            host.display()
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            try png.write(to: directory.appendingPathComponent(name + ".png"))
            XCTAssertTrue(editorText(in: host).contains(before.modelGuidance ?? AgentModelsSettingsProfile.starterGuidance), name)
            XCTAssertEqual(store.effectiveAgentModelsProfile(workspaceID: id), before, name)
        }
    }

    func testMinibrainAgentModelsPageOmitsBuiltInChatGroupForBothSyncStates() throws {
        XCTAssertFalse(SettingsTab.showsBuiltInChatModelSettings(for: .minibrainAgent))
        XCTAssertTrue(SettingsTab.showsBuiltInChatModelSettings(for: .repoPromptCE))
        for query in ["chat", "chat m", "chat model"] {
            XCTAssertFalse(SettingsTab.searchResults(for: query, product: .minibrainAgent).contains(.agentModels), query)
            XCTAssertTrue(SettingsTab.searchResults(for: query, product: .repoPromptCE).contains(.agentModels), query)
        }
        XCTAssertTrue(SettingsTab.searchResults(for: "chat", product: .minibrainAgent).contains(.workflowPresets))
        XCTAssertTrue(SettingsTab.searchResults(for: "model", product: .minibrainAgent).contains(.agentModels))

        let store = try makeStore()
        let id = UUID()
        let fixture = makeWindow(store: store, workspaceID: id)
        let oracle = AIModel.gpt54Pro.rawValue
        let chat = AIModel.claude4Sonnet.rawValue
        let nextOracle = AIModel.gpt54ProXHigh.rawValue
        let base = ProcessInfo.processInfo.environment["RUNNER_TEMP"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.temporaryDirectory
        let directory = base.appendingPathComponent("agent-models-previews", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let renders: [(sync: Bool, product: MCPFilesystemIdentity.Product, name: String, width: CGFloat, scheme: ColorScheme)] = [
            (false, .minibrainAgent, "agent-off-narrow-dark", 599, .dark),
            (true, .minibrainAgent, "agent-on-wide-light", 744, .light),
            (false, .repoPromptCE, "ce-off-narrow-light", 599, .light),
            (true, .repoPromptCE, "ce-on-wide-dark", 744, .dark)
        ]

        for sync in [false, true] {
            let profile = AgentModelsSettingsProfile(
                planningModelRaw: oracle,
                preferredComposeModelRaw: sync ? oracle : chat,
                syncChatModelWithOracle: sync
            )
            store.setGlobalAgentModelsProfile(profile, contextBuilderWriteIntent: .preserveExistingOwnership)
            XCTAssertEqual(store.globalAgentModelsProfile(), profile)

            for render in renders where render.sync == sync {
                let page = AgentModelsSettingsView(
                    promptVM: fixture.prompt, apiSettingsVM: fixture.api, windowID: -574,
                    workspaceID: id,
                    workspaceName: "Design system — shared components and accessibility for desktop and mobile applications",
                    settingsManager: fixture.settings,
                    product: render.product
                )
                _ = try captureModelsPage(page, name: render.name, width: render.width, scheme: render.scheme, directory: directory) { elements in
                    let texts = elements.flatMap(self.accessibleText)
                    XCTAssertTrue(texts.contains { $0.contains("Oracle Models") }, render.name)
                    XCTAssertTrue(texts.contains { $0.contains("Add Oracle") }, render.name)
                    XCTAssertTrue(texts.contains { $0.contains("Reconciliation guidance") }, render.name)
                    if render.product == .minibrainAgent {
                        XCTAssertFalse(texts.contains { $0.lowercased().contains("built-in chat") }, render.name)
                        XCTAssertFalse(texts.contains { $0.contains("Using: Select a Built-in Chat model") }, render.name)
                    } else {
                        XCTAssertTrue(texts.contains { $0.contains("Keep Built-in Chat Model synced with Oracle Model") }, render.name)
                        if sync {
                            XCTAssertFalse(texts.contains { $0.contains("Used by RepoPrompt's built-in chat UI") }, render.name)
                        } else {
                            XCTAssertTrue(texts.contains { $0.contains("Used by RepoPrompt's built-in chat UI") }, render.name)
                            let chatName = AIModel.fromModelName(chat)?.displayName ?? chat
                            XCTAssertTrue(texts.contains { $0.contains("Using: \(chatName)") }, render.name)
                        }
                    }
                }
            }
            XCTAssertEqual(store.globalAgentModelsProfile(), profile, "Rendering must preserve legacy model and sync values")

            let editor = AgentModelsSettingsViewModel(apiSettingsVM: fixture.api, settingsStore: store, notificationCenter: NotificationCenter())
            editor.oracleModelDestination.apply(nextOracle)
            let updated = store.globalAgentModelsProfile()
            XCTAssertEqual(updated.planningModelRaw, nextOracle)
            XCTAssertEqual(updated.preferredComposeModelRaw, sync ? nextOracle : chat)
            XCTAssertEqual(updated.syncChatModelWithOracle, sync, "Choosing Oracle must not rewrite the legacy sync flag.")
        }
    }

    func testAgentModelsOracleStatesUseHonestPlaceholderAndNoDuplicateCaption() throws {
        let store = try makeStore()
        let id = UUID()
        let fixture = makeWindow(store: store, workspaceID: id)
        let fake = AIModel.codexCustom(name: "fake-oracle-choice")
        fixture.prompt.setAvailableModels([fake])
        let available: [AIModel] = [fake]
        let missingProfile = AgentModelsSettingsProfile(
            planningModelRaw: nil,
            preferredComposeModelRaw: nil,
            syncChatModelWithOracle: false
        )
        store.setGlobalAgentModelsProfile(missingProfile, contextBuilderWriteIntent: .preserveExistingOwnership)
        let editor = AgentModelsSettingsViewModel(
            apiSettingsVM: fixture.api,
            workspaceID: id,
            settingsManager: fixture.settings,
            settingsStore: store,
            notificationCenter: NotificationCenter()
        )
        let destinations = [editor.oracleModelDestination, editor.additionalOracleModelDestination(at: 0)]
        for destination in destinations {
            func displayName(_ raw: String) -> String {
                AIModelDropdown.displayName(
                    forRawValue: raw,
                    destinationID: destination.id,
                    availableModels: available,
                    customOpenRouterModels: []
                )
            }
            XCTAssertEqual(displayName(""), "Choose a model…", destination.id)
            XCTAssertEqual(displayName("  "), "Choose a model…", destination.id)
            XCTAssertEqual(displayName("legacy-oracle-model"), "Invalid Oracle model", destination.id)
            XCTAssertEqual(displayName(fake.rawValue), fake.displayName, destination.id)
            let parsed = AIModel.claude4Sonnet
            XCTAssertEqual(displayName(parsed.rawValue), parsed.displayName, destination.id)
        }

        let base = ProcessInfo.processInfo.environment["RUNNER_TEMP"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.temporaryDirectory
        let directory = base.appendingPathComponent("agent-models-previews", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let missingPage = AgentModelsSettingsView(
            promptVM: fixture.prompt, apiSettingsVM: fixture.api, windowID: -574,
            workspaceID: id, workspaceName: "Workspace", settingsManager: fixture.settings,
            product: .minibrainAgent
        )
        _ = try captureModelsPage(missingPage, name: "agent-oracle-missing-narrow-dark", width: 599, scheme: .dark, directory: directory) { elements in
            let texts = elements.flatMap(self.accessibleText)
            XCTAssertTrue(texts.contains { $0.contains("Choose a model…") })
            XCTAssertFalse(texts.contains { $0.contains("Using:") })
            XCTAssertFalse(texts.contains { $0.contains(fake.displayName) })
        }
        XCTAssertEqual(store.globalAgentModelsProfile(), missingProfile)

        let invalidProfile = AgentModelsSettingsProfile(
            planningModelRaw: "legacy-oracle-model",
            preferredComposeModelRaw: nil,
            syncChatModelWithOracle: false
        )
        store.setGlobalAgentModelsProfile(invalidProfile, contextBuilderWriteIntent: .preserveExistingOwnership)
        let invalidPage = AgentModelsSettingsView(
            promptVM: fixture.prompt, apiSettingsVM: fixture.api, windowID: -574,
            workspaceID: id, workspaceName: "Workspace", settingsManager: fixture.settings,
            product: .minibrainAgent
        )
        _ = try captureModelsPage(invalidPage, name: "agent-oracle-invalid-wide-light", width: 744, scheme: .light, directory: directory) { elements in
            let texts = elements.flatMap(self.accessibleText)
            XCTAssertTrue(texts.contains { $0.contains("Invalid Oracle model") })
            XCTAssertTrue(texts.contains { $0.contains("MCP Oracle model raw value 'legacy-oracle-model' is invalid.") })
            XCTAssertFalse(texts.contains { $0.contains("Using:") })
            XCTAssertFalse(texts.contains { $0.contains(fake.displayName) })
        }
        XCTAssertEqual(store.globalAgentModelsProfile(), invalidProfile)
    }

    func testExternalScopedUpdatesReachApplicableWindowsWithoutDiscardingOverlays() async throws {
        let store = try makeStore()
        store.setGlobalAgentModelsProfile(profile(.gpt56SolLow), contextBuilderWriteIntent: .userInitiated)
        let workspaceID = UUID()
        let unrelatedID = UUID()
        let inheritedID = UUID()
        store.setWorkspaceAgentModelsProfile(workspaceID: workspaceID, profile: profile(.gpt56SolLow))
        store.setWorkspaceAgentModelsProfile(workspaceID: unrelatedID, profile: profile(.gpt56SolLow))
        let first = makeWindow(store: store, workspaceID: workspaceID)
        let second = makeWindow(store: store, workspaceID: workspaceID)
        let unrelated = makeWindow(store: store, workspaceID: unrelatedID)
        let inherited = makeWindow(store: store, workspaceID: inheritedID)
        let windows = [(first, workspaceID), (second, workspaceID), (unrelated, unrelatedID), (inherited, inheritedID)]
        await finishNotificationDelivery()
        let dirty = try windows.map { try dirtyOverlays($0.0, workspaceID: $0.1) }

        // An external writer changes the shared authority, not either PromptVM.
        store.setWorkspaceAgentModelsProfile(workspaceID: workspaceID, profile: profile(.gpt56SolHigh))
        await finishNotificationDelivery()
        XCTAssertEqual(first.prompt.contextBuilderAgentModelRaw, AgentModel.gpt56SolHigh.rawValue)
        XCTAssertEqual(second.prompt.contextBuilderAgentModelRaw, AgentModel.gpt56SolHigh.rawValue)
        XCTAssertEqual(unrelated.prompt.contextBuilderAgentModelRaw, AgentModel.gpt56SolLow.rawValue)
        XCTAssertEqual(inherited.prompt.contextBuilderAgentModelRaw, AgentModel.gpt56SolLow.rawValue)

        store.setGlobalAgentModelsProfile(profile(.gpt56SolMedium), contextBuilderWriteIntent: .userInitiated)
        await finishNotificationDelivery()
        XCTAssertEqual(inherited.prompt.contextBuilderAgentModelRaw, AgentModel.gpt56SolMedium.rawValue)
        XCTAssertEqual(first.prompt.contextBuilderAgentModelRaw, AgentModel.gpt56SolHigh.rawValue)
        XCTAssertEqual(second.prompt.contextBuilderAgentModelRaw, AgentModel.gpt56SolHigh.rawValue)
        XCTAssertEqual(unrelated.prompt.contextBuilderAgentModelRaw, AgentModel.gpt56SolLow.rawValue)
        for (index, entry) in windows.enumerated() {
            try assertOverlays(entry.0, workspaceID: entry.1, equal: dirty[index])
        }
    }

    func testSettingsChangedOutsideTheWindowRefreshMatchingWorkspaceOnly() async throws {
        let store = try makeStore()
        let workspaceID = UUID()
        let unrelatedID = UUID()
        let first = makeWindow(store: store, workspaceID: workspaceID)
        let second = makeWindow(store: store, workspaceID: workspaceID)
        let unrelated = makeWindow(store: store, workspaceID: unrelatedID)
        await finishNotificationDelivery()
        _ = try dirtyOverlays(first, workspaceID: workspaceID)
        _ = try dirtyOverlays(second, workspaceID: workspaceID)
        let unrelatedDirty = try dirtyOverlays(unrelated, workspaceID: unrelatedID)

        var copy = store.copySettings(for: workspaceID)
        copy.fileTreeOption = .none
        store.updateCopySettings(copy)
        var chat = store.chatSettings(for: workspaceID)
        chat.fileTreeOption = .none
        chat.proFileEdits = false
        store.updateChatSettings(chat)
        NotificationCenter.default.post(
            name: .recommendationsDidApply,
            object: nil,
            userInfo: AgentModelsSettingsNotification.userInfo(scope: .workspace(workspaceID), sourceWorkspaceID: workspaceID)
        )
        await finishNotificationDelivery()

        for window in [first, second] {
            XCTAssertEqual(try encoded(window.settings.copySettings(for: workspaceID)), try encoded(copy))
            XCTAssertEqual(window.settings.chatSettings(for: workspaceID), chat)
            XCTAssertEqual(window.prompt.fileTreeOption, .none)
        }
        try assertOverlays(unrelated, workspaceID: unrelatedID, equal: unrelatedDirty)
    }

    private func accessibleText(_ element: AnyObject) -> [String] {
        let valueGetter: (() -> Any?)? = element.accessibilityValue
        let value = valueGetter?() as? String
        return [element.accessibilityLabel?(), element.accessibilityTitle?(), value]
            .compactMap(\.self).filter { !$0.isEmpty }
    }

    private func descendants(_ parent: AnyObject) -> [AnyObject] {
        (parent.accessibilityChildren?() ?? []).map { $0 as AnyObject }.flatMap { [$0] + descendants($0) }
    }

    private final class PreviewWindow: NSWindow {
        override var isKeyWindow: Bool {
            true
        }

        override var isMainWindow: Bool {
            true
        }
    }

    private func captureModelsPage(
        _ page: AgentModelsSettingsView, name: String, width: CGFloat, height: CGFloat = 1400,
        scheme: ColorScheme, directory: URL,
        inspect: (([AnyObject]) throws -> Void)? = nil
    ) throws -> Data {
        let app = NSApplication.shared
        let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previous = app.accessibilityAttributeValue(enhanced) as? Bool ?? false
        app.accessibilitySetValue(true, forAttribute: enhanced)
        defer { app.accessibilitySetValue(previous, forAttribute: enhanced) }

        let root = page.frame(width: width, height: height)
            .background(Color(nsColor: .windowBackgroundColor))
            .environment(\.colorScheme, scheme)
            .environment(\.controlActiveState, .key)
            .tint(.blue)
        let controller = NSHostingController(rootView: root)
        let host = controller.view
        let window = PreviewWindow(contentViewController: controller)
        window.appearance = NSAppearance(named: scheme == .light ? .aqua : .darkAqua)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.colorSpace = .sRGB
        window.setContentSize(NSSize(width: width, height: height))
        window.setFrameOrigin(NSPoint(x: -20000, y: -20000))
        window.displayIfNeeded()
        _ = host.accessibilityHitTest(window.convertPoint(toScreen: NSPoint(x: 16, y: 16)))
        let deadline = Date(timeIntervalSinceNow: 1)
        while inspect != nil, host.accessibilityChildren()?.isEmpty != false, Date() < deadline {
            _ = RunLoop.main.run(mode: .default, before: deadline)
        }
        host.layoutSubtreeIfNeeded()
        host.display()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try png.write(to: directory.appendingPathComponent(name + ".png"))
        try inspect?(descendants(host))
        return png
    }

    private struct Window {
        let prompt: PromptViewModel
        let settings: WindowSettingsManager
        let api: APISettingsViewModel
    }

    private func makeStore() throws -> GlobalSettingsStore {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AgentModelsPicker-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let suiteName = "AgentModelsPicker.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }
        let store = GlobalSettingsStore(defaults: defaults, fileStore: GlobalSettingsFileStore(fileURL: root.appendingPathComponent("globalSettings.json")))
        store.installApplicationEventBridge()
        return store
    }

    private func makeWindow(store: GlobalSettingsStore, workspaceID: UUID, windowID: Int = -574) -> Window {
        let keys = KeyManager(secureService: SecureKeysService(secureStorage: TestSecureStorageBackend()))
        let queries = AIQueriesService(keyManager: keys)
        let api = APISettingsViewModel(
            aiQueriesService: queries, keyManager: keys, loadStoredDataOnInit: false,
            antigravityRuntimeInstalledProvider: { false }, antigravityCLIInstalledProvider: { false },
            devinRuntimeInstalledProvider: { false }, featureSettings: store
        )
        api.isCodexConnected = true
        api.isClaudeCodeConnected = false
        api.isOpenCodeConnected = false
        api.isCursorConnected = false
        api.isGrokBuildConnected = false
        api.test_completeContextBuilderProviderValidation(verifiedProviders: [.codexExec])
        addTeardownBlock { @MainActor in api.prepareForWindowClose() }
        let files = WorkspaceFilesViewModel()
        files.setCurrentWorkspaceID(workspaceID)
        let settings = WindowSettingsManager(windowID: windowID, store: store)
        let prompt = PromptViewModel(fileManager: files, aiQueriesService: queries, apiSettingsViewModel: api, windowID: windowID, settingsManager: settings, refreshAvailableModelsOnInit: false)
        addTeardownBlock { @MainActor in prompt.cancelInitialModelRefreshForWindowClose() }
        return Window(prompt: prompt, settings: settings, api: api)
    }

    private func profile(_ model: AgentModel) -> AgentModelsSettingsProfile {
        AgentModelsSettingsProfile(contextBuilderAgentRaw: AgentProviderKind.codexExec.rawValue, contextBuilderModelsByAgent: [AgentProviderKind.codexExec.rawValue: model.rawValue])
    }

    private func dirtyOverlays(_ window: Window, workspaceID: UUID) throws -> (Data, ChatGlobalSettings) {
        var copy = window.settings.copySettings(for: workspaceID)
        copy.fileTreeOption = .files
        window.settings.updateCopySettings(copy, commit: false)
        var chat = window.settings.chatSettings(for: workspaceID)
        chat.fileTreeOption = .files
        chat.proFileEdits = true
        window.settings.updateChatSettings(chat, commit: false)
        return try (encoded(copy), chat)
    }

    private func assertOverlays(_ window: Window, workspaceID: UUID, equal expected: (Data, ChatGlobalSettings), file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(try encoded(window.settings.copySettings(for: workspaceID)), expected.0, file: file, line: line)
        XCTAssertEqual(window.settings.chatSettings(for: workspaceID), expected.1, file: file, line: line)
    }

    private func encoded(_ value: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(value)
    }

    private func actionItem(titled title: String, in menu: NSMenu) -> NSMenuItem? {
        for item in menu.items {
            if item.title == title, item.action != nil { return item }
            if let submenu = item.submenu, let match = actionItem(titled: title, in: submenu) { return match }
        }
        return nil
    }

    private func finishNotificationDelivery() async {
        // The old picker scheduled its broad post on the main queue; subscribers then
        // scheduled delivery there too. Two FIFO barriers cover both hops, without sleeps.
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                DispatchQueue.main.async { continuation.resume() }
            }
        }
    }
}

@MainActor
final class StableMenuRowOwnershipTests: XCTestCase {
    private final class Rows: ObservableObject {
        @Published var order = ["A", "B", "C", "D"]
        var frames: [String: CGRect] = [:]
        var resolved: [String] = []
    }

    private struct RowFrames: PreferenceKey {
        static let defaultValue: [String: CGRect] = [:]
        static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
            value.merge(nextValue(), uniquingKeysWith: { _, latest in latest })
        }
    }

    private struct RowList: View {
        @ObservedObject var rows: Rows

        var body: some View {
            ScrollView {
                VStack(spacing: 2) {
                    ForEach(rows.order, id: \.self) { id in
                        HStack {
                            Text(id)
                            Spacer()
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .frame(maxWidth: .infinity, minHeight: 28)
                        .background {
                            GeometryReader { proxy in
                                Color.clear.preference(
                                    key: RowFrames.self,
                                    value: [id: proxy.frame(in: .named("menuRows"))]
                                )
                            }
                        }
                        .overlay {
                            StableMenuContextRegion(anchor: StableMenuAnchor()) {
                                rows.resolved.append(id)
                                // Empty items expose every accepting region without native tracking.
                                return []
                            }
                        }
                    }
                }
                .padding(.horizontal, 8)
            }
            .coordinateSpace(name: "menuRows")
            .onPreferenceChange(RowFrames.self) { rows.frames = $0 }
        }
    }

    func testContextClickResolvesOnlyClickedRowBeforeAndAfterReorder() throws {
        _ = NSApplication.shared
        let rows = Rows()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 380, height: 220),
            styleMask: .borderless, backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: RowList(rows: rows))
        window.contentView = host
        defer { window.close() }

        for order in [["A", "B", "C", "D"], ["D", "C", "B", "A"]] {
            rows.order = order
            host.layoutSubtreeIfNeeded()
            let deadline = Date().addingTimeInterval(2)
            func layoutMatches() -> Bool {
                rows.frames.count == order.count
                    && rows.frames.sorted { $0.value.minY < $1.value.minY }.map(\.key) == order
            }
            while !layoutMatches(), Date() < deadline {
                RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
                host.layoutSubtreeIfNeeded()
            }
            XCTAssertTrue(layoutMatches(), "Displayed row geometry must settle before clicking")
            for id in order {
                let frame = try XCTUnwrap(rows.frames[id])
                XCTAssertGreaterThan(frame.height, 0)
                let point = host.convert(NSPoint(x: frame.midX, y: frame.midY), to: nil)
                for (type, flags) in [
                    (NSEvent.EventType.rightMouseDown, NSEvent.ModifierFlags()),
                    (.leftMouseDown, .control)
                ] {
                    rows.resolved = []
                    let event = try XCTUnwrap(NSEvent.mouseEvent(
                        with: type, location: point, modifierFlags: flags,
                        timestamp: ProcessInfo.processInfo.systemUptime,
                        windowNumber: window.windowNumber, context: nil,
                        eventNumber: 0, clickCount: 1, pressure: 0
                    ))
                    NSApp.sendEvent(event)
                    XCTAssertEqual(rows.resolved, [id], "Click on \(id) must not resolve another row (order \(order), \(type))")
                }
            }
        }
    }
}
