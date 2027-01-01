import AppKit
import RepoPromptDesignSystem
import RepoPromptInstrumentation
import RepoPromptSettingsCore
import SwiftUI

// MARK: - Oracle Pill

struct OracleSpan: Equatable {
    let key: UUID
    let start: Date
    let end: Date?
}

enum AgentOraclePillLogic {
    /// Keys of the Oracles that ran side by side with `key`, in start order.
    static func sideBySide(_ spans: [OracleSpan], with key: UUID) -> [UUID] {
        var merged: [UUID: OracleSpan] = [:]
        for span in spans {
            if let existing = merged[span.key] {
                merged[span.key] = OracleSpan(
                    key: span.key,
                    start: min(existing.start, span.start),
                    end: mergedEnd(existing.end, span.end)
                )
            } else {
                merged[span.key] = span
            }
        }
        let sorted = merged.values.sorted {
            if $0.start != $1.start { return $0.start < $1.start }
            return $0.key.uuidString < $1.key.uuidString
        }
        var chains: [[UUID]] = []
        var latestEnd: Date?
        for span in sorted {
            if !chains.isEmpty, latestEnd.map({ span.start < $0 }) ?? true {
                chains[chains.count - 1].append(span.key)
                latestEnd = mergedEnd(latestEnd, span.end)
            } else {
                chains.append([span.key])
                latestEnd = span.end
            }
        }
        return chains.first(where: { $0.contains(key) }) ?? [key]
    }

    private static func mergedEnd(_ lhs: Date?, _ rhs: Date?) -> Date? {
        guard let lhs, let rhs else { return nil }
        return max(lhs, rhs)
    }

    static func singleOracleModelName(messages: [AIChatMessage], activeQueryID: UUID?, isStreaming: Bool) -> String? {
        let message: AIChatMessage? = if let activeQueryID {
            messages.first { $0.id == activeQueryID && !$0.isUser }
        } else {
            isStreaming ? nil : messages.last.flatMap { $0.isUser ? nil : $0 }
        }
        return message?.modelName.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
    }

    struct ExplicitOpenRequest: Equatable {
        let generation: UInt64
        let workspaceID: UUID
        let tabID: UUID
        let chatID: String
        let presentation: AgentOraclePopoverPresentation
    }

    static func explicitOpenRequest(
        chatID rawChatID: String,
        workspaceID: UUID,
        tabID: UUID,
        generation: UInt64,
        presentation: AgentOraclePopoverPresentation = .standard
    ) -> ExplicitOpenRequest? {
        let chatID = rawChatID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !chatID.isEmpty else { return nil }
        return ExplicitOpenRequest(
            generation: generation,
            workspaceID: workspaceID,
            tabID: tabID,
            chatID: chatID,
            presentation: presentation
        )
    }

    static func transcriptActionPolicy(
        for presentation: AgentOraclePopoverPresentation
    ) -> ChatTranscriptActionPolicy {
        switch presentation {
        case .standard:
            .standard
        case .generatedAnswerReadOnly:
            .nonMutating
        }
    }

    static func shouldPresent(
        session: ChatSession,
        for request: ExplicitOpenRequest,
        currentGeneration: UInt64,
        currentWorkspaceID: UUID?,
        currentTabID: UUID?
    ) -> Bool {
        guard request.generation == currentGeneration,
              request.workspaceID == currentWorkspaceID,
              request.tabID == currentTabID,
              session.workspaceID == request.workspaceID,
              session.composeTabID == request.tabID else { return false }
        return Self.session(matchingChatID: request.chatID, in: [session]) != nil
    }

    static func hasRenderableMessages(session: ChatSession, liveMessageCount: Int?) -> Bool {
        if let liveMessageCount {
            return liveMessageCount > 0
        }
        return session.hasMessages
    }

    static func eligibleSessions(
        sessions: [ChatSession],
        streamingSessionIDs: Set<UUID>,
        liveMessageCount: (ChatSession) -> Int?,
        activeAgentSessionID: UUID? = nil,
        activeRunID: UUID? = nil
    ) -> [ChatSession] {
        let renderable = sessions.filter { session in
            hasRenderableMessages(session: session, liveMessageCount: liveMessageCount(session))
                || streamingSessionIDs.contains(session.id)
        }
        guard activeAgentSessionID != nil || activeRunID != nil else { return renderable }

        func isUnownedLegacy(_ session: ChatSession) -> Bool {
            session.agentModeSessionID == nil && session.agentModeRunID == nil
        }
        func matchesAgent(_ session: ChatSession) -> Bool {
            guard let activeAgentSessionID else { return true }
            return session.agentModeSessionID == activeAgentSessionID
        }

        if let activeRunID {
            let exactRunMatches = renderable.filter { matchesAgent($0) && $0.agentModeRunID == activeRunID }
            if !exactRunMatches.isEmpty { return exactRunMatches }

            let sameAgentLegacyRunMatches = renderable.filter { matchesAgent($0) && $0.agentModeSessionID != nil && $0.agentModeRunID == nil }
            if !sameAgentLegacyRunMatches.isEmpty { return sameAgentLegacyRunMatches }

            // A new process run must not hide completed Oracle results from the same agent session.
        }

        if let activeAgentSessionID {
            let sameAgentMatches = renderable.filter { $0.agentModeSessionID == activeAgentSessionID }
            if !sameAgentMatches.isEmpty { return sameAgentMatches }
        }

        return renderable.filter(isUnownedLegacy)
    }

    static func latestSession(
        in sessions: [ChatSession],
        streamingSessionIDs: Set<UUID>
    ) -> ChatSession? {
        guard let latest = latestStreamingSession(in: sessions, streamingSessionIDs: streamingSessionIDs)
            ?? sessions.max(by: { $0.savedAt < $1.savedAt })
        else { return nil }
        guard let groupID = latest.oracleGroupID else { return latest }
        return sessions.first(where: {
            $0.oracleGroupID == groupID && $0.oracleLaneIndex == 0
        }) ?? latest
    }

    static func canCopyAll(_ session: ChatSession) -> Bool {
        session.oracleGroupID != nil && (session.oracleGroupSize ?? 1) > 1
    }

    static func aggregateOracleCount(configuredAdditionalCount: Int, sessions: [ChatSession]) -> Int {
        guard let latest = sessions.max(by: { $0.savedAt < $1.savedAt }) else {
            return 1 + configuredAdditionalCount
        }
        guard latest.oracleGroupID != nil else { return 1 }
        return min(max(latest.oracleGroupSize ?? 1, 1), 5)
    }

    static func latestStreamingSession(
        in sessions: [ChatSession],
        streamingSessionIDs: Set<UUID>
    ) -> ChatSession? {
        sessions
            .filter { streamingSessionIDs.contains($0.id) }
            .max(by: { $0.savedAt < $1.savedAt })
    }

    static func selectedSessionID(
        currentSelectionID: UUID?,
        in sessions: [ChatSession],
        streamingSessionIDs: Set<UUID>
    ) -> UUID? {
        if let currentSelectionID,
           sessions.contains(where: { $0.id == currentSelectionID })
        {
            return currentSelectionID
        }
        return latestSession(in: sessions, streamingSessionIDs: streamingSessionIDs)?.id
    }

    static func reconciledPresentedSessionID(
        currentSessionID: UUID?,
        isExplicit: Bool,
        currentWorkspaceID: UUID?,
        sameTabSessions: [ChatSession],
        eligibleSessions: [ChatSession],
        streamingSessionIDs: Set<UUID>
    ) -> UUID? {
        let sameWorkspaceSessions = sameTabSessions.filter { $0.workspaceID == currentWorkspaceID }
        let sameWorkspaceEligibleSessions = eligibleSessions.filter { $0.workspaceID == currentWorkspaceID }
        if isExplicit {
            guard let currentSessionID,
                  sameWorkspaceSessions.contains(where: { $0.id == currentSessionID })
            else {
                return nil
            }
            return currentSessionID
        }

        if let currentSessionID,
           sameWorkspaceEligibleSessions.contains(where: { $0.id == currentSessionID })
        {
            return currentSessionID
        }
        return latestSession(in: sameWorkspaceEligibleSessions, streamingSessionIDs: streamingSessionIDs)?.id
    }

    static func session(matchingChatID raw: String, in sessions: [ChatSession]) -> ChatSession? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let targetUUID = UUID(uuidString: trimmed)
        let matches = sessions.filter { session in
            if let targetUUID {
                return session.id == targetUUID
            }
            return session.shortID == trimmed
        }
        guard matches.count == 1 else { return nil }
        return matches[0]
    }
}

/// Pill that appears when there are oracle chat sessions for the current tab.
/// More prominent when streaming. Clicking opens a wide popover with chat transcript.
struct AgentOraclePill: View {
    @Environment(\.agentModePerfRecorder) private var perfRecorder
    @ObservedObject var oracleViewModel: OracleViewModel
    let windowID: Int
    let currentTabID: UUID?
    let activeAgentSessionID: UUID?
    let activeRunID: UUID?

    private struct PopoverPresentation {
        /// Identifies the open request across member switches.
        let id: UInt64
        let sessionID: UUID
        let isExplicit: Bool
        let actionPolicy: ChatTranscriptActionPolicy
    }

    private enum CopyAllFeedback: String {
        case copying = "Copying…"
        case copied = "Copied!"
        case failed = "Copy Failed"
    }

    private struct RowRefreshInputs: Equatable {
        let sessionsRevision: UInt64
        let streamingSessionIDs: Set<UUID>
        let currentTabID: UUID?
        let activeAgentSessionID: UUID?
        let activeRunID: UUID?
        let presentedSessionID: UUID?
        let currentSessionID: UUID?
        let currentMessageCount: Int
    }

    private struct TabSnapshotInputs: Equatable {
        let sessionsRevision: UInt64
        let tabID: UUID?
        let streamingSessionIDs: Set<UUID>
        let activeAgentSessionID: UUID?
        let activeRunID: UUID?
        let currentSessionID: UUID?
        let currentMessageCount: Int
    }

    private struct TabSnapshot {
        let sessions: [ChatSession]
        let byID: [UUID: ChatSession]
        let groupsByID: [UUID: [ChatSession]]
        let source: [ChatSession]
        let eligible: [ChatSession]
        let latest: ChatSession?
    }

    private final class RowRefreshCache {
        var rowInputs: RowRefreshInputs?
        var snapshotInputs: TabSnapshotInputs?
        var snapshot: TabSnapshot?
    }

    @State private var presentedPopover: PopoverPresentation?
    @State private var rowIDs: [UUID] = []
    private let rowCache = RowRefreshCache()
    @State private var copyAllFeedback: CopyAllFeedback?
    @State private var autoScrollEnabled = false
    @State private var openRequestGeneration: UInt64 = 0
    @ObservedObject private var fontScale = FontScaleManager.shared
    @ObservedObject private var settingsStore = GlobalSettingsStore.shared
    private var fontPreset: FontScalePreset {
        fontScale.preset
    }

    private var eligibleTabSessions: [ChatSession] {
        tabSnapshot().eligible
    }

    private var latestTabSession: ChatSession? {
        tabSnapshot().latest
    }

    private var currentTabSessions: [ChatSession] {
        tabSnapshot().sessions
    }

    private var rowSourceSessions: [ChatSession] {
        tabSnapshot().source
    }

    private var rowChats: [ChatSession] {
        let byID = tabSnapshot().byID
        return rowIDs.compactMap { byID[$0] }
    }

    private func tabSnapshot() -> TabSnapshot {
        let streaming = oracleViewModel.streamingSessions
        let inputs = TabSnapshotInputs(
            sessionsRevision: oracleViewModel.sessionsRevision,
            tabID: currentTabID,
            streamingSessionIDs: streaming,
            activeAgentSessionID: activeAgentSessionID,
            activeRunID: activeRunID,
            currentSessionID: oracleViewModel.currentSessionID,
            currentMessageCount: oracleViewModel.messages.count
        )
        if rowCache.snapshotInputs == inputs, let snapshot = rowCache.snapshot {
            return snapshot
        }
        let sessions = currentTabID.map(oracleViewModel.sessions(forTabID:)) ?? []
        let byID = Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, $0) })
        let groupsByID: [UUID: [ChatSession]] = Dictionary(
            grouping: sessions.compactMap { session -> (UUID, ChatSession)? in
                guard let groupID = session.oracleGroupID else { return nil }
                return (groupID, session)
            },
            by: \.0
        ).mapValues { entries in
            entries.map(\.1).sorted { ($0.oracleLaneIndex ?? .max) < ($1.oracleLaneIndex ?? .max) }
        }
        let source = sessions.filter { $0.agentModeSessionID == activeAgentSessionID }
        let eligible = AgentOraclePillLogic.eligibleSessions(
            sessions: sessions,
            streamingSessionIDs: streaming,
            liveMessageCount: { oracleViewModel.liveMessageCount(for: $0) },
            activeAgentSessionID: activeAgentSessionID,
            activeRunID: activeRunID
        )
        let snapshot = TabSnapshot(
            sessions: sessions,
            byID: byID,
            groupsByID: groupsByID,
            source: source,
            eligible: eligible,
            latest: AgentOraclePillLogic.latestSession(in: eligible, streamingSessionIDs: streaming)
        )
        rowCache.snapshotInputs = inputs
        rowCache.snapshot = snapshot
        return snapshot
    }

    private var oracleCount: Int {
        let workspaceID = oracleViewModel.workspaceManager.activeWorkspaceID
        let configuredAdditional = settingsStore
            .effectiveAgentModelsProfile(workspaceID: workspaceID)
            .additionalOracleModelRaws.count
        return max(
            AgentOraclePillLogic.aggregateOracleCount(
                configuredAdditionalCount: configuredAdditional,
                sessions: currentTabSessions
            ),
            rowIDs.count
        )
    }

    private var isStreaming: Bool {
        guard let latestTabSession else { return false }
        if let groupID = latestTabSession.oracleGroupID {
            return currentTabSessions.contains {
                $0.oracleGroupID == groupID && oracleViewModel.streamingSessions.contains($0.id)
            }
        }
        return oracleViewModel.streamingSessions.contains(latestTabSession.id)
    }

    private func presentedSession(for presentation: PopoverPresentation) -> ChatSession? {
        tabSnapshot().byID[presentation.sessionID]
    }

    private func isPresentedSessionStreaming(_ presentation: PopoverPresentation) -> Bool {
        oracleViewModel.streamingSessions.contains(presentation.sessionID)
    }

    private func popoverSubtitle(_ presentation: PopoverPresentation) -> String {
        guard let session = presentedSession(for: presentation) else { return "Latest tab chat" }
        if session.id == latestTabSession?.id {
            return "Latest tab chat"
        }
        return session.name
    }

    func memberDotState(for session: ChatSession) -> OracleMemberPresentation.Status {
        oracleViewModel.oracleRowPresentation(for: session).status
    }

    private func laneDotColor(for session: ChatSession) -> Color {
        switch memberDotState(for: session) {
        case .streaming: Color.purple
        case .settled: Color.blue
        case .failed: Color.red
        case .completed: Color.green
        case .cancelled: Color.orange
        case .unknown: Color.secondary
        }
    }

    private var hasAnySessions: Bool {
        latestTabSession != nil
    }

    var body: some View {
        #if DEBUG
            let _ = perfRecorder.increment("ui.body.statusPills.oracle")
        #endif
        let presentation = presentedPopover
        Group {
            if hasAnySessions {
                let cornerRadius = AgentPillMetrics.cornerRadius()
                Button {
                    openPopover(chatID: nil)
                } label: {
                    HStack(spacing: 6) {
                        if isStreaming {
                            ProgressView()
                                .controlSize(.mini)
                                .scaleEffect(0.7)
                        } else {
                            Image(systemName: "brain")
                                .font(fontPreset.swiftUIFont(sizeAtNormal: 12))
                                .foregroundStyle(.secondary)
                        }
                        Text(oracleCount > 1 ? "Oracles · \(oracleCount)" : "Oracle")
                            .font(fontPreset.swiftUIFont(sizeAtNormal: 12, weight: isStreaming ? .semibold : .medium))
                            .foregroundStyle(isStreaming ? .primary : .secondary)
                    }
                    .padding(.horizontal, AgentPillMetrics.horizontalPadding())
                    .frame(height: AgentPillMetrics.height())
                    .background(isStreaming ? AnyShapeStyle(.ultraThinMaterial) : AnyShapeStyle(.ultraThinMaterial))
                    .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .stroke(isStreaming ? Color.purple.opacity(0.4) : Color.secondary.opacity(0.15), lineWidth: isStreaming ? 1 : 0.5)
                    )
                    .shadow(color: isStreaming ? Color.purple.opacity(0.15) : .clear, radius: 4, y: 1)
                }
                .buttonStyle(.plain)
                .hoverTooltip(
                    oracleCount > 1
                        ? (isStreaming ? "Oracles are thinking — click to view progress" : "Open Oracle chats for this tab")
                        : (isStreaming ? "Oracle is thinking — click to view the live chat" : "Open the latest Oracle chat for this tab"),
                    .top
                )
                .animation(.easeInOut(duration: 0.2), value: isStreaming)
            } else {
                Color.clear.frame(width: 0, height: 0)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .showAgentOraclePopover)) { note in
            if let route = AgentOraclePopoverRoute(notificationUserInfo: note.userInfo) {
                guard route.windowID == windowID,
                      route.tabID == currentTabID,
                      route.workspaceID == oracleViewModel.workspaceManager.activeWorkspaceID
                else { return }
                openPopover(
                    chatID: route.chatID,
                    workspaceID: route.workspaceID,
                    presentation: route.presentation
                )
                return
            }
            guard let route = AgentOracleLatestPopoverRoute(notificationUserInfo: note.userInfo),
                  route.windowID == windowID,
                  route.tabID == currentTabID,
                  route.workspaceID == oracleViewModel.workspaceManager.activeWorkspaceID
            else { return }
            openLatestStreamingPopover()
        }
        .popover(isPresented: isPopoverPresented, arrowEdge: .bottom) {
            if let presentation {
                oraclePopoverContent(presentation)
                    .id(presentation.id)
            }
        }
        .onAppear {
            refreshRow()
        }
        .onChange(of: currentTabID) { _, _ in
            openRequestGeneration &+= 1
            reconcilePresentedSession()
            refreshRow()
        }
        .onReceive(oracleViewModel.workspaceManager.$activeWorkspaceID) { _ in
            openRequestGeneration &+= 1
            if presentedPopover?.isExplicit == true {
                presentedPopover = nil
            } else {
                reconcilePresentedSession()
            }
            refreshRow()
        }
        .onChange(of: activeAgentSessionID) { _, _ in
            reconcilePresentedSession()
            refreshRow()
        }
        .onChange(of: activeRunID) { _, _ in
            reconcilePresentedSession()
            refreshRow()
        }
        .onChange(of: oracleViewModel.streamingSessions) { _, _ in
            refreshRow()
        }
    }

    private var isPopoverPresented: Binding<Bool> {
        Binding(
            get: { presentedPopover != nil },
            set: {
                if !$0 {
                    presentedPopover = nil
                    refreshRow()
                }
            }
        )
    }

    private func groupMemberSessions(for session: ChatSession) -> [ChatSession] {
        guard let groupID = session.oracleGroupID else { return [] }
        return tabSnapshot().groupsByID[groupID] ?? []
    }

    func popoverModelName(for session: ChatSession) -> String? {
        if session.oracleGroupID != nil {
            guard groupMemberSessions(for: session).count > 1 else { return nil }
            return oracleViewModel.oracleMemberPresentation(for: session).capturedModelName
                .flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 } ?? "Model unavailable"
        }
        return AgentOraclePillLogic.singleOracleModelName(
            messages: oracleViewModel.messagesSnapshot(for: session.id),
            activeQueryID: oracleViewModel.activeQueryId(for: session.id),
            isStreaming: oracleViewModel.isSessionStreaming(session.id)
        )
    }

    @ViewBuilder
    private func oraclePopoverContent(_ presentation: PopoverPresentation) -> some View {
        // Popover dimensions scale so chat messages don't feel cramped at
        // Larger/Extra Large. Keep both width and height concrete so NSPopover
        // never re-negotiates flexible min/ideal/max RootGeometry against the
        // transcript ScrollView + LazyVStack while scrolling or streaming.
        let popoverWidth = fontPreset.scaledClamped(800, max: 1040)
        let popoverHeight = fontPreset.scaledClamped(580, max: 760)
        VStack(alignment: .leading, spacing: 8) {
            let row = rowChats
            HStack(spacing: 6) {
                Text("Oracle")
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 13, weight: .semibold))
                if isPresentedSessionStreaming(presentation) {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.7)
                }
                Spacer()
                Text(popoverSubtitle(presentation))
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if row.count > 1 || row.contains(where: AgentOraclePillLogic.canCopyAll) {
                    Button(copyAllFeedback?.rawValue ?? "Copy All") {
                        copyAllLanes(row: row)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(copyAllFeedback == .copying)
                }
            }

            if let presented = presentedSession(for: presentation) {
                let members = row
                if members.count > 1 {
                    ScrollView(.horizontal) {
                        HStack(spacing: 6) {
                            ForEach(Array(members.enumerated()), id: \.element.id) { entry in
                                let member = entry.element
                                let status = oracleViewModel.oracleRowPresentation(for: member)
                                let label = "Oracle \(entry.offset + 1)"
                                let provider = status.providerID.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 } ?? "Provider unavailable"
                                let isSelected = member.id == presented.id
                                Button {
                                    guard !isSelected else { return }
                                    openRequestGeneration &+= 1
                                    autoScrollEnabled = autoScrollEnabled && oracleViewModel.isSessionStreaming(member.id)
                                    present(
                                        sessionID: member.id,
                                        isExplicit: presentation.isExplicit,
                                        actionPolicy: presentation.actionPolicy,
                                        generation: presentation.id
                                    )
                                } label: {
                                    HStack(spacing: 4) {
                                        if isSelected {
                                            Image(systemName: "checkmark")
                                                .accessibilityHidden(true)
                                        }
                                        Circle()
                                            .fill(laneDotColor(for: member))
                                            .frame(width: 6, height: 6)
                                            .accessibilityHidden(true)
                                        Text("\(label) · \(provider) · \(status.status.rawValue)")
                                            .lineLimit(1)
                                    }
                                    .fixedSize(horizontal: true, vertical: false)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .accessibilityLabel("\(label): \(provider), \(status.status.rawValue)")
                                .accessibilityAddTraits(isSelected ? .isSelected : [])
                                .hoverTooltip(
                                    [provider, status.status.rawValue, status.errorMessage]
                                        .compactMap(\.self).joined(separator: "\n")
                                )
                            }
                        }
                        .padding(.vertical, 2)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    let selected = oracleViewModel.oracleRowPresentation(for: presented)
                    if let errorMessage = selected.errorMessage {
                        Text(errorMessage)
                            .font(fontPreset.swiftUIFont(sizeAtNormal: 11))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
            }

            if let presented = presentedSession(for: presentation),
               let modelName = popoverModelName(for: presented)
            {
                Text(modelName)
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 12, weight: .semibold))
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }

            ChatMessagesView(
                viewModel: oracleViewModel,
                autoScrollEnabled: $autoScrollEnabled,
                bottomOcclusion: 0,
                showsScrollControls: true,
                autoScrollOnAppear: true,
                sessionIDOverride: presentation.sessionID,
                actionPolicy: presentation.actionPolicy,
                oracleResult: presentedSession(for: presentation).flatMap { session in
                    AgentOraclePillLogic.canCopyAll(session) ? oracleViewModel.oracleMemberPresentation(for: session) : nil
                }
            )
            .id(presentation.sessionID)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .padding(14)
        .frame(width: popoverWidth, height: popoverHeight)
    }

    private func copyAllLanes(row: [ChatSession]) {
        copyAllFeedback = .copying
        Task { @MainActor in
            let feedback: CopyAllFeedback
            do {
                let payload = try await oracleViewModel.oracleRowCopyPayload(row)
                let markdown = OracleLaneMarkdownFormatter.format(payload)
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                feedback = pasteboard.setString(markdown, forType: .string) ? .copied : .failed
            } catch {
                feedback = .failed
            }
            copyAllFeedback = feedback
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if copyAllFeedback == feedback {
                copyAllFeedback = nil
            }
        }
    }

    private func reconcilePresentedSession() {
        guard let presentation = presentedPopover else { return }
        let snapshot = tabSnapshot()
        let resolvedID = AgentOraclePillLogic.reconciledPresentedSessionID(
            currentSessionID: presentation.sessionID,
            isExplicit: presentation.isExplicit,
            currentWorkspaceID: oracleViewModel.workspaceManager.activeWorkspaceID,
            sameTabSessions: snapshot.sessions,
            eligibleSessions: snapshot.eligible,
            streamingSessionIDs: oracleViewModel.streamingSessions
        )
        guard let resolvedID else {
            presentedPopover = nil
            return
        }
        guard resolvedID != presentation.sessionID else { return }
        openRequestGeneration &+= 1
        present(
            sessionID: resolvedID,
            isExplicit: presentation.isExplicit,
            actionPolicy: presentation.actionPolicy,
            generation: openRequestGeneration
        )
    }

    private func present(
        sessionID: UUID,
        isExplicit: Bool,
        actionPolicy: ChatTranscriptActionPolicy,
        generation: UInt64
    ) {
        let wasClosed = presentedPopover == nil
        let session = currentTabSessions.first { $0.id == sessionID }
        let previousKey = presentedPopover.flatMap { presentedSession(for: $0) }
            .flatMap(OracleGroupPresentation.Key.init(session:))
        let nextKey = session.flatMap(OracleGroupPresentation.Key.init(session:))
        let shouldLoad = presentedPopover == nil || previousKey != nextKey
        presentedPopover = PopoverPresentation(
            id: generation,
            sessionID: sessionID,
            isExplicit: isExplicit,
            actionPolicy: actionPolicy
        )
        refreshRow()
        if wasClosed, let session {
            let loadGeneration = openRequestGeneration
            Task { @MainActor in
                await loadRowInputsOnOpen(
                    for: session,
                    isCurrent: { openRequestGeneration == loadGeneration },
                    onLoaded: { refreshRow() }
                )
            }
        }
        if shouldLoad, nextKey != nil, let session {
            Task { await oracleViewModel.loadOracleGroupPresentation(containing: session) }
        }
    }

    func refreshRow() {
        let streaming = oracleViewModel.streamingSessions
        let inputs = RowRefreshInputs(
            sessionsRevision: oracleViewModel.sessionsRevision,
            streamingSessionIDs: streaming,
            currentTabID: currentTabID,
            activeAgentSessionID: activeAgentSessionID,
            activeRunID: activeRunID,
            presentedSessionID: presentedPopover?.sessionID,
            currentSessionID: oracleViewModel.currentSessionID,
            currentMessageCount: oracleViewModel.messages.count
        )
        guard inputs != rowCache.rowInputs else { return }
        rowCache.rowInputs = inputs
        let snapshot = tabSnapshot()
        let anchor: ChatSession? = if let presentation = presentedPopover {
            snapshot.byID[presentation.sessionID]
        } else {
            snapshot.latest
        }
        guard let anchor else {
            if !rowIDs.isEmpty { rowIDs = [] }
            return
        }
        let spans = snapshot.source.compactMap { oracleViewModel.oracleSpan(for: $0) }
        let keys = AgentOraclePillLogic.sideBySide(spans, with: anchor.oracleGroupID ?? anchor.id)
        var next: [UUID] = []
        for key in keys {
            if let members = snapshot.groupsByID[key] {
                next.append(contentsOf: members.map(\.id))
            } else if let single = snapshot.byID[key] {
                next.append(single.id)
            }
        }
        if next != rowIDs { rowIDs = next }
    }

    func loadRowInputsOnOpen(
        for anchor: ChatSession,
        isCurrent: () -> Bool,
        onLoaded: () -> Void
    ) async {
        _ = await oracleViewModel.ensureSessionMessagesLoaded(anchor.id)
        guard isCurrent() else { return }
        let source = rowSourceSessions
        let loadedAnchor = currentTabSessions.first { $0.id == anchor.id } ?? anchor
        if let start = oracleViewModel.oracleSpan(for: loadedAnchor)?.start {
            let later = source
                .filter { $0.id != loadedAnchor.id && $0.savedAt > start }
                .sorted {
                    if $0.savedAt != $1.savedAt { return $0.savedAt < $1.savedAt }
                    return $0.id.uuidString < $1.id.uuidString
                }
            let firstLaneByGroup: [UUID: ChatSession] = Dictionary(
                grouping: source.compactMap { session -> (UUID, ChatSession)? in
                    guard let groupID = session.oracleGroupID else { return nil }
                    return (groupID, session)
                },
                by: { $0.0 }
            ).compactMapValues { entries in
                entries.map(\.1).min {
                    ($0.oracleLaneIndex ?? Int.max) < ($1.oracleLaneIndex ?? Int.max)
                }
            }
            var candidates: [ChatSession] = []
            for session in later {
                if let groupID = session.oracleGroupID,
                   firstLaneByGroup[groupID]?.id != session.id
                {
                    continue
                }
                candidates.append(session)
            }
            // The chat on screen counts toward the cap of eight loaded chats.
            for candidate in candidates.prefix(7) {
                _ = await oracleViewModel.ensureSessionMessagesLoaded(candidate.id)
                guard isCurrent() else { return }
            }
        }
        guard isCurrent() else { return }
        onLoaded()
    }

    private func openLatestStreamingPopover() {
        guard let target = AgentOraclePillLogic.latestStreamingSession(
            in: eligibleTabSessions,
            streamingSessionIDs: oracleViewModel.streamingSessions
        ) else { return }
        openRequestGeneration &+= 1
        present(
            sessionID: target.id,
            isExplicit: false,
            actionPolicy: .standard,
            generation: openRequestGeneration
        )
    }

    private func openPopover(
        chatID: String?,
        workspaceID: UUID? = nil,
        presentation: AgentOraclePopoverPresentation = .standard
    ) {
        guard let tabID = currentTabID else { return }
        openRequestGeneration &+= 1
        let generation = openRequestGeneration

        guard let chatID else {
            guard let target = latestTabSession else { return }
            present(
                sessionID: target.id,
                isExplicit: false,
                actionPolicy: .standard,
                generation: generation
            )
            return
        }

        presentedPopover = nil
        guard let workspaceID,
              let request = AgentOraclePillLogic.explicitOpenRequest(
                  chatID: chatID,
                  workspaceID: workspaceID,
                  tabID: tabID,
                  generation: generation,
                  presentation: presentation
              ) else { return }

        Task { @MainActor in
            guard let target = await oracleViewModel.resolveExactSessionForPopover(
                chatID: request.chatID,
                workspaceID: request.workspaceID,
                tabID: request.tabID
            ),
                AgentOraclePillLogic.shouldPresent(
                    session: target,
                    for: request,
                    currentGeneration: openRequestGeneration,
                    currentWorkspaceID: oracleViewModel.workspaceManager.activeWorkspaceID,
                    currentTabID: currentTabID
                )
            else { return }

            present(
                sessionID: target.id,
                isExplicit: true,
                actionPolicy: AgentOraclePillLogic.transcriptActionPolicy(for: request.presentation),
                generation: request.generation
            )
        }
    }
}

extension OracleViewModel {
    @MainActor
    func oracleSpan(for session: ChatSession) -> OracleSpan? {
        let snapshot = messagesSnapshot(for: session.id)
        let start = snapshot.last(where: { $0.isUser })?.timestamp
            ?? session.messages.last(where: { $0.isUser })?.timestamp
        guard let start else { return nil }
        let end: Date? = if isSessionStreaming(session.id) {
            nil
        } else if let answer = session.messages.last(where: { !$0.isUser && $0.timestamp > start }) {
            answer.timestamp
        } else if let finishedAt = runStateBySession[session.id]?.finishedAt, finishedAt >= start {
            finishedAt
        } else {
            session.savedAt
        }
        return OracleSpan(key: session.oracleGroupID ?? session.id, start: start, end: end)
    }
}
