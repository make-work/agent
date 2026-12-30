import Foundation
import RepoPromptAgentRuntime
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import RepoPromptSettingsCore
import RepoPromptShared
import XCTest

#if DEBUG
    /// One step of `Scripts/upgrade_and_back.py`, which alternates two builds on the same profile.
    /// Skipped unless the environment names a folder.
    ///
    /// Everything goes through the app's own stores, without a window or a provider. The folder may be a copy of
    /// a real profile, so only IDs, counts and digests are written, never text, names or paths.
    @MainActor
    final class UpgradeAndBackTests: XCTestCase {
        private typealias Summary = [String: String]

        /// Something this step changed on purpose. A key that ends in "/" covers everything below it.
        private struct Edit: Encodable {
            let key: String
            let why: String
            /// Whether the change must show. Off for a value that can already be as wanted.
            var mustShow = true
            var removes = false
        }

        private enum Failure: Error {
            case protectedFolder, folderNotEmpty, tooFewOpenChats, notSaved(String)
        }

        func testOpensProfile() async throws {
            let environment = ProcessInfo.processInfo.environment
            guard let path = environment["UPGRADE_PROFILE"], let output = environment["UPGRADE_OUTPUT"] else {
                throw XCTSkip("Run Scripts/upgrade_and_back.py")
            }
            let step = try XCTUnwrap(environment["UPGRADE_STEP"].flatMap(Int.init))
            let folder = try Self.admittedFolder(path)
            addTeardownBlock { @MainActor in
                UserDefaults(suiteName: Stores.preferencesDomain)?.removePersistentDomain(forName: Stores.preferencesDomain)
            }

            var edits: [Edit] = []
            if step == 0 {
                try await createProfile(in: folder)
            } else {
                let stores = try await Stores(folder: folder)
                try await write(summary(of: stores), edits: [], to: "\(output)/\(step)-before.json")
                edits = try await makeEdits(in: stores, step: step)
                try await stores.close()
            }
            // Reopened, so this shows what was saved and not what was in memory.
            let stores = try await Stores(folder: folder)
            try await write(summary(of: stores), edits: edits, to: "\(output)/\(step)-after.json")
            try await stores.close()
        }

        /// Refuses the profiles of installed apps, also through a symlink.
        private nonisolated static func admittedFolder(_ path: String) throws -> URL {
            func resolved(_ url: URL) -> String {
                url.resolvingSymlinksInPath().standardizedFileURL.path.lowercased() + "/"
            }
            // The script gives this process an empty home folder, so ask for the account's own.
            guard let account = getpwuid(getuid()) else { throw Failure.protectedFolder }
            let home = URL(fileURLWithPath: String(cString: account.pointee.pw_dir), isDirectory: true)
            let folder = URL(fileURLWithPath: path, isDirectory: true)
            let support = home.appendingPathComponent("Library/Application Support")
            for name in ["Minibrain Agent", "RepoPrompt CE"] {
                let protected = resolved(support.appendingPathComponent(name))
                guard !resolved(folder).hasPrefix(protected), !protected.hasPrefix(resolved(folder)) else {
                    throw Failure.protectedFolder
                }
            }
            return folder.resolvingSymlinksInPath().standardizedFileURL
        }

        // MARK: Stores

        /// The app's stores, opened on one folder laid out like the app's own. Preferences are the exception:
        /// `Preferences.plist` in the folder stands in for the app's preference domain.
        @MainActor
        private struct Stores {
            static let preferencesDomain = "dev.minibrain.agent.upgrade-test"

            let folder: URL
            let runtime: MCPDomainRuntime
            let workspaces: DomainWorkspaceAuthorityClient
            let chats = AgentSessionDataService()
            let links: AgentSessionOversightIntentStore
            let grants: DelegationScopeStore
            let preferences: UserDefaults
            let settings: GlobalSettingsStore
            let windows: WindowSessionDiskWriter

            var workspaceRoot: URL {
                folder.appendingPathComponent("Workspaces", isDirectory: true)
            }

            var settingsFile: URL {
                folder.appendingPathComponent("Settings/globalSettings.json")
            }

            init(folder: URL) async throws {
                self.folder = folder
                let workspaceRoot = folder.appendingPathComponent("Workspaces", isDirectory: true)
                // The policy refuses any workspace whose document lies outside the folder.
                runtime = MCPDomainRuntime(configuration: .init(
                    mode: .app,
                    profileIdentifier: AppProfileLocations.current.profileIdentifier,
                    storageDirectory: folder,
                    workspaceStorageDirectory: workspaceRoot,
                    eventDirectory: folder.appendingPathComponent("Events", isDirectory: true),
                    temporaryDirectory: FileManager.default.temporaryDirectory,
                    externalReloadInterval: nil,
                    metadataPathPolicy: AppMetadataPathPolicy(locations: .current, roots: [folder])
                ))
                try await runtime.start()
                workspaces = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: 1)
                await chats.test_setWorkspaceRootOverride(workspaceRoot)

                let database = folder.appendingPathComponent("Overseer/continuity.sqlite")
                let production = OverseerContinuityRepository.production()
                links = AgentSessionOversightIntentStore(
                    fileURL: folder.appendingPathComponent(AgentSessionOversightIntentStore.filename),
                    backupsDirectoryURL: folder,
                    mode: .dormant,
                    databaseURL: database,
                    profile: production.profile,
                    legacyPolicy: production.legacyFactsPolicy
                )
                grants = DelegationScopeStore(
                    fileURL: folder.appendingPathComponent(DelegationScopeStore.filename),
                    backupsDirectoryURL: folder,
                    mode: .dormant,
                    databaseURL: database,
                    profile: production.profile,
                    legacyPolicy: .userReview
                )

                let domain = Self.preferencesDomain
                preferences = try XCTUnwrap(UserDefaults(suiteName: domain))
                preferences.removePersistentDomain(forName: domain)
                if let data = try? Data(contentsOf: Self.preferencesFile(in: folder)) {
                    let saved = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
                    preferences.setPersistentDomain(saved, forName: domain)
                    // Some stores read the standard preferences. Registered values are never saved.
                    UserDefaults.standard.register(defaults: saved)
                }
                settings = GlobalSettingsStore(
                    defaults: preferences,
                    fileStore: GlobalSettingsFileStore(fileURL: folder.appendingPathComponent("Settings/globalSettings.json"))
                )
                windows = WindowSessionDiskWriter(fileURL: folder.appendingPathComponent("windowSessions.json"))
            }

            static func preferencesFile(in folder: URL) -> URL {
                folder.appendingPathComponent("Preferences.plist")
            }

            func close() async throws {
                await links.serializationBarrier()
                let linkState = await links.saveState
                guard linkState == "saved" else { throw Failure.notSaved("links") }
                await settings.settleDeferredProfileSavesForTermination()
                guard settings.persistenceBlockReason == nil else { throw Failure.notSaved("settings") }
                let saved = preferences.persistentDomain(forName: Self.preferencesDomain) ?? [:]
                try PropertyListSerialization.data(fromPropertyList: saved, format: .xml, options: 0)
                    .write(to: Self.preferencesFile(in: folder), options: .atomic)
                preferences.removePersistentDomain(forName: Self.preferencesDomain)
                _ = await runtime.shutdown()
            }
        }

        // MARK: Summary

        private func summary(of stores: Stores) async throws -> Summary {
            var items: Summary = [:]
            let catalog = await stores.workspaces.snapshot()
            XCTAssertTrue(catalog.isBootstrapped)
            for id in catalog.unavailableWorkspaceIDs {
                items["workspace/\(id)/unavailable"] = "1"
            }
            for record in catalog.workspaces {
                let tabs = try autoreleasepool { try addWorkspace(record, to: &items) }
                guard let workspace = AgentSessionWorkspaceDescriptor(document: record.document) else { continue }
                try await addChats(of: workspace, in: stores, to: &items)
                for (tab, draft) in await UpgradeAndBackStores.unsentText(tabs: tabs, in: workspace, root: stores.workspaceRoot) {
                    items["unsent/\(tab)"] = try Self.digest(encoding: draft)
                }
            }

            if case .ready = await stores.links.loadForLaunch() {
                for link in await stores.links.allLinkIntents() {
                    items[Self.key(for: link)] = Self.digest(json: [
                        link.observerSessionID.uuidString, link.targetSessionID.uuidString, link.level.rawValue,
                        link.level.capabilities.map(\.rawValue).sorted(), link.sourceScopeID?.uuidString ?? ""
                    ] as [Any])
                }
            } else {
                items["link/unreadable"] = "1"
            }
            if case let .ready(_, grants, ended) = stores.grants.loadForLaunch() {
                for grant in grants {
                    items["grant/\(grant.id)"] = try Self.digest(encoding: grant)
                }
                for id in ended {
                    items["grant/\(id)"] = "ended"
                }
            } else {
                items["grant/unreadable"] = "1"
            }

            switch await stores.windows.loadResult(quarantineUnreadable: false) {
            case let .loaded(snapshot):
                for (index, window) in snapshot.windows.enumerated() {
                    let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(window))
                    Self.add(object, at: "window/\(index)", depth: 1, to: &items)
                }
            case .missing: break
            case .unreadable, .unsupportedVersion: items["window/unreadable"] = "1"
            }

            if stores.settings.persistenceBlockReason != nil { items["settings/unreadable"] = "1" }
            if let data = try? Data(contentsOf: stores.settingsFile) {
                try Self.add(JSONSerialization.jsonObject(with: data), at: "settings", depth: .max, to: &items)
            }
            items["settings/autoEditDefault"] = String(AgentSessionAutoEditPreference.appDefault(defaults: stores.preferences))
            for (name, value) in stores.preferences.persistentDomain(forName: Stores.preferencesDomain) ?? [:] {
                let data = try PropertyListSerialization.data(fromPropertyList: [value], format: .xml, options: 0)
                items["preference/\(Self.name(name))"] = Self.digest(data)
            }
            return items
        }

        /// Returns the IDs of the workspace's tabs.
        private func addWorkspace(_ record: DomainWorkspaceSnapshot, to items: inout Summary) throws -> [UUID] {
            let id = record.document.workspaceID
            if record.health != .writable { items["workspace/\(id)/readOnly"] = "1" }
            let object = try JSONSerialization.jsonObject(with: record.document.documentBytes)
            var tabs: [UUID] = []
            for (name, value) in try XCTUnwrap(object as? [String: Any]) {
                guard name == "composeTabs" || name == "stashedTabs", let entries = value as? [[String: Any]] else {
                    items["workspace/\(id)/\(Self.name(name))"] = Self.digest(json: value)
                    continue
                }
                for entry in entries {
                    let tab = entry["tab"] as? [String: Any] ?? entry
                    let tabID = try XCTUnwrap((tab["id"] as? String).flatMap(UUID.init))
                    tabs.append(tabID)
                    Self.add(tab, at: "tab/\(tabID)", depth: 1, to: &items)
                    items["tab/\(tabID)/place"] = "\(id) \(name)"
                    if let stashedAt = entry["stashedAt"] { items["tab/\(tabID)/stashedAt"] = Self.digest(json: stashedAt) }
                }
            }
            return tabs
        }

        private func addChats(of workspace: AgentSessionWorkspaceDescriptor, in stores: Stores, to items: inout Summary) async throws {
            for file in try await stores.chats.listAgentSessions(for: workspace) {
                let filename = file.deletingPathExtension().lastPathComponent
                let id = try XCTUnwrap(UUID(uuidString: filename.replacingOccurrences(of: "AgentSession-", with: "")))
                guard let chat = try? await stores.chats.readSavedConversation(id: id, for: workspace) else {
                    items["chat/\(id)/unreadable"] = "1"
                    continue
                }
                try autoreleasepool {
                    items["chat/\(id)/place"] = "\(workspace.id)"
                    items["chat/\(id)/messages"] = String(chat.toLiveItems().count)
                    items["chat/\(id)/autoEdit"] = String(chat.autoEditEnabled)
                    for (index, draft) in (chat.pendingComposerQueueRecovery ?? []).enumerated() {
                        items["queued/\(id)/\(index)"] = try Self.digest(encoding: draft)
                    }
                    let object = try JSONSerialization.jsonObject(with: Data(contentsOf: file))
                    var fields = try XCTUnwrap(object as? [String: Any])
                    if var transcript = fields.removeValue(forKey: "transcript") as? [String: Any] {
                        let turns = transcript.removeValue(forKey: "turns") as? [[String: Any]] ?? []
                        for (position, turn) in turns.enumerated() {
                            let turnID = try XCTUnwrap(turn["id"] as? String)
                            let key = "chat/\(id)/turn/\(turnID)"
                            let value = "\(position):\(Self.digest(json: turn))"
                            XCTAssertNil(items.updateValue(value, forKey: key), "Duplicate turn \(key)")
                        }
                        Self.add(transcript, at: "chat/\(id)/transcript", depth: 1, to: &items)
                    }
                    Self.add(fields, at: "chat/\(id)", depth: 1, to: &items)
                }
            }
        }

        private nonisolated static func add(_ value: Any, at key: String, depth: Int, to items: inout Summary) {
            guard depth > 0, let fields = value as? [String: Any], !fields.isEmpty else {
                items[key] = digest(json: value)
                return
            }
            for (field, value) in fields {
                add(value, at: "\(key)/\(name(field))", depth: depth - 1, to: &items)
            }
        }

        private nonisolated static func key(for link: AgentSessionOversightIntent) -> String {
            "link/\(link.observerSessionID)-\(link.targetSessionID)\(link.isMessages ? "-messages" : "")"
        }

        /// A field can be named after something of the user's, so names are digests too. IDs stay readable.
        private nonisolated static func name(_ field: String) -> String {
            UUID(uuidString: field)?.uuidString ?? String(DomainContentDigest.sha256(Data(field.utf8)).prefix(10))
        }

        private nonisolated static func digest(_ data: Data) -> String {
            String(DomainContentDigest.sha256(data).prefix(16))
        }

        private nonisolated static func digest(json value: Any) -> String {
            // Only fails for values that JSON cannot hold, and every value here was read from JSON.
            digest((try? JSONSerialization.data(withJSONObject: [value], options: [.sortedKeys])) ?? Data())
        }

        private nonisolated static func digest(encoding value: some Encodable) throws -> String {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            return try digest(encoder.encode([value]))
        }

        private func write(_ summary: Summary, edits: [Edit], to path: String) throws {
            struct Step: Encodable {
                let product: String
                let savesUnsentText: Bool
                let items: Summary
                let edits: [Edit]
            }
            let step = Step(
                product: MCPFilesystemIdentity.current.productDisplayName,
                savesUnsentText: UpgradeAndBackStores.savesUnsentText,
                items: summary,
                edits: edits
            )
            try JSONEncoder().encode(step).write(to: URL(fileURLWithPath: path), options: .atomic)
        }

        // MARK: Edits

        /// Does what a user would do between two launches. Saves every chat, workspace and window that is open,
        /// because that is when a version drops what it does not know. Each step edits different chats.
        private func makeEdits(in stores: Stores, step: Int) async throws -> [Edit] {
            var edits: [Edit] = []
            let windows = await stores.windows.loadResult(quarantineUnreadable: false).snapshot
            let shown = Set((windows?.windows ?? []).compactMap(\.workspaceID))
            let records = await stores.workspaces.snapshot().workspaces.filter {
                shown.contains($0.document.workspaceID) && $0.health == .writable && !$0.document.metadata.isEphemeral
            }
            var open: [(chat: UUID, tab: UUID, workspace: AgentSessionWorkspaceDescriptor)] = []
            for record in records {
                let workspace = try XCTUnwrap(AgentSessionWorkspaceDescriptor(document: record.document))
                for tab in try WorkspaceManagerViewModel.decodeDomainWorkspaceCatalogRecordBytes(record).composeTabs {
                    guard let id = tab.activeAgentSessionID,
                          let chat = try? await stores.chats.readSavedConversation(id: id, for: workspace),
                          !chat.subscriptionAccountBinding.blocksProviderOperations else { continue }
                    open.append((id, tab.id, workspace))
                }
            }
            guard open.count >= 5 else { throw Failure.tooFewOpenChats }
            open.sort { $0.chat.uuidString < $1.chat.uuidString }
            func target(_ offset: Int) -> (chat: UUID, tab: UUID, workspace: AgentSessionWorkspaceDescriptor) {
                open[(step * 5 + offset) % open.count]
            }
            let (renamed, answered, queued, typed, reviewed) = (target(0), target(1), target(2), target(3), target(4))
            let title = "Renamed in step \(step)"

            for item in open {
                let key = "chat/\(item.chat)"
                edits.append(Edit(key: "\(key)/\(Self.name("savedAt"))", why: "The open chat was saved"))
                if item.chat == renamed.chat {
                    try await UpgradeAndBackStores.rename(item.chat, to: title, in: item.workspace, chats: stores.chats)
                    edits.append(Edit(key: "\(key)/\(Self.name("name"))", why: "A chat was renamed"))
                    continue
                }
                let loaded = try await stores.chats.loadAgentSession(id: item.chat, for: item.workspace)
                var chat = try XCTUnwrap(loaded)
                if item.chat == answered.chat {
                    let turn = try addMessage("Message added in step \(step)", to: &chat)
                    edits.append(Edit(key: "\(key)/turn/\(turn)", why: "A turn was appended"))
                    edits.append(Edit(key: "\(key)/messages", why: "A message was added"))
                    let fields = ["itemCount", "transcriptProjectionCounts", "lastUserMessageAt"].map(Self.name)
                    edits += (["transcript/\(Self.name("nextSequenceIndex"))"] + fields).map {
                        Edit(key: "\(key)/\($0)", why: "A message was added", mustShow: false)
                    }
                }
                if item.chat == queued.chat {
                    let index = chat.pendingComposerQueueRecovery?.count ?? 0
                    let draft = AgentQueuedDraft(text: "Queued in step \(step)", tags: [], workflow: nil)
                    chat.pendingComposerQueueRecovery = (chat.pendingComposerQueueRecovery ?? []) + [draft]
                    edits.append(Edit(key: "queued/\(item.chat)/\(index)", why: "A message was queued"))
                    edits.append(Edit(key: "\(key)/\(Self.name("pendingComposerQueueRecovery"))", why: "A message was queued"))
                }
                if item.chat == reviewed.chat {
                    chat.autoEditEnabled = false
                    for field in [Self.name("autoEditEnabled"), "autoEdit"] {
                        edits.append(Edit(key: "\(key)/\(field)", why: "Auto Edit was turned off for a chat", mustShow: false))
                    }
                }
                _ = try await stores.chats.saveAgentSession(
                    chat, for: item.workspace,
                    preparation: item.chat == answered.chat ? .canonicalize : .alreadyCanonicalTranscript
                )
            }

            for record in records {
                var workspace = try WorkspaceManagerViewModel.decodeDomainWorkspaceCatalogRecordBytes(record)
                workspace.dateModified = Date()
                edits.append(Edit(key: "workspace/\(workspace.id)/\(Self.name("dateModified"))", why: "The open workspace was saved"))
                if let index = workspace.composeTabs.firstIndex(where: { $0.id == renamed.tab }) {
                    workspace.composeTabs[index].name = title
                    edits.append(Edit(key: "tab/\(renamed.tab)/\(Self.name("name"))", why: "A chat was renamed"))
                }
                let saved = try await stores.workspaces.save(
                    workspace,
                    fileURL: record.document.fileURL,
                    expectedWorkspaceRevision: record.revisions.workingRevision,
                    expectedContentDigest: record.document.contentDigest
                )
                guard saved.disposition == .applied || saved.disposition == .unchanged else { throw Failure.notSaved("workspace \(workspace.id)") }
            }
            if let windows { await stores.windows.writeImmediately(windows) }

            let draft = AgentQueuedDraft(text: "Typed in step \(step), never sent", tags: [], workflow: nil)
            await UpgradeAndBackStores.typeWithoutSending(draft, tab: typed.tab, in: typed.workspace, root: stores.workspaceRoot)
            edits.append(Edit(
                key: "unsent/\(typed.tab)", why: "Text was typed and not sent", mustShow: UpgradeAndBackStores.savesUnsentText
            ))

            stores.settings.setShowTooltips(!stores.settings.showTooltips())
            for setting in [["scalarPreferences", "ui", "showTooltips"], UpgradeAndBackStores.changeNewSetting(stores.settings)] {
                guard let setting else { continue }
                edits.append(Edit(key: "settings/" + setting.map(Self.name).joined(separator: "/"), why: "A setting was changed"))
            }
            let autoEdit = MCPFilesystemIdentity.current.authorityPreferenceKey(AgentSessionAutoEditPreference.defaultsKey)
            stores.preferences.set(false, forKey: autoEdit)
            for key in ["preference/\(Self.name(autoEdit))", "settings/autoEditDefault"] {
                edits.append(Edit(key: key, why: "Auto Edit was turned off for new chats", mustShow: false))
            }

            _ = await stores.links.loadForLaunch()
            let links = await stores.links.allLinkIntents().filter { !$0.isMessages && $0.sourceScopeID == nil }
            if !links.isEmpty {
                let link = links[step % links.count]
                let current = await stores.links.token(for: link)
                _ = try await stores.links.remove(link, ifCurrent: XCTUnwrap(current))
                edits.append(Edit(key: Self.key(for: link), why: "A link was removed", removes: true))
            }
            return edits
        }

        private func addMessage(_ text: String, to chat: inout AgentSession) throws -> UUID {
            let transcript = chat.transcript ?? .empty
            let items = AgentTranscriptIO.workingSourceItems(from: transcript)
            let sequence = max(transcript.nextSequenceIndex, (items.map(\.sequenceIndex).max() ?? -1) + 1)
            let updated = AgentTranscriptIO.rebuiltTranscriptPreservingCompactedPrefix(
                existingTranscript: transcript,
                workingItems: items + [.user(text, sequenceIndex: sequence)],
                terminalState: .completed,
                nextSequenceIndex: sequence + 1
            )
            XCTAssertEqual(updated.turns.count, transcript.turns.count + 1)
            chat.transcript = updated
            return try XCTUnwrap(updated.turns.last?.id)
        }

        // MARK: Profile

        private func createProfile(in folder: URL) async throws {
            guard try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty else { throw Failure.folderNotEmpty }
            let identity = MCPFilesystemIdentity.current
            let preferences: [String: Any] = [
                identity.authorityPreferenceKey("RepoPrompt.remote.gatewayEnabled"): false,
                "agentModeOperatorPresenceEnabled": true,
                "agentReprompt.rewriteRecipient.v4.route.recent-chat": true
            ]
            try PropertyListSerialization.data(fromPropertyList: preferences, format: .xml, options: 0)
                .write(to: Stores.preferencesFile(in: folder))
            var stores = try await Stores(folder: folder)

            // Live completion replaces the call in place. Keep the paired rows in the shared stress fixture.
            let fixture = AgentTranscriptProjectionTimingDiagnostics.makeDeterministicFixture(turnCount: 3)
            var rows: [AgentChatItem] = []
            for item in fixture.items {
                guard item.kind == .toolResult else {
                    rows.append(item)
                    continue
                }
                var call = try XCTUnwrap(rows.popLast())
                XCTAssertEqual(call.kind, .toolCall)
                XCTAssertEqual(call.toolInvocationID, item.toolInvocationID)
                call.kind = .toolResult
                call.toolResultJSON = item.toolResultJSON
                call.toolIsError = item.toolIsError
                call.text = item.text
                rows.append(call)
            }
            let built = AgentTranscriptIO.buildTranscript(
                from: rows, terminalState: .completed, nextSequenceIndex: fixture.nextSequenceIndex, compact: true
            )
            let resolved = AgentTranscriptPolicyPipeline.runtimeTranscript(built).transcript
            let windows = try await FullSizeProfile.write(
                to: stores.workspaces,
                chats: stores.chats,
                root: { "/Users/developer/projects/example-\($0)" },
                fileURL: { WorkspaceManagerViewModel.documentURL(for: $0, baseRoot: stores.workspaceRoot) },
                prepare: { chat, number in
                    chat.transcript = resolved
                    chat.agentKind = number % 2 == 0 ? "claudeCode" : "codexExec"
                    chat.agentModel = number % 2 == 0 ? "opus" : "gpt-5.2"
                    chat.agentReasoningEffort = "high"
                    chat.lastRunState = AgentSessionRunState.completed.rawValue
                    chat.autoWakeOnOversightUpdates = number % 7 == 0
                    chat.createdByOverseerSessionID = number % 11 == 0 ? UUID() : nil
                    guard number % 10 == 0 else { return }
                    chat.pendingComposerQueueRecovery = (1 ... 2).map {
                        AgentQueuedDraft(text: "Queued message \($0) of chat \(number)", tags: [], workflow: nil)
                    }
                }
            )
            XCTAssertEqual(windows.count, 50)
            await stores.windows.writeImmediately(WindowSessionSnapshot(
                version: WindowSessionSnapshotBuilder.currentVersion,
                windows: windows.enumerated().map { index, window in
                    WindowSessionEntry(
                        windowKind: .standard,
                        workspaceID: window.workspace.id,
                        workspaceName: window.workspace.name,
                        isEphemeral: false,
                        primaryRepoPath: window.workspace.repoPaths.first,
                        lastFocused: index == 0,
                        workspaceInstanceNumber: index + 1,
                        frame: "{{\(index), \(index)}, {1460, 830}}"
                    )
                }
            ))

            _ = await stores.links.loadForLaunch()
            let chats = windows.compactMap { window in
                window.workspace.composeTabs.first { $0.id == window.tabID }?.activeAgentSessionID
            }
            for (index, pair) in zip(chats, chats.dropFirst()).enumerated() {
                let link = AgentSessionOversightIntent(observerSessionID: pair.0, targetSessionID: pair.1)
                if index % 3 == 2 {
                    let review = await stores.links.pairReview(for: link)
                    _ = try await stores.links.confirmPair(XCTUnwrap(review), decision: .link(forward: .messages, reverse: .messages))
                } else {
                    _ = await stores.links.insert(link)
                }
                await stores.links.serializationBarrier()
            }
            let linkCount = await stores.links.allLinkIntents().count
            XCTAssertEqual(linkCount, 49)

            try await addSavedSettings(to: stores, workspaceID: windows[0].workspace.id)
            try await stores.close()
            // Saves once more, so that the settings file is as this version writes it.
            stores = try await Stores(folder: folder)
            stores.settings.setShowTooltips(true)
            try await stores.close()
            let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: stores.settingsFile)) as? [String: Any]
            let scalars = saved?["scalarPreferences"] as? [String: Any]
            XCTAssertNotNil(scalars?["modelRouter"])
            XCTAssertNotNil((scalars?["agentMode"] as? [String: Any])?["autoEffortBackendRawValue"])
            XCTAssertNotNil((scalars?["modelSelection"] as? [String: Any])?["agentRepromptMode"])
            XCTAssertNotNil((saved?["globalDefaults"] as? [String: Any])?["codeMapsGloballyDisabled"])
        }

        /// Written as JSON because a newer version may no longer have the types of removed features.
        private func addSavedSettings(to stores: Stores, workspaceID: UUID) throws {
            stores.settings.setShowTooltips(false)
            var root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: stores.settingsFile)) as? [String: Any])
            func merge(_ values: [String: Any], into group: String, of object: inout [String: Any]) {
                object[group] = (object[group] as? [String: Any] ?? [:]).merging(values) { _, new in new }
            }
            var scalars = root["scalarPreferences"] as? [String: Any] ?? [:]
            merge(["showRepromptButton": true, "showModelRouterButton": true, "showAutoEffortButton": true, "showCodeMapButtons": true], into: "ui", of: &scalars)
            merge([
                "enabled": true, "selectedBackendRawValue": "jev", "candidateRoleRawValues": ["explore", "engineer"],
                "allowedProviderRawValues": ["codexExec", "claudeCode"], "primaryProviderRawValue": "codexExec",
                "subagentProviderRawValue": "claudeCode", "customInstructions": "Prefer the larger model.", "usageBalancingEnabled": true
            ], into: "modelRouter", of: &scalars)
            merge(["autoEffortEnabled": true, "autoEffortBackendRawValue": "jev", "autoWorkflowEnabled": true], into: "agentMode", of: &scalars)
            merge([
                "agentRepromptGuidance": "Keep it short.", "agentRepromptModelRaw": "claudeCode:opus",
                "agentRepromptMode": "sendAutomatically", "agentRepromptIncludesRecentChat": true
            ], into: "modelSelection", of: &scalars)
            root["scalarPreferences"] = scalars
            merge(["codeMapsGloballyDisabled": true], into: "globalDefaults", of: &root)
            merge([workspaceID.uuidString: [
                "workspaceID": workspaceID.uuidString, "fileTreeOption": "Auto", "codeMapUsage": "complete",
                "gitInclusion": "none", "manualCodeMapUsage": "selected"
            ]], into: "copySettingsByWorkspaceID", of: &root)
            merge([workspaceID.uuidString: ["agentRepromptEnabled": true]], into: "agentModelsSettingsByWorkspaceID", of: &root)
            root["schemaVersion"] = GlobalSettingsDocument.workspaceRepromptActivationSchemaVersion
            try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys]).write(to: stores.settingsFile, options: .atomic)
        }
    }
#endif
