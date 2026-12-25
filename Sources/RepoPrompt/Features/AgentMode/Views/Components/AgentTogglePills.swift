import RepoPromptAgentRuntime
import RepoPromptDesignSystem
import SwiftUI

@MainActor
private func togglePillContent(isOn: Bool, cornerRadius: CGFloat, @ViewBuilder content: () -> some View) -> some View {
    ZStack {
        if isOn {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(Color.accentColor.opacity(0.12))
        }
        content()
    }
}

// MARK: - Auto Edit Pill

struct AgentAutoEditPill: View {
    let isOn: Bool
    let onToggle: () -> Void

    @ObservedObject private var fontScale = FontScaleManager.shared
    private var fontPreset: FontScalePreset {
        fontScale.preset
    }

    private var tooltipText: String {
        if isOn {
            return "Auto Edit is on: apply_edits writes files immediately after the agent proposes them."
        }
        return "Auto Edit is off: apply_edits requires approval. If sandbox permissions still allow file edits, those changes bypass RepoPrompt review."
    }

    var body: some View {
        let cornerRadius = AgentPillMetrics.cornerRadius()
        let dotSize = fontPreset.scaledMetric(CGFloat(7))
        Button(action: onToggle) {
            HStack(spacing: 6) {
                Circle()
                    .fill(isOn ? Color.green : Color.secondary.opacity(0.35))
                    .frame(width: dotSize, height: dotSize)
                Text("Auto Edit")
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 12, weight: .medium))
                    .foregroundStyle(isOn ? Color.green : .secondary)
            }
            .padding(.horizontal, AgentPillMetrics.horizontalPadding())
            .frame(height: AgentPillMetrics.height())
            .agentPillSurface(cornerRadius: cornerRadius, strokeColor: isOn ? Color.green.opacity(0.35) : Color.secondary.opacity(0.15), lineWidth: isOn ? 0.8 : 0.5)
        }
        .buttonStyle(.plain)
        .hoverTooltip(tooltipText, .top)
    }
}

// MARK: - Interview Pill

struct AgentInterviewPill: View {
    let isOn: Bool
    let onToggle: () -> Void

    @ObservedObject private var fontScale = FontScaleManager.shared
    private var fontPreset: FontScalePreset {
        fontScale.preset
    }

    private var tooltipPlainText: String {
        if isOn {
            return "Interview on: Asks questions before starting"
        }
        return "Interview off: Work begins immediately"
    }

    private var tooltipText: AttributedString {
        var text = AttributedString(tooltipPlainText)
        if let range = text.range(of: isOn ? "on" : "off") {
            text[range].foregroundColor = isOn ? .green : .red
        }
        return text
    }

    private var accessibilityTraits: AccessibilityTraits {
        isOn ? [.isSelected] : []
    }

    var body: some View {
        let cornerRadius = AgentPillMetrics.cornerRadius()
        let size = AgentPillMetrics.height()
        Button(action: onToggle) {
            togglePillContent(isOn: isOn, cornerRadius: cornerRadius) {
                Image(systemName: isOn ? "questionmark.bubble.fill" : "questionmark.bubble")
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 12))
                    .foregroundStyle(isOn ? Color.accentColor : .secondary)
            }
            .frame(width: size, height: size)
            .agentPillSurface(cornerRadius: cornerRadius, strokeColor: isOn ? Color.accentColor.opacity(0.4) : Color.secondary.opacity(0.15), lineWidth: isOn ? 0.8 : 0.5)
        }
        .buttonStyle(.plain)
        .hoverTooltip(tooltipText, plainText: tooltipPlainText, .top)
        .accessibilityLabel("Interview")
        .accessibilityValue(isOn ? "On" : "Off")
        .accessibilityAddTraits(accessibilityTraits)
    }
}

/// Shared round control for the composer status row.
struct AgentIconTogglePill: View {
    let systemImage: String
    let isOn: Bool
    /// Drives only the outline; fill and icon color always follow `isOn`.
    let isOutlineHighlighted: Bool
    let isBusy: Bool
    let onToggle: () -> Void

    @ObservedObject private var fontScale = FontScaleManager.shared

    init(
        systemImage: String,
        isOn: Bool,
        isOutlineHighlighted: Bool? = nil,
        isBusy: Bool,
        onToggle: @escaping () -> Void
    ) {
        self.systemImage = systemImage
        self.isOn = isOn
        self.isOutlineHighlighted = isOutlineHighlighted ?? isOn
        self.isBusy = isBusy
        self.onToggle = onToggle
    }

    var body: some View {
        let cornerRadius = AgentPillMetrics.cornerRadius()
        let size = AgentPillMetrics.height()
        Button(action: onToggle) {
            togglePillContent(isOn: isOn, cornerRadius: cornerRadius) {
                if isBusy {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: systemImage)
                        .font(fontScale.preset.swiftUIFont(sizeAtNormal: 14, weight: .semibold))
                        .foregroundStyle(isOn ? Color.accentColor : .secondary)
                }
            }
            .frame(width: size, height: size)
            .agentPillSurface(cornerRadius: cornerRadius, strokeColor: isOutlineHighlighted ? Color.accentColor.opacity(0.4) : Color.secondary.opacity(0.15), lineWidth: isOutlineHighlighted ? 0.8 : 0.5)
        }
        .buttonStyle(.plain)
    }
}
