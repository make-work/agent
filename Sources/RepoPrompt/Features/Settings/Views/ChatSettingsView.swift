import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDesignSystem
import RepoPromptDomainRuntime
import RepoPromptSettingsCore
import RepoPromptSettingsUI
import RepoPromptShared
import SwiftUI

struct ChatSettingsView: View {
    @AppStorage(SettingKeys.agentModeShowComposeTabsWithoutAgentSessions)
    private var showComposeTabsWithoutAgentSessions = false

    @State private var handoffInstructionsDraft = ""
    @State private var handoffInstructionsBaseline = ""
    @State private var handoffInstructionsLastObservedStoredValue = ""
    @State private var handoffInstructionsHaveExternalConflict = false
    @State private var handoffInstructionsAreInitialized = false
    @State private var handoffInstructionsExternalUpdateTick = 0
    @ObservedObject private var globalSettings = GlobalSettingsStore.shared
    @Environment(\.repoPromptFontScalePreset) private var fontPreset

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: fontPreset.scaledClamped(16, max: 24)) {
                agentChatsCard
                FeatureSwitch(feature: .spotlight)
                FeatureSwitch(feature: .history)
                historySection
                Divider()
                subAgentSupervisionCard
                providerCleanupActionCard
                Divider()
                handoffInstructionsCard
            }
            .padding(fontPreset.scaledClamped(20, max: 28))
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .onAppear {
            initializeHandoffInstructionsDraft()
        }
        .onChange(of: globalSettings.agentSessionHandoffInstructions()) { _, newValue in
            reconcileHandoffInstructionsStoreChange(newValue)
        }
        .onDisappear {
            handoffInstructionsAreInitialized = false
        }
    }

    private var historyIdleThresholdDoubleBinding: Binding<Double> {
        Binding(
            get: { Double(globalSettings.historyIdleThresholdMinutes()) },
            set: { globalSettings.setHistoryIdleThresholdMinutes(Int($0)) }
        )
    }

    private var historySection: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("History")
                .font(.title3)
                .fontWeight(.semibold)

            SettingSection(
                title: "Time Tracking",
                description: "Longer gaps count as idle in time reports."
            ) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Default idle threshold")
                    HStack {
                        Text("0")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .frame(width: 25)
                        Slider(value: historyIdleThresholdDoubleBinding, in: 0 ... 60, step: 1)
                            .accessibilityLabel("Default idle threshold")
                            .accessibilityValue("\(Int(historyIdleThresholdDoubleBinding.wrappedValue)) minutes")
                        Text("\(Int(historyIdleThresholdDoubleBinding.wrappedValue)) min")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .frame(width: 45, alignment: .trailing)
                    }
                }
            }
        }
        .padding(.horizontal, 4)
    }

    // MARK: - Agent Chats

    private var agentChatsCard: some View {
        HStack(alignment: .top, spacing: fontPreset.scaledClamped(12, max: 18)) {
            Image(systemName: "bubble.left")
                .font(fontPreset.swiftUIFont(sizeAtNormal: 17))
                .frame(width: fontPreset.scaledClamped(22, max: 30), alignment: .center)
                .foregroundColor(.accentColor)

            VStack(alignment: .leading, spacing: fontPreset.scaledClamped(6, max: 10)) {
                Text("Chat list")
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 13, weight: .semibold))

                Toggle("Show chats created by MCP tools", isOn: $showComposeTabsWithoutAgentSessions)
                    .toggleStyle(.switch)

                Text("Include chats before their first agent run.")
                    .font(fontPreset.captionFont)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: fontPreset.scaledClamped(10, max: 14))
        }
        .padding(.vertical, fontPreset.scaledClamped(6, max: 10))
    }

    // MARK: - Provider cleanup

    private var subAgentSupervisionCard: some View {
        HStack(alignment: .top, spacing: fontPreset.scaledClamped(12, max: 18)) {
            Image(systemName: "clock.arrow.circlepath")
                .font(fontPreset.swiftUIFont(sizeAtNormal: 17))
                .frame(width: fontPreset.scaledClamped(22, max: 30), alignment: .center)
                .foregroundColor(.accentColor)

            VStack(alignment: .leading, spacing: fontPreset.scaledClamped(6, max: 10)) {
                Text("Subagents")
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 13, weight: .semibold))

                Picker("Default subagent wait", selection: subagentDefaultWaitBinding) {
                    ForEach(MCPTimeoutPolicy.supportedSubagentDefaultWaitSeconds, id: \.self) { seconds in
                        Text(subagentDefaultWaitMenuLabel(for: seconds)).tag(seconds)
                    }
                }
                .pickerStyle(.menu)
                .font(fontPreset.swiftUIFont(sizeAtNormal: 12))
                .accessibilityLabel("Default subagent wait")

                Text("Shorter waits can use more turns. Agents can override this per task.")
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 12))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: fontPreset.scaledClamped(10, max: 14))
        }
        .padding(.vertical, fontPreset.scaledClamped(6, max: 10))
    }

    private func subagentDefaultWaitMenuLabel(for seconds: Int) -> String {
        let minutes = seconds / 60
        if seconds == Int(MCPTimeoutPolicy.agentLifecycleDefaultWaitSeconds) {
            return "\(minutes) min (default)"
        }
        return "\(minutes) min"
    }

    private var subagentDefaultWaitBinding: Binding<Int> {
        Binding(
            get: { globalSettings.subagentDefaultWaitSeconds() },
            set: { globalSettings.setSubagentDefaultWaitSeconds($0) }
        )
    }

    private var providerCleanupActionCard: some View {
        VStack(alignment: .leading, spacing: fontPreset.scaledClamped(8, max: 12)) {
            HStack(alignment: .top, spacing: fontPreset.scaledClamped(12, max: 18)) {
                Image(systemName: "archivebox")
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 17))
                    .frame(width: fontPreset.scaledClamped(22, max: 30), alignment: .center)
                    .foregroundColor(.accentColor)
                VStack(alignment: .leading, spacing: fontPreset.scaledClamped(6, max: 10)) {
                    Text("When I delete a chat")
                        .font(fontPreset.swiftUIFont(sizeAtNormal: 13, weight: .semibold))
                    Text("Local deletion still works if the provider can’t remove its copy.")
                        .font(fontPreset.swiftUIFont(sizeAtNormal: 12))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Picker("Ask the provider to", selection: providerCleanupActionBinding) {
                        Text("Archive").tag(ProviderConversationCleanupAction.archive)
                        Text("Delete").tag(ProviderConversationCleanupAction.delete)
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 220)
                }
                Spacer(minLength: fontPreset.scaledClamped(10, max: 14))
            }
            .padding(.vertical, fontPreset.scaledClamped(6, max: 10))
        }
    }

    private var providerCleanupActionBinding: Binding<ProviderConversationCleanupAction> {
        Binding(
            get: { globalSettings.providerConversationCleanupAction() },
            set: { globalSettings.setProviderConversationCleanupAction($0) }
        )
    }

    // MARK: - Handoff Instructions

    private var handoffInstructionsCard: some View {
        HStack(alignment: .top, spacing: fontPreset.scaledClamped(12, max: 18)) {
            Image(systemName: "doc.on.clipboard")
                .font(fontPreset.swiftUIFont(sizeAtNormal: 17))
                .frame(width: fontPreset.scaledClamped(22, max: 30), alignment: .center)
                .foregroundColor(.accentColor)

            VStack(alignment: .leading, spacing: fontPreset.scaledClamped(8, max: 12)) {
                Text("Handoff Instructions")
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 13, weight: .semibold))

                Text("Added to every handoff.")
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 12))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                TextKitView(
                    text: $handoffInstructionsDraft,
                    wrapLines: true,
                    externalUpdateTick: handoffInstructionsExternalUpdateTick
                )
                .frame(height: fontPreset.scaledClamped(150, max: 190))
                .overlay(
                    RoundedRectangle(cornerRadius: 5)
                        .stroke(Color.secondary.opacity(0.3), lineWidth: 1)
                )
                .accessibilityLabel("Handoff instructions")

                Text(handoffInstructionsValidationMessage)
                    .font(fontPreset.captionFont)
                    .foregroundColor(handoffInstructionsAreValid ? .secondary : .red)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel(handoffInstructionsValidationMessage)

                if handoffInstructionsHaveExternalConflict {
                    Text("The saved default changed elsewhere. Saving will replace the newer saved value.")
                        .font(fontPreset.captionFont)
                        .foregroundColor(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if globalSettings.persistenceBlockReason != nil {
                    Label(
                        "Changes are active for this launch, but global settings cannot be saved. Use the existing global settings recovery warning to restore persistence.",
                        systemImage: "exclamationmark.triangle.fill"
                    )
                    .font(fontPreset.captionFont)
                    .foregroundColor(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityElement(children: .combine)
                }

                HStack(spacing: fontPreset.scaledClamped(8, max: 12)) {
                    Button("Save") {
                        saveHandoffInstructions()
                    }
                    .disabled(!handoffInstructionsCanSave)

                    Button("Clear Saved Instructions", role: .destructive) {
                        clearHandoffInstructions()
                    }
                    .disabled(!handoffInstructionsCanClear)
                }
            }

            Spacer(minLength: fontPreset.scaledClamped(10, max: 14))
        }
        .padding(.vertical, fontPreset.scaledClamped(6, max: 10))
    }

    private var handoffInstructionsValidation: AgentSessionHandoffInstructionsPolicy.Validation {
        AgentSessionHandoffInstructionsPolicy.validation(of: handoffInstructionsDraft)
    }

    private var handoffInstructionsAreValid: Bool {
        if case .valid = handoffInstructionsValidation {
            return true
        }
        return false
    }

    private var handoffInstructionsValidationMessage: String {
        switch handoffInstructionsValidation {
        case let .valid(count):
            "\(count.formatted()) / \(AgentSessionHandoffInstructionsPolicy.maximumCharacterCount.formatted()) characters"
        case let .tooLong(count, maximum):
            "\(count.formatted()) / \(maximum.formatted()) characters — shorten the instructions before saving."
        }
    }

    private var handoffInstructionsCanSave: Bool {
        handoffInstructionsAreInitialized
            && handoffInstructionsDraft != handoffInstructionsBaseline
            && handoffInstructionsAreValid
    }

    private var handoffInstructionsCanClear: Bool {
        handoffInstructionsAreInitialized
            && (!handoffInstructionsDraft.isEmpty || !handoffInstructionsLastObservedStoredValue.isEmpty)
    }

    private func initializeHandoffInstructionsDraft() {
        let storedValue = globalSettings.agentSessionHandoffInstructions()
        handoffInstructionsDraft = storedValue
        handoffInstructionsBaseline = storedValue
        handoffInstructionsLastObservedStoredValue = storedValue
        handoffInstructionsHaveExternalConflict = false
        handoffInstructionsAreInitialized = true
        handoffInstructionsExternalUpdateTick &+= 1
    }

    private func reconcileHandoffInstructionsStoreChange(_ storedValue: String) {
        guard handoffInstructionsAreInitialized,
              storedValue != handoffInstructionsLastObservedStoredValue
        else { return }

        handoffInstructionsLastObservedStoredValue = storedValue

        if storedValue == handoffInstructionsDraft {
            handoffInstructionsBaseline = storedValue
            handoffInstructionsHaveExternalConflict = false
            handoffInstructionsExternalUpdateTick &+= 1
        } else if handoffInstructionsDraft == handoffInstructionsBaseline {
            handoffInstructionsDraft = storedValue
            handoffInstructionsBaseline = storedValue
            handoffInstructionsHaveExternalConflict = false
            handoffInstructionsExternalUpdateTick &+= 1
        } else {
            handoffInstructionsHaveExternalConflict = true
        }
    }

    private func saveHandoffInstructions() {
        guard handoffInstructionsCanSave,
              globalSettings.setAgentSessionHandoffInstructions(handoffInstructionsDraft)
        else { return }

        handoffInstructionsBaseline = handoffInstructionsDraft
        handoffInstructionsLastObservedStoredValue = handoffInstructionsDraft
        handoffInstructionsHaveExternalConflict = false
    }

    private func clearHandoffInstructions() {
        guard handoffInstructionsCanClear,
              globalSettings.setAgentSessionHandoffInstructions("")
        else { return }

        handoffInstructionsDraft = ""
        handoffInstructionsBaseline = ""
        handoffInstructionsLastObservedStoredValue = ""
        handoffInstructionsHaveExternalConflict = false
        handoffInstructionsExternalUpdateTick &+= 1
    }
}
