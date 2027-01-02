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

#if DEBUG
    @MainActor
    protocol AgentTranscriptHostingViewDebugInspecting: AnyObject {
        var isPresentationVisible: Bool { get }
        var hasPendingHiddenLayout: Bool { get }
        var forwardedNeedsLayoutCount: Int { get }
        var layoutPassCount: Int { get }
        func setPresentationVisible(_ visible: Bool)
    }
#endif

/// Child `NSHostingView` configured as a hard sizing barrier (`sizingOptions = []`,
/// no intrinsic content size, no ancestor constraint invalidation).
final class AgentTranscriptHostingView<Content: View>: NSHostingView<Content> {
    private(set) var isPresentationVisible = true
    private(set) var hasPendingHiddenLayout = false
    private var awaitsHideTransitionLayout = false

    #if DEBUG
        private(set) var forwardedNeedsLayoutCount = 0
        private(set) var layoutPassCount = 0
    #endif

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

    override var needsLayout: Bool {
        get { super.needsLayout }
        set {
            if !newValue {
                super.needsLayout = false
                return
            }
            guard !isPresentationVisible, !awaitsHideTransitionLayout, window != nil else {
                #if DEBUG
                    forwardedNeedsLayoutCount += 1
                #endif
                super.needsLayout = true
                return
            }
            hasPendingHiddenLayout = true
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        let sizeChanged = newSize != frame.size
        super.setFrameSize(newSize)
        if sizeChanged, !isPresentationVisible, !awaitsHideTransitionLayout, window != nil {
            hasPendingHiddenLayout = true
        }
    }

    override func setBoundsSize(_ newSize: NSSize) {
        let sizeChanged = newSize != bounds.size
        super.setBoundsSize(newSize)
        if sizeChanged, !isPresentationVisible, !awaitsHideTransitionLayout, window != nil {
            hasPendingHiddenLayout = true
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            hasPendingHiddenLayout = false
            awaitsHideTransitionLayout = false
        }
    }

    override func layout() {
        awaitsHideTransitionLayout = false
        hasPendingHiddenLayout = false
        #if DEBUG
            layoutPassCount += 1
        #endif
        super.layout()
    }

    func setPresentationVisible(_ visible: Bool) {
        guard isPresentationVisible != visible else { return }
        isPresentationVisible = visible
        if !visible {
            hasPendingHiddenLayout = false
            guard window != nil else {
                awaitsHideTransitionLayout = false
                return
            }
            awaitsHideTransitionLayout = true
            if !super.needsLayout {
                #if DEBUG
                    forwardedNeedsLayoutCount += 1
                #endif
                super.needsLayout = true
            }
            return
        }
        awaitsHideTransitionLayout = false
        guard hasPendingHiddenLayout else { return }
        hasPendingHiddenLayout = false
        guard window != nil else { return }
        #if DEBUG
            forwardedNeedsLayoutCount += 1
        #endif
        super.needsLayout = true
    }

    func resetPendingHiddenLayout() {
        hasPendingHiddenLayout = false
        awaitsHideTransitionLayout = false
    }
}

#if DEBUG
    extension AgentTranscriptHostingView: AgentTranscriptHostingViewDebugInspecting {}
#endif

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
        hostingView.setPresentationVisible(environment.windowIsPresentationVisible)
        return hostingView
    }

    func updateNSView(_ nsView: AgentTranscriptHostingView<Content>, context: Context) {
        let environment = AgentTranscriptHostEnvironment(context.environment)
        if let lastInputs = context.coordinator.lastInputs,
           let lastEnvironment = context.coordinator.lastEnvironment,
           lastInputs == inputs,
           lastEnvironment.matches(environment)
        {
            nsView.setPresentationVisible(environment.windowIsPresentationVisible)
            return
        }
        context.coordinator.lastInputs = inputs
        context.coordinator.lastEnvironment = environment
        nsView.rootView = content(environment)
        nsView.setPresentationVisible(environment.windowIsPresentationVisible)
    }

    static func dismantleNSView(_ nsView: AgentTranscriptHostingView<Content>, coordinator: Coordinator) {
        nsView.resetPendingHiddenLayout()
        coordinator.lastInputs = nil
        coordinator.lastEnvironment = nil
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        nsView _: AgentTranscriptHostingView<Content>,
        context _: Context
    ) -> CGSize? {
        AgentTranscriptFixedSizeHostSizing.resolvedSize(for: proposal)
    }
}
