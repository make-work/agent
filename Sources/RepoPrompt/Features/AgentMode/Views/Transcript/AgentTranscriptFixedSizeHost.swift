import AppKit
import RepoPromptDesignSystem
import RepoPromptInstrumentation
import SwiftUI

/// Pure sizing rule for `AgentTranscriptFixedSizeHost`.
/// Accepts only concrete finite dimensions from its parent proposal so hosted transcript rows
/// can never feed minimum, ideal, or maximum size back into the enclosing window.
enum AgentTranscriptFixedSizeHostSizing {
    static func resolvedSize(for proposal: ProposedViewSize) -> CGSize {
        CGSize(
            width: finiteDimension(proposal.width),
            height: finiteDimension(proposal.height)
        )
    }

    private static func finiteDimension(_ value: CGFloat?) -> CGFloat {
        guard let value, value.isFinite else { return 0 }
        return max(0, value)
    }
}

/// Child `NSHostingView` configured as a hard sizing barrier (`sizingOptions = []`,
/// no intrinsic content size, no ancestor constraint invalidation).
final class AgentTranscriptHostingView<Content: View>: NSHostingView<Content> {
    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
    }

    override func invalidateIntrinsicContentSize() {
        // Fixed-size host: transcript row growth stays inside this view and must not
        // invalidate ancestor AppKit constraints or window minimum size.
    }

    override var needsUpdateConstraints: Bool {
        get { false }
        set {
            // `NSHostingView` marks `needsUpdateConstraints` on every graph transaction even
            // with `sizingOptions = []`, which causes the enclosing `AppKitPlatformViewHost`
            // to schedule an outer `NSHostingView` layout pass on macOS 26+.
        }
    }
}

/// Explicit value bridge for SwiftUI environment entries needed inside the hosted transcript.
/// Avoids copying `EnvironmentValues` wholesale across `NSHostingView` boundaries, which would
/// leak the parent `ViewGraph`'s preference bridge back into the outer window.
@MainActor
struct AgentTranscriptHostEnvironment {
    let colorScheme: ColorScheme
    let controlActiveState: ControlActiveState
    let isEnabled: Bool
    let layoutDirection: LayoutDirection
    let windowIsPresentationVisible: Bool
    let font: Font?
    let fontScalePreset: FontScalePreset
    let perfRecorder: any AgentModePerfRecording
    let agentSessionLinkPresentationVM: AgentModeViewModel?
    let navigateToLoadedAgentSession: @MainActor (UUID) async -> Void

    init(_ environment: EnvironmentValues) {
        colorScheme = environment.colorScheme
        controlActiveState = environment.controlActiveState
        isEnabled = environment.isEnabled
        layoutDirection = environment.layoutDirection
        windowIsPresentationVisible = environment.windowIsPresentationVisible
        font = environment.font
        fontScalePreset = environment.repoPromptFontScalePreset
        perfRecorder = environment.agentModePerfRecorder
        agentSessionLinkPresentationVM = environment.agentSessionLinkPresentationVM
        navigateToLoadedAgentSession = environment.navigateToLoadedAgentSession
    }

    func matches(_ other: Self) -> Bool {
        colorScheme == other.colorScheme
            && controlActiveState == other.controlActiveState
            && isEnabled == other.isEnabled
            && layoutDirection == other.layoutDirection
            && windowIsPresentationVisible == other.windowIsPresentationVisible
            && font == other.font
            && fontScalePreset == other.fontScalePreset
            && Self.perfRecordersMatch(perfRecorder, other.perfRecorder)
            && agentSessionLinkPresentationVM === other.agentSessionLinkPresentationVM
    }

    private static func perfRecordersMatch(
        _ lhs: any AgentModePerfRecording,
        _ rhs: any AgentModePerfRecording
    ) -> Bool {
        guard type(of: lhs) == type(of: rhs) else { return false }
        if type(of: lhs) is AnyClass {
            return ObjectIdentifier(lhs as AnyObject) == ObjectIdentifier(rhs as AnyObject)
        }
        return true
    }
}

extension View {
    @MainActor
    func applyingTranscriptHostEnvironment(_ environment: AgentTranscriptHostEnvironment) -> some View {
        self
            .environment(\.colorScheme, environment.colorScheme)
            .environment(\.controlActiveState, environment.controlActiveState)
            .disabled(!environment.isEnabled)
            .environment(\.layoutDirection, environment.layoutDirection)
            .environment(\.windowIsPresentationVisible, environment.windowIsPresentationVisible)
            .environment(\.font, environment.font)
            .environment(\.repoPromptFontScalePreset, environment.fontScalePreset)
            .environment(\.agentModePerfRecorder, environment.perfRecorder)
            .environment(\.agentSessionLinkPresentationVM, environment.agentSessionLinkPresentationVM)
            .environment(\.navigateToLoadedAgentSession, environment.navigateToLoadedAgentSession)
    }
}

/// Hosts a transcript subtree in its own fixed-size `NSHostingView`.
/// `Color.clear` answers all parent `.zero`, `.unspecified`, and `.infinity` layout probes in O(1)
/// and places the overlay at the exact concrete viewport bounds, isolating transcript row growth
/// and preferences from the enclosing window's `NSHostingView`.
@MainActor
struct AgentTranscriptFixedSizeHost<Inputs: Equatable, Content: View>: View {
    let inputs: Inputs
    let content: @MainActor (AgentTranscriptHostEnvironment) -> Content

    var body: some View {
        Color.clear
            .overlay {
                AgentTranscriptFixedSizeRepresentable(inputs: inputs, content: content)
            }
    }
}

@MainActor
private struct AgentTranscriptFixedSizeRepresentable<Inputs: Equatable, Content: View>: NSViewRepresentable {
    let inputs: Inputs
    let content: @MainActor (AgentTranscriptHostEnvironment) -> Content

    @MainActor
    final class Coordinator {
        var lastInputs: Inputs?
        var lastEnvironment: AgentTranscriptHostEnvironment?
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> AgentTranscriptHostingView<Content> {
        let environment = AgentTranscriptHostEnvironment(context.environment)
        context.coordinator.lastInputs = inputs
        context.coordinator.lastEnvironment = environment
        let hostingView = AgentTranscriptHostingView(rootView: content(environment))
        hostingView.sizingOptions = []
        hostingView.sceneBridgingOptions = []
        return hostingView
    }

    func updateNSView(_ nsView: AgentTranscriptHostingView<Content>, context: Context) {
        let environment = AgentTranscriptHostEnvironment(context.environment)
        if let lastInputs = context.coordinator.lastInputs,
           let lastEnvironment = context.coordinator.lastEnvironment,
           lastInputs == inputs,
           lastEnvironment.matches(environment)
        {
            return
        }
        context.coordinator.lastInputs = inputs
        context.coordinator.lastEnvironment = environment
        nsView.rootView = content(environment)
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        nsView _: AgentTranscriptHostingView<Content>,
        context _: Context
    ) -> CGSize? {
        AgentTranscriptFixedSizeHostSizing.resolvedSize(for: proposal)
    }
}
