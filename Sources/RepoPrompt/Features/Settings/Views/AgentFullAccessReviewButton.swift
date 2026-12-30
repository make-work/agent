import RepoPromptAIContracts
import RepoPromptDesignSystem
import RepoPromptDomainRuntime
import SwiftUI

/// Setup can use its window environment; standalone Settings supplies the same availability owner explicitly.
struct AgentFullAccessReviewButton: View {
    private let apiSettingsVM: APISettingsViewModel?
    @EnvironmentObject private var window: WindowState
    @ObservedObject private var review = AgentFullAccessReview.shared
    @AppStorage(DelegationScopeRuntime.autoApproveAllRequestsKey) private var storedOverseerChoice: Bool?
    @State private var preview: AgentFullAccessReview.Preview?
    @State private var excluded: Set<String> = []

    init(apiSettingsVM: APISettingsViewModel? = nil) {
        self.apiSettingsVM = apiSettingsVM
    }

    private var settings: APISettingsViewModel {
        apiSettingsVM ?? window.apiSettingsViewModel
    }

    private var fullAccessEnabled: Bool {
        storedOverseerChoice ?? DelegationScopeRuntime.autoApproveAllRequestsDefault
    }

    static func entryActionTitle(fullAccessEnabled: Bool) -> String {
        fullAccessEnabled ? "Review Full Access…" : "Enable Full Access…"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Button(Self.entryActionTitle(fullAccessEnabled: fullAccessEnabled)) {
                    Task {
                        excluded.removeAll()
                        preview = await review.preview(settings.agentAvailabilitySnapshot)
                    }
                }
                if review.canUndo {
                    Button("Undo Full Access") { Task { await review.undo() } }
                        .hoverTooltip("Restore unchanged settings from the last Apply. This cannot undo work already done.")
                }
                if review.busy {
                    ProgressView().controlSize(.small)
                }
            }
            .disabled(review.busy)
            if let message = review.message {
                Text(message).font(.callout).fixedSize(horizontal: false, vertical: true)
            }
        }
        .sheet(item: $preview) { snapshot in
            confirmation(snapshot)
        }
    }

    private func confirmation(_ snapshot: AgentFullAccessReview.Preview) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Review Full Access").font(.title2.bold())
            Text("These app-wide settings can replace earlier opt-outs. Uncheck anything you want to keep. Agents may run commands and change files outside the workspace without asking.")
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    let map = snapshot.computerUse
                    let previous = map.allowed ? "Allowed" : (map.stored == nil ? "Ask (default)" : "Ask")
                    option(AgentFullAccessReview.mapName, previous, "Allowed", changes: !map.allowed)
                    ForEach(snapshot.rows, id: \.name) { row in
                        option(row.name, row.previous, row.proposed, changes: row.changesValue)
                    }
                    let prior = snapshot.overseer
                    let scope = prior.enabled ? "Full access" : "Approval required"
                    option("Overseer", scope + (prior.stored == nil ? " (default)" : ""), "Full access", changes: !prior.enabled)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            VStack(alignment: .leading, spacing: 8) {
                Text(AgentsMapConfirmation.computerUseWarning).bold()
                Text("Overseers can immediately control and delete any session without approval or confirmation. Subagents that inherit use each provider’s settings, including providers connected later.")
                    .fontWeight(.medium)
            }
            .fixedSize(horizontal: false, vertical: true)
            Text("This does not pair Map, turn on Computer Use, answer pending requests or change hooks, subscriptions, MCP controls or macOS permissions. Undo restores unchanged settings from the last Apply until you quit. It cannot undo work already done.")
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel") { preview = nil }.keyboardShortcut(.defaultAction)
                Button("Apply Full Access", role: .destructive) {
                    let owner = settings
                    let exclusions = excluded
                    preview = nil
                    Task { await review.apply(snapshot, excluding: exclusions, availability: { owner.agentAvailabilitySnapshot }) }
                }
                .disabled(review.busy || (
                    !snapshot.rows.contains { $0.changesValue && !excluded.contains($0.name) }
                        && (snapshot.overseer.enabled || excluded.contains("Overseer"))
                        && (snapshot.computerUse.allowed || excluded.contains(AgentFullAccessReview.mapName))
                ))
            }
        }
        .padding(24)
        .frame(width: 560, height: 570)
        .onExitCommand { preview = nil }
    }

    private func option(_ name: String, _ previous: String, _ proposed: String, changes: Bool) -> some View {
        Toggle(isOn: Binding(get: { changes && !excluded.contains(name) }, set: { include in
            if include {
                excluded.remove(name)
            } else {
                excluded.insert(name)
            }
        })) {
            Text(name).bold() + Text(changes ? ": \(previous) → \(proposed)" : ": \(previous) (unchanged)")
        }
        .toggleStyle(.checkbox)
        .disabled(!changes)
    }
}

/// One in-memory Undo across settings windows. Nothing is loaded until a person opens the review.
@MainActor
final class AgentFullAccessReview: ObservableObject {
    typealias Choice = OverseerGlobalAutoApprove.Choice
    typealias Availability = AgentModelCatalog.AvailabilityContext
    typealias Row = AgentPermissionSecureStore.ReviewedChange

    static let mapName = "Map Computer Use"
    typealias MapChoice = AgentsMapConnection.ComputerUseChoice

    struct Preview: Identifiable {
        let computerUse: MapChoice
        let id = UUID()
        let rows: [Row]
        let overseer: Choice
        let availability: Availability
    }

    private struct Undo {
        let rows: [Row]
        let overseer: Choice?
        var computerUse: (prior: MapChoice, applied: MapChoice)?
    }

    static let shared = AgentFullAccessReview(
        store: .shared, connection: AppDomainRuntimeComposition.agentsMapConnection, choice: { DelegationScopeRuntime.overseerSettingsChoice }, write: { value in
            ServerNetworkManager.catalogAdvertisementDidChange()
            let key = DelegationScopeRuntime.autoApproveAllRequestsKey
            if let value {
                UserDefaults.standard.set(value, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
            let enabled = DelegationScopeRuntime.autoApproveAllRequestsDefault
            Task {
                if !enabled {
                    await AgentSessionLinkRuntimeBridge.shared.delegationScopes.reconcileGlobalAutoApprove(userInitiated: true)
                }
                await ServerNetworkManager.shared.broadcastToolListChanged()
            }
        }
    )

    private let connection: AgentsMapConnection
    private let store: AgentPermissionSecureStore
    private let choice: @Sendable () -> Choice
    private let write: (Bool?) -> Void
    @Published private var last: Undo?
    @Published private(set) var busy = false
    @Published private(set) var message: String?
    var canUndo: Bool {
        last != nil
    }

    init(store: AgentPermissionSecureStore, connection: AgentsMapConnection, choice: @escaping @Sendable () -> Choice, write: @escaping (Bool?) -> Void) {
        self.store = store
        self.connection = connection
        self.choice = choice
        self.write = write
    }

    func setOverseer(_ enabled: Bool) {
        guard !busy, choice().enabled != enabled else { return }
        write(enabled)
    }

    func preview(_ availability: Availability) async -> Preview? {
        guard !busy else { return nil }
        busy = true
        defer { busy = false }
        let result = await store.readOffMain { store in
            let providers = AgentProviderBindingID.allCases.filter {
                AgentPermissionCapabilitySummaryBuilder.isAvailable(providerID: $0, availability: availability)
            }
            return store.reviewFullAccess(providers: providers)
        }
        guard case let .success(rows) = result else {
            message = "Could not safely read all permission settings. Nothing was changed."
            return nil
        }
        return Preview(computerUse: connection.computerUseChoice, rows: rows, overseer: choice(), availability: availability)
    }

    func apply(_ preview: Preview, excluding: Set<String>, availability: @escaping @Sendable () -> Availability) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        let rows = preview.rows.filter { !excluding.contains($0.name) }
        let current: @Sendable () -> Bool = { [choice, connection] in
            connection.computerUseChoice == preview.computerUse && choice() == preview.overseer && availability() == preview.availability
        }
        var result = await store.readOffMain { $0.commitReviewed(rows, undo: false, stillCurrent: current) }
        var previous: Choice?
        if result.failed.isEmpty, result.skipped.isEmpty, !preview.overseer.enabled, !excluding.contains("Overseer") {
            if current() {
                write(true)
                if choice() == Choice(stored: true, enabled: true) {
                    previous = preview.overseer
                } else {
                    result.failed.append("Overseer")
                }
            } else {
                result.skipped.append("Overseer")
            }
        }
        var mapChange: (prior: MapChoice, applied: MapChoice)?
        if result.failed.isEmpty, result.skipped.isEmpty, !preview.computerUse.allowed, !excluding.contains(Self.mapName) {
            let expected = previous == nil ? preview.overseer : Choice(stored: true, enabled: true)
            do {
                let applied = try await connection.setComputerUseAllowed(true, ifUnchanged: preview.computerUse) { [choice] in
                    choice() == expected && availability() == preview.availability
                }
                mapChange = (preview.computerUse, applied)
            } catch AgentsMapConnection.ConnectionError.connectionChanged {
                result.skipped.append(Self.mapName)
            } catch {
                result.failed.append(Self.mapName)
            }
        }
        if !result.completed.isEmpty || previous != nil || mapChange != nil {
            last = Undo(rows: result.completed, overseer: previous, computerUse: mapChange)
        }
        report(result, overseer: previous != nil, computerUse: mapChange != nil, undo: false)
    }

    func undo() async {
        guard !busy, let last else { return }
        busy = true
        defer { busy = false }
        var mapRetry = last.computerUse
        var mapRestored = false
        if let change = last.computerUse {
            do {
                try await connection.setComputerUseAllowed(change.prior.stored, ifUnchanged: change.applied)
                mapRestored = true
                mapRetry = nil
            } catch AgentsMapConnection.ConnectionError.connectionChanged {
                mapRetry = nil
            } catch {
                // Retain the failed entry for the next Undo.
            }
        }
        var restored = false
        var skipped = false
        if let prior = last.overseer {
            if choice() == Choice(stored: true, enabled: true) {
                write(prior.stored)
                restored = choice() == prior
            } else {
                skipped = true
            }
        }
        var result = await store.readOffMain { $0.commitReviewed(last.rows, undo: true, stillCurrent: { true }) }
        let failed = last.rows.filter { result.failed.contains($0.name) }
        let retry = restored || skipped ? nil : last.overseer
        if skipped {
            result.skipped.append("Overseer")
        }
        if retry != nil {
            result.failed.append("Overseer")
        }
        if mapRetry != nil {
            result.failed.append(Self.mapName)
        } else if !mapRestored, last.computerUse != nil {
            result.skipped.append(Self.mapName)
        }
        self.last = failed.isEmpty && retry == nil && mapRetry == nil ? nil : Undo(rows: failed, overseer: retry, computerUse: mapRetry)
        report(result, overseer: restored, computerUse: mapRestored, undo: true)
    }

    private func report(_ result: AgentPermissionSecureStore.ReviewedResult, overseer: Bool, computerUse: Bool, undo: Bool) {
        let names = result.completed.map(\.name) + (overseer ? ["Overseer"] : []) + (computerUse ? [Self.mapName] : [])
        var lines = [names.isEmpty ? "No changes made." : (undo ? "Restored: " : "Applied: ") + names.joined(separator: ", ") + "."]
        if !result.skipped.isEmpty {
            lines.append("Changed since review: " + result.skipped.joined(separator: ", ") + ".")
        }
        if !result.failed.isEmpty {
            lines.append("Could not read or save: " + result.failed.joined(separator: ", ") + ".")
        }
        if !undo, !result.skipped.isEmpty || !result.failed.isEmpty {
            lines.append("Stopped. Review again before applying anything else.")
        }
        message = lines.joined(separator: " ")
    }
}
