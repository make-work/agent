import AppKit
import Combine
import RepoPromptDomainRuntime
import RepoPromptShared
import SwiftUI

@MainActor
final class AppOversightConfirmation: ObservableObject {
    typealias Operation = AgentOversightDeepLinkOperation
    typealias Candidate = AgentSessionLinkEndpointCandidate
    typealias Endpoint = DomainAgentSessionLinkEndpointIdentity
    typealias Reference = DomainAgentSessionLinkReference

    struct Row: Identifiable {
        let operation: Operation
        let observer: Candidate?
        let target: Candidate?
        var observerWorkspace: String?
        var targetWorkspace: String?
        var reference: Reference?
        var warnsOfMutualLink = false
        var status: String?
        var id: Operation.Pair {
            operation.pair
        }

        func eligibilityIssue() -> String? {
            guard let observer, let target else {
                return "A session is unloaded, closing, or ambiguous. Open both sessions and try again."
            }
            if let failure = AgentSessionLinkEndpointEligibility.targetResolveFailure(for: observer, permitsChildTarget: true)
                ?? AgentSessionLinkEndpointEligibility.targetResolveFailure(
                    for: target, observerSessionID: observer.sessionID, permitsChildTarget: operation.action == .unlink
                )
            {
                return failure.uiMessage
            }
            guard observer.restorationReadiness.isAuthoritative, target.restorationReadiness.isAuthoritative else {
                return "Both sessions must finish loading before oversight can change."
            }
            if operation.action == .link {
                return AgentSessionLinkEndpointEligibility.addDisabledReason(
                    observer.eligibilityInput, roleAllowsOutboundMonitoring: observer.roleAllowsOutboundMonitoring
                )
            }
            return nil
        }
    }

    @Published private(set) var rows: [Row] = []
    @Published private(set) var requestID = UUID()
    @Published private(set) var applying = false
    private let resolve: (Set<UUID>, Bool) async -> [UUID: [Candidate]]
    private let workspaceName: (Candidate) -> String?
    private let authority: DomainAgentSessionLinkAuthority
    private let bridge: AgentSessionLinkRuntimeBridge?
    private lazy var panel: NSPanel = makePanel()
    private var pendingPreview: (operations: [Operation], showPanel: Bool)?

    convenience init(manager: WindowStatesManager) {
        self.init(
            resolve: { await manager.agentSessionLinkCandidates(forSessionIDs: $0, includeLocation: $1) },
            workspaceName: { candidate in
                manager.modelRoutingWindow(withID: candidate.windowID)?
                    .workspaceManager.workspace(withID: candidate.workspaceID)?.name
            },
            authority: AgentSessionLinkRuntimeBridge.sharedLinkAuthority,
            bridge: nil
        )
    }

    init(
        resolve: @escaping (Set<UUID>, Bool) async -> [UUID: [Candidate]],
        workspaceName: @escaping (Candidate) -> String? = { _ in nil },
        authority: DomainAgentSessionLinkAuthority,
        bridge: AgentSessionLinkRuntimeBridge? = nil
    ) {
        self.resolve = resolve
        self.workspaceName = workspaceName
        self.authority = authority
        self.bridge = bridge
    }

    private func reference(_ observer: Endpoint, _ target: Endpoint) async -> Reference? {
        await authority.activeLinkReference(observer: observer, target: target)
    }

    func present(_ operations: [Operation], showPanel: Bool) async {
        if applying {
            // Keep confirmed results visible until execution settles; only the newest request waits.
            pendingPreview = (operations, showPanel)
            return
        }
        let id = UUID()
        requestID = id
        rows = []
        let candidates = await resolve(Set(operations.flatMap { [$0.pair.observer, $0.pair.target] }), true)
        var preview: [Row] = []
        for operation in operations {
            let pair = operation.pair
            var row = Row(operation: operation, observer: Self.unique(candidates[pair.observer]), target: Self.unique(candidates[pair.target]))
            row.observerWorkspace = row.observer.flatMap(workspaceName)
            row.targetWorkspace = row.target.flatMap(workspaceName)
            row.status = row.eligibilityIssue()
            if let observer = row.observer?.domainEndpoint, let target = row.target?.domainEndpoint {
                let pairState = await authority.pairState(between: observer, and: target)
                let forwardGrant = pairState?.grants[.direction(holder: observer.sessionID, subject: target.sessionID)]
                let reverseGrant = pairState?.grants[.direction(holder: target.sessionID, subject: observer.sessionID)]
                let messagesGrant = pairState.flatMap { $0.grants[.messages($0.key)] }
                let existingForwardReference: DomainAgentSessionLinkReference? = if let forwardGrant {
                    forwardGrant.reference
                } else {
                    await reference(observer, target)
                }
                let hasReverseReference: Bool = if reverseGrant != nil {
                    true
                } else {
                    await reference(target, observer) != nil
                }
                row.reference = existingForwardReference
                row.warnsOfMutualLink = hasReverseReference
                guard id == requestID else { return }
                if row.status == nil {
                    if operation.action == .link {
                        if let forwardGrant {
                            row.status = forwardGrant.level == .manage
                                ? "Already linked."
                                : "Existing non-managed link. Review and edit permissions in the Link editor."
                        } else if messagesGrant != nil {
                            row.status = "Existing Messages link. Review and edit permissions in the Link editor."
                        } else if row.reference != nil {
                            row.status = "Already linked."
                        }
                    }
                    if operation.action == .unlink, row.reference == nil {
                        row.status = "Not linked."
                    }
                }
            }
            preview.append(row)
        }
        let adding = Set(preview.filter { $0.operation.action == .link && $0.status == nil }.map(\.id))
        for index in preview.indices where preview[index].operation.action == .link && adding.contains(preview[index].id.reverse) {
            preview[index].warnsOfMutualLink = true
        }
        rows = preview
        if showPanel {
            panel.orderFrontRegardless()
        }
    }

    func confirm(_ id: UUID) async {
        guard requestID == id, !applying, rows.contains(where: { $0.status == nil }) else { return }
        applying = true
        let preview = rows
        for (index, row) in preview.enumerated() where row.status == nil {
            let status = await applyConfirmed(row)
            rows[index].status = status
        }
        applying = false
        if let pendingPreview {
            self.pendingPreview = nil
            await present(pendingPreview.operations, showPanel: pendingPreview.showPanel)
        }
    }

    private func applyConfirmed(_ row: Row) async -> String {
        guard let observer = row.observer?.domainEndpoint, let target = row.target?.domainEndpoint else {
            return "A session changed or closed. Open the request again."
        }
        let current = await reference(observer, target)
        if row.operation.action == .link, !row.warnsOfMutualLink, await reference(target, observer) != nil {
            return "A reverse link appeared. Open the request again to review it."
        }
        let candidates = await resolve([observer.sessionID, target.sessionID], false)
        let fresh = Row(
            operation: row.operation,
            observer: Self.unique(candidates[observer.sessionID]), target: Self.unique(candidates[target.sessionID])
        )
        guard fresh.observer?.domainEndpoint == observer, fresh.target?.domainEndpoint == target else {
            return "A session changed or closed. Open the request again."
        }
        if let issue = fresh.eligibilityIssue() {
            return issue
        }
        guard current == row.reference else { return "The link changed. Open the request again." }
        let activeBridge: AgentSessionLinkRuntimeBridge = if let bridge {
            bridge
        } else {
            await AgentSessionLinkRuntimeBridge.shared
        }
        switch row.operation.action {
        case .link:
            let result = await activeBridge.addMonitorLink(observerEndpoint: observer, targetEndpoint: target)
            if case .alreadyLinked = result {
                return "Already linked."
            }
            return result.failureMessage ?? "Linked."
        case .unlink:
            guard let current else { return "Not linked." }
            let result = await activeBridge.stopMonitorLink(
                observerEndpoint: observer, targetEndpoint: target, expectedReference: current
            )
            return result.failureMessage ?? (result == .stopped ? "Unlinked." : "Not linked.")
        }
    }

    private static func unique(_ candidates: [Candidate]?) -> Candidate? {
        guard let candidates, candidates.count == 1 else { return nil }
        return candidates.first
    }

    fileprivate static func reviewPanel(title: String) -> NSPanel {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 500, height: 360),
            styleMask: [.titled, .utilityWindow, .nonactivatingPanel], backing: .buffered, defer: false
        )
        panel.title = title
        panel.isReleasedWhenClosed = false
        panel.isRestorable = false
        panel.hidesOnDeactivate = false
        return panel
    }

    private func makePanel() -> NSPanel {
        let panel = Self.reviewPanel(title: "Review Oversight Changes")
        panel.contentView = NSHostingView(rootView: AppOversightConfirmationView(model: self) { [weak self] in
            guard let self, !applying else { return }
            requestID = UUID()
            rows = []
            self.panel.orderOut(nil)
        })
        panel.center()
        return panel
    }
}

struct AgentsMapConfirmation: View {
    static let computerUseWarning = "Paired Map connections can turn on Codex Computer Use without asking. This includes future connections. Codex can see your screen and control apps on this Mac."
    static let title = "Connect \(AgentsMapDirectSend.displayName)?"
    static let explanation = "\(AgentsMapDirectSend.shortName) can send messages, start chats, answer questions and stop turns. Approve permission requests in Agent."
    struct Review {
        let title: String
        let action: String
        let chat: String
        let sessionID: UUID
        let effect: String
    }

    let replacing: Bool
    var review: Review?
    let answer: (Bool) -> Void
    @State private var connectEnabled = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(review?.title ?? Self.title).font(.title2.bold())
            if let review {
                Text("Only allow this if you just requested it in Map.")
                Text(verbatim: review.chat).bold().lineLimit(2)
                Text(verbatim: review.sessionID.uuidString).font(.caption.monospaced())
                Text(verbatim: review.effect).fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Only connect if you just clicked Connect in \(AgentsMapDirectSend.shortName). Agent can't verify which app asked.")
                Text(Self.explanation)
                if AppDomainRuntimeComposition.agentsMapConnection.computerUseChoice.allowed {
                    Text(Self.computerUseWarning).fontWeight(.medium)
                }
                if replacing {
                    Text("This will replace your current connection. The old connection will stop working.").bold()
                }
            }
            HStack {
                Spacer()
                Button("Cancel") { answer(false) }.keyboardShortcut(.defaultAction)
                Button(review?.action ?? "Connect") { answer(true) }
                    .disabled(!connectEnabled)
                    .task {
                        // Ignore a click already in progress when the panel comes forward.
                        do { try await Task.sleep(for: .seconds(1)) } catch { return }
                        connectEnabled = true
                    }
            }
        }
        .padding(24).frame(width: 440).fixedSize(horizontal: false, vertical: true)
        .onExitCommand { answer(false) }
    }

    static func present(replacing: Bool, review: Review? = nil) async -> AgentsMapDirectSendService.Confirmation {
        guard !Task.isCancelled else { return .refused(.connectionDenied) }
        let panel = AppOversightConfirmation.reviewPanel(title: review?.title ?? Self.title)
        let (answers, sender) = AsyncStream<Bool>.makeStream()
        let deadline = ContinuousClock.now.advanced(by: .seconds(120))
        let host = NSHostingView(rootView: Self(replacing: replacing, review: review) { sender.yield($0) })
        panel.contentView = host
        panel.setContentSize(host.fittingSize)
        panel.center()
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        let expiry = Task {
            try await Task.sleep(until: deadline, clock: .continuous)
            sender.finish()
        }
        defer {
            expiry.cancel()
            panel.orderOut(nil)
        }
        for await accepted in answers where ContinuousClock.now < deadline {
            return accepted ? .approved : .refused(.declined)
        }
        return .refused(.confirmationExpired)
    }
}

private struct AppOversightConfirmationView: View {
    @ObservedObject var model: AppOversightConfirmation
    let dismiss: () -> Void

    var body: some View {
        let id = model.requestID
        let canConfirm = model.rows.contains { $0.status == nil }
        VStack(alignment: .leading, spacing: 12) {
            Text("New links grant managed oversight. Auto-wake follows the observer’s settings.")
                .fixedSize(horizontal: false, vertical: true)
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(model.rows) { row in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(row.operation.action == .link ? "Link" : "Unlink").font(.headline)
                            HStack {
                                endpoint(row.observer, workspace: row.observerWorkspace, id: row.id.observer)
                                Text("→").accessibilityLabel("oversees")
                                endpoint(row.target, workspace: row.targetWorkspace, id: row.id.target)
                            }
                            if row.warnsOfMutualLink {
                                Label(
                                    row.operation.action == .unlink && row.reference == nil ? "Reverse oversight link" : "Mutual oversight",
                                    systemImage: "exclamationmark.triangle.fill"
                                )
                                .font(.caption.bold()).foregroundStyle(.orange)
                            }
                            if let status = row.status {
                                Text(status).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        Divider()
                    }
                }
            }
            HStack {
                if model.applying {
                    ProgressView().controlSize(.small)
                }
                Spacer()
                Button(canConfirm ? "Cancel" : "Close", action: dismiss).disabled(model.applying)
                Button("Confirm") { Task { await model.confirm(id) } }
                    .id(id)
                    .disabled(!canConfirm || model.applying)
            }
        }
        .padding(16)
        .frame(width: 500, height: 360)
    }

    private func endpoint(_ candidate: AppOversightConfirmation.Candidate?, workspace: String?, id: UUID) -> some View {
        VStack(alignment: .leading) {
            Text(verbatim: candidate?.resolvedDisplayName ?? id.uuidString).lineLimit(1)
            if candidate != nil {
                Text(verbatim: String(id.uuidString.prefix(8))).font(.caption.monospaced()).foregroundStyle(.secondary)
            }
            if let location = workspace ?? candidate?.locationLabel {
                Text(verbatim: location).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
