import RepoPromptDomainRuntime
import SwiftUI

/// Request identity for presenting `AgentSessionLinkPairEditorSheet`.
struct AgentSessionLinkPairEditorRequest: Identifiable, Equatable {
    let id = UUID()
    let firstEndpoint: DomainAgentSessionLinkEndpointIdentity
    let secondEndpoint: DomainAgentSessionLinkEndpointIdentity
}

/// Intentional Link & Edit UI with a single confirmation.
///
/// Always requires explicit user confirmation — never skipped by `suppressOversightLinkConfirmation`.
/// Cancel closes the sheet without changing any live or persisted link state.
struct AgentSessionLinkPairEditorSheet: View {
    let request: AgentSessionLinkPairEditorRequest
    var bridge: AgentSessionLinkRuntimeBridge = .shared
    let onDismiss: () -> Void

    @State private var snapshot: AgentSessionLinkPairEditorSnapshot?
    @State private var firstToSecond: DomainAgentSessionLinkLevel = .messages
    @State private var secondToFirst: DomainAgentSessionLinkLevel = .messages
    @State private var isLoading = true
    @State private var isWorking = false
    @State private var errorMessage: String?
    @State private var showUnlinkConfirmation = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if isLoading {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Loading link permissions…")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 160, alignment: .center)
            } else if let snapshot {
                editorContent(snapshot)
            } else {
                Text(errorMessage ?? AgentOversightUICopy.staleSelectionMessage)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Spacer(minLength: 0)
                    Button(AgentSessionLinkPairEditorCopy.cancelButtonTitle) { onDismiss() }
                        .keyboardShortcut(.cancelAction)
                }
            }
        }
        .padding(16)
        .frame(width: 480)
        .task(id: request.id) {
            await loadSnapshot()
        }
    }

    @ViewBuilder
    private func editorContent(_ snapshot: AgentSessionLinkPairEditorSnapshot) -> some View {
        let summary = snapshot.confirmationSummary(
            firstToSecond: firstToSecond,
            secondToFirst: secondToFirst
        )

        Text(
            snapshot.wasLinked
                ? AgentSessionLinkPairEditorCopy.editorTitleEdit
                : AgentSessionLinkPairEditorCopy.editorTitleNew
        )
        .font(.system(size: 14, weight: .semibold))

        Text(summary.sessionsLine)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.secondary)

        Text(AgentSessionLinkPairEditorCopy.wakeCostNotice)
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

        Divider()

        directionRow(
            holder: snapshot.firstName,
            subject: snapshot.secondName,
            selection: $firstToSecond,
            scopeID: snapshot.firstToSecondScopeID,
            disabled: isWorking || !snapshot.canSave
        )

        directionRow(
            holder: snapshot.secondName,
            subject: snapshot.firstName,
            selection: $secondToFirst,
            scopeID: snapshot.secondToFirstScopeID,
            disabled: isWorking || !snapshot.canSave
        )

        Text(AgentSessionLinkPairEditorCopy.observeAndManageLegend)
            .font(.system(size: 10))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

        Divider()

        // Single confirmation summary before Link/Save.
        VStack(alignment: .leading, spacing: 4) {
            Text("Confirmation summary")
                .font(.system(size: 11, weight: .semibold))
            ForEach(summary.beforeAfterLines, id: \.self) { line in
                Text(line)
                    .font(.system(size: 11))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(summary.fullAccessLine)
                .font(.system(size: 10))
                .foregroundStyle(snapshot.fullAccessEnabled ? .orange : .secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text(summary.independentScopesLine)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text(summary.turnCostLine)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))

        if snapshot.hasUnsavedWarning {
            Label(AgentSessionLinkPairEditorCopy.unsavedLinkWarning, systemImage: "exclamationmark.triangle")
                .font(.system(size: 10))
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        }

        if let blocker = snapshot.saveBlockerReason {
            Text(blocker)
                .font(.system(size: 11))
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        }

        if let errorMessage {
            Text(errorMessage)
                .font(.system(size: 11))
                .foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
        }

        if showUnlinkConfirmation, snapshot.canUnlink {
            VStack(alignment: .leading, spacing: 6) {
                Text("Unlinking removes every supporting link record for this pair (independent delegation scopes stay active):")
                    .font(.system(size: 10, weight: .medium))
                    .fixedSize(horizontal: false, vertical: true)
                ForEach(snapshot.supportingRecordDescriptions, id: \.self) { item in
                    Text("• \(item)")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
                HStack {
                    Button("Keep linked") { showUnlinkConfirmation = false }
                        .font(.system(size: 11))
                        .disabled(isWorking)
                    Button("Confirm unlink", role: .destructive) {
                        performUnlink(snapshot)
                    }
                    .font(.system(size: 11, weight: .medium))
                    .disabled(isWorking)
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
        }

        HStack(spacing: 8) {
            if snapshot.canUnlink, !showUnlinkConfirmation {
                Button(AgentSessionLinkPairEditorCopy.unlinkSessionsActionTitle, role: .destructive) {
                    showUnlinkConfirmation = true
                }
                .font(.system(size: 11))
                .disabled(isWorking)
            }

            Spacer(minLength: 0)

            if isWorking {
                ProgressView().controlSize(.small)
            }

            Button(AgentSessionLinkPairEditorCopy.cancelButtonTitle) {
                onDismiss()
            }
            .font(.system(size: 11))
            .keyboardShortcut(.cancelAction)
            .disabled(isWorking)

            Button(summary.confirmButtonTitle) {
                performSave(snapshot)
            }
            .font(.system(size: 11, weight: .medium))
            .keyboardShortcut(.defaultAction)
            .disabled(isWorking || !snapshot.canSave || (!summary.hasChanges && !snapshot.hasRedundantMessagesSlot))
        }
    }

    private func directionRow(
        holder: String,
        subject: String,
        selection: Binding<DomainAgentSessionLinkLevel>,
        scopeID: UUID?,
        disabled: Bool
    ) -> some View {
        let label = AgentSessionLinkPairEditorCopy.directionRowLabel(holder: holder, subject: subject)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(label)
                    .font(.system(size: 12, weight: .medium))
                Spacer(minLength: 0)
                if scopeID != nil {
                    Text(AgentSessionLinkPairEditorCopy.scopeLockedBadge)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.orange)
                }
            }
            Picker(label, selection: selection) {
                ForEach(DomainAgentSessionLinkLevel.allCases, id: \.self) { level in
                    Text(AgentSessionLinkPairEditorCopy.levelTitle(level)).tag(level)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .disabled(disabled || scopeID != nil)
            .accessibilityLabel(label)

            Text(
                scopeID != nil
                    ? AgentSessionLinkPairEditorCopy.scopeLockedExplanation
                    : AgentSessionLinkPairEditorCopy.levelExplanation(selection.wrappedValue)
            )
            .font(.system(size: 10))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func loadSnapshot() async {
        isLoading = true
        errorMessage = nil
        switch await AgentSessionLinkPairTransaction.prepare(
            first: request.firstEndpoint,
            second: request.secondEndpoint,
            bridge: bridge
        ) {
        case let .success(prepared):
            snapshot = prepared
            firstToSecond = prepared.currentFirstToSecond
            secondToFirst = prepared.currentSecondToFirst
        case let .failure(failure):
            snapshot = nil
            errorMessage = failure.message
        }
        isLoading = false
    }

    private func performSave(_ current: AgentSessionLinkPairEditorSnapshot) {
        guard !isWorking else { return }
        isWorking = true
        errorMessage = nil
        Task { @MainActor in
            let outcome = await AgentSessionLinkPairTransaction.commit(
                snapshot: current,
                firstToSecond: firstToSecond,
                secondToFirst: secondToFirst,
                bridge: bridge
            )
            isWorking = false
            switch outcome {
            case .applied, .unchanged:
                onDismiss()
            case let .stale(refreshed, message):
                if let refreshed {
                    snapshot = refreshed
                    firstToSecond = refreshed.currentFirstToSecond
                    secondToFirst = refreshed.currentSecondToFirst
                }
                errorMessage = message
            case let .failed(message):
                errorMessage = message
            }
        }
    }

    private func performUnlink(_ current: AgentSessionLinkPairEditorSnapshot) {
        guard !isWorking else { return }
        isWorking = true
        errorMessage = nil
        Task { @MainActor in
            let outcome = await AgentSessionLinkPairTransaction.unlink(
                first: current.firstEndpoint,
                second: current.secondEndpoint,
                expectedReferences: current.liveGrantReferences,
                expectedPairState: current.pairState,
                expectedPairReview: current.pairReview,
                bridge: bridge
            )
            isWorking = false
            switch outcome {
            case .applied, .unchanged:
                onDismiss()
            case let .stale(refreshed, message):
                if let refreshed {
                    snapshot = refreshed
                    firstToSecond = refreshed.currentFirstToSecond
                    secondToFirst = refreshed.currentSecondToFirst
                }
                showUnlinkConfirmation = false
                errorMessage = message
            case let .failed(message):
                errorMessage = message
            }
        }
    }
}
