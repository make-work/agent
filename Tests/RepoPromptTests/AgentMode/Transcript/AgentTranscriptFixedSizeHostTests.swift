import AppKit
@testable import RepoPromptApp
import RepoPromptDesignSystem
import SwiftUI
import XCTest

@MainActor
final class AgentTranscriptFixedSizeHostTests: XCTestCase {
    private struct TestTranscriptPreferenceKey: PreferenceKey {
        static var defaultValue: Int {
            0
        }

        static func reduce(value: inout Int, nextValue: () -> Int) {
            value += nextValue()
        }
    }

    @MainActor
    private final class GrowingTranscriptStore: ObservableObject {
        @Published var rowCount = 1
        @Published var preferenceToken = 1
    }

    @MainActor
    private final class OuterShellModel: ObservableObject {
        @Published var composerInset: CGFloat = 0
        @Published var presentationVisible = true
        @Published var isTranscriptMounted = true
        @Published var unrelatedTick = 0
    }

    @MainActor
    private final class ProbeRecorder {
        var outerBodyCount = 0
        var innerBodyCount = 0
        var lastRowCount = 0
        var lastInset: CGFloat = -1
        var lastPresentationVisible = false
        var observedOuterPreference = 0
        var preservedTokens: [UUID] = []
    }

    private final class CountingOuterHostingView<Content: View>: NSHostingView<Content> {
        var layoutCount = 0

        override func layout() {
            layoutCount += 1
            super.layout()
        }
    }

    private struct HostedTranscriptContent: View {
        @ObservedObject var store: GrowingTranscriptStore
        let inset: CGFloat
        let recorder: ProbeRecorder
        @Environment(\.windowIsPresentationVisible) private var presentationVisible
        @State private var preservedToken = UUID()

        var body: some View {
            let _ = {
                recorder.innerBodyCount += 1
                recorder.lastRowCount = store.rowCount
                recorder.lastInset = inset
                recorder.lastPresentationVisible = presentationVisible
                if recorder.preservedTokens.last != preservedToken {
                    recorder.preservedTokens.append(preservedToken)
                }
            }()
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(0 ..< store.rowCount, id: \.self) { index in
                        Color.clear
                            .frame(minWidth: 1200, minHeight: 100)
                            .accessibilityIdentifier("row-\(index)")
                    }
                }
            }
            .preference(key: TestTranscriptPreferenceKey.self, value: store.preferenceToken)
        }
    }

    private struct OuterDetailHarness: View {
        @ObservedObject var outer: OuterShellModel
        let transcriptStore: GrowingTranscriptStore
        let recorder: ProbeRecorder
        let composerHeight: CGFloat

        var body: some View {
            let _ = (recorder.outerBodyCount += 1)
            let _ = outer.unrelatedTick
            VStack(spacing: 0) {
                AgentTranscriptFixedSizeHost(inputs: outer.composerInset) { environment in
                    HostedTranscriptContent(
                        store: transcriptStore,
                        inset: outer.composerInset,
                        recorder: recorder
                    )
                    .applyingTranscriptHostEnvironment(environment)
                }
                Color.clear
                    .frame(height: composerHeight)
            }
            .environment(\.windowIsPresentationVisible, outer.presentationVisible)
        }
    }

    private func findInnerTranscriptHostingView(in root: NSView) -> NSView? {
        for subview in root.subviews {
            if String(describing: type(of: subview)).hasPrefix("AgentTranscriptHostingView") {
                return subview
            }
            if let nested = findInnerTranscriptHostingView(in: subview) {
                return nested
            }
        }
        return nil
    }

    private func pumpRunLoop(turns: Int = 6) {
        for _ in 0 ..< turns {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
    }

    func testFixedSizeHostSizingClampsNonFiniteAndUnspecifiedProposals() {
        XCTAssertEqual(AgentTranscriptFixedSizeHostSizing.resolvedSize(for: .zero), .zero)
        XCTAssertEqual(AgentTranscriptFixedSizeHostSizing.resolvedSize(for: .unspecified), .zero)
        XCTAssertEqual(AgentTranscriptFixedSizeHostSizing.resolvedSize(for: .infinity), .zero)
        XCTAssertEqual(
            AgentTranscriptFixedSizeHostSizing.resolvedSize(for: ProposedViewSize(width: -40, height: .nan)),
            .zero
        )
        XCTAssertEqual(
            AgentTranscriptFixedSizeHostSizing.resolvedSize(for: ProposedViewSize(width: 640, height: 480)),
            CGSize(width: 640, height: 480)
        )
    }

    func testGrowingTranscriptRowsDoNotInvalidateOuterHostOrMinSize() throws {
        _ = NSApplication.shared
        let outer = OuterShellModel()
        let transcriptStore = GrowingTranscriptStore()
        let recorder = ProbeRecorder()
        let composerHeight: CGFloat = 60

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 480),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let outerHost = CountingOuterHostingView(
            rootView: OuterDetailHarness(
                outer: outer,
                transcriptStore: transcriptStore,
                recorder: recorder,
                composerHeight: composerHeight
            )
        )
        outerHost.frame = window.contentLayoutRect
        outerHost.autoresizingMask = [.width, .height]
        window.contentView = outerHost
        outerHost.layoutSubtreeIfNeeded()
        pumpRunLoop()

        let innerHost = try XCTUnwrap(findInnerTranscriptHostingView(in: outerHost))
        XCTAssertEqual(
            innerHost.intrinsicContentSize,
            NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
        )
        XCTAssertEqual(innerHost.frame.width, 600, accuracy: 0.5)
        XCTAssertEqual(innerHost.frame.height, 420, accuracy: 0.5)

        let baselineFittingSize = outerHost.fittingSize
        // Rows request minWidth 1200 inside the transcript, but the fixed-size host must not expand the outer window.
        XCTAssertLessThan(baselineFittingSize.width, 100)
        XCTAssertEqual(recorder.observedOuterPreference, 0)

        let outerBodyBefore = recorder.outerBodyCount
        let outerLayoutBefore = outerHost.layoutCount
        let innerBodyBefore = recorder.innerBodyCount

        transcriptStore.rowCount = 25
        transcriptStore.preferenceToken = 99
        innerHost.layoutSubtreeIfNeeded()
        pumpRunLoop()

        XCTAssertGreaterThan(recorder.innerBodyCount, innerBodyBefore)
        XCTAssertEqual(recorder.lastRowCount, 25)
        XCTAssertEqual(recorder.outerBodyCount, outerBodyBefore)
        XCTAssertEqual(outerHost.layoutCount, outerLayoutBefore)
        XCTAssertEqual(outerHost.fittingSize, baselineFittingSize)
        XCTAssertEqual(recorder.observedOuterPreference, 0)
    }

    func testHostedPreferencesDoNotBridgeToOuterHostBeforeMacOS26() throws {
        // On macOS 26+, SwiftUI unconditionally bridges PreferenceKey across NSViewRepresentable's
        // AppKitPlatformViewHost into descendant NSHostingViews via inheritedGraphTraits with no public opt-out.
        guard #unavailable(macOS 26.0) else {
            return
        }

        _ = NSApplication.shared
        let outer = OuterShellModel()
        let transcriptStore = GrowingTranscriptStore()
        let recorder = ProbeRecorder()
        let composerHeight: CGFloat = 60

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 480),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let outerHost = CountingOuterHostingView(
            rootView: OuterDetailHarness(
                outer: outer,
                transcriptStore: transcriptStore,
                recorder: recorder,
                composerHeight: composerHeight
            )
            .onPreferenceChange(TestTranscriptPreferenceKey.self) { value in
                recorder.observedOuterPreference = value
            }
        )
        outerHost.frame = window.contentLayoutRect
        outerHost.autoresizingMask = [.width, .height]
        window.contentView = outerHost
        outerHost.layoutSubtreeIfNeeded()
        pumpRunLoop()

        let innerHost = try XCTUnwrap(findInnerTranscriptHostingView(in: outerHost))
        XCTAssertEqual(recorder.observedOuterPreference, 0)

        let outerLayoutBefore = outerHost.layoutCount
        transcriptStore.rowCount = 25
        transcriptStore.preferenceToken = 99
        innerHost.layoutSubtreeIfNeeded()
        pumpRunLoop()

        XCTAssertEqual(outerHost.layoutCount, outerLayoutBefore)
        XCTAssertEqual(recorder.observedOuterPreference, 0)
    }

    func testHostedChildAutoLayoutViewUpdatesInsideFixedSizeHost() {
        final class AutoLayoutChildView: NSView {
            let label = NSTextField(labelWithString: "Initial")
            let widthConstraint: NSLayoutConstraint
            var updateConstraintsCalls = 0

            override init(frame: NSRect) {
                widthConstraint = label.widthAnchor.constraint(equalToConstant: 100)
                super.init(frame: frame)
                label.translatesAutoresizingMaskIntoConstraints = false
                addSubview(label)
                NSLayoutConstraint.activate([
                    label.leadingAnchor.constraint(equalTo: leadingAnchor),
                    label.topAnchor.constraint(equalTo: topAnchor),
                    widthConstraint,
                    label.heightAnchor.constraint(equalToConstant: 24)
                ])
            }

            @available(*, unavailable)
            required init?(coder _: NSCoder) {
                fatalError("init(coder:) has not been implemented")
            }

            override func updateConstraints() {
                updateConstraintsCalls += 1
                super.updateConstraints()
            }
        }

        struct ChildRepresentable: NSViewRepresentable {
            let width: CGFloat
            let view: AutoLayoutChildView

            func makeNSView(context _: Context) -> AutoLayoutChildView {
                view
            }

            func updateNSView(_ nsView: AutoLayoutChildView, context _: Context) {
                nsView.widthConstraint.constant = width
                nsView.needsUpdateConstraints = true
                nsView.needsLayout = true
            }
        }

        @MainActor
        final class ChildWidthStore: ObservableObject {
            @Published var width: CGFloat = 100
        }

        struct ChildHostContent: View {
            @ObservedObject var store: ChildWidthStore
            let childView: AutoLayoutChildView

            var body: some View {
                ScrollView {
                    ChildRepresentable(width: store.width, view: childView)
                        .frame(width: 400, height: 40)
                }
            }
        }

        _ = NSApplication.shared
        let store = ChildWidthStore()
        let childView = AutoLayoutChildView(frame: .zero)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 480),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let outerHost = CountingOuterHostingView(
            rootView: VStack(spacing: 0) {
                AgentTranscriptFixedSizeHost(inputs: 0) { environment in
                    ChildHostContent(store: store, childView: childView)
                        .applyingTranscriptHostEnvironment(environment)
                }
                Color.clear.frame(height: 60)
            }
        )
        outerHost.frame = window.contentLayoutRect
        outerHost.autoresizingMask = [.width, .height]
        window.contentView = outerHost
        outerHost.layoutSubtreeIfNeeded()
        pumpRunLoop()

        let initialWidth = childView.label.frame.width
        let initialUpdateCalls = childView.updateConstraintsCalls
        XCTAssertGreaterThan(initialWidth, 90)
        XCTAssertLessThan(initialWidth, 120)

        store.width = 250
        pumpRunLoop()

        XCTAssertGreaterThan(childView.updateConstraintsCalls, initialUpdateCalls)
        XCTAssertGreaterThan(childView.label.frame.width, 240)
    }

    func testOuterResizeAndInputUpdatesPropagateWithoutResettingInnerState() throws {
        _ = NSApplication.shared
        let outer = OuterShellModel()
        let transcriptStore = GrowingTranscriptStore()
        let recorder = ProbeRecorder()
        let composerHeight: CGFloat = 60

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 480),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let outerHost = CountingOuterHostingView(
            rootView: OuterDetailHarness(
                outer: outer,
                transcriptStore: transcriptStore,
                recorder: recorder,
                composerHeight: composerHeight
            )
        )
        outerHost.frame = window.contentLayoutRect
        outerHost.autoresizingMask = [.width, .height]
        window.contentView = outerHost
        outerHost.layoutSubtreeIfNeeded()
        pumpRunLoop()

        let innerHost = try XCTUnwrap(findInnerTranscriptHostingView(in: outerHost))
        XCTAssertEqual(recorder.lastInset, 0)
        XCTAssertTrue(recorder.lastPresentationVisible)
        XCTAssertEqual(recorder.preservedTokens.count, 1)

        // Unrelated outer redraws must not reassign rootView or re-evaluate the hosted transcript.
        let innerBodyBeforeUnrelated = recorder.innerBodyCount
        outer.unrelatedTick += 1
        outerHost.layoutSubtreeIfNeeded()
        pumpRunLoop()
        XCTAssertEqual(recorder.innerBodyCount, innerBodyBeforeUnrelated)

        // Resizing the outer window resizes the inner transcript host to the exact area above the composer bar.
        window.setContentSize(NSSize(width: 820, height: 660))
        outerHost.frame = window.contentLayoutRect
        outerHost.layoutSubtreeIfNeeded()
        pumpRunLoop()
        XCTAssertEqual(innerHost.frame.width, 820, accuracy: 0.5)
        XCTAssertEqual(innerHost.frame.height, 600, accuracy: 0.5)

        // Updating outer composer inset and bridged environment reaches the inner view without resetting @State.
        outer.composerInset = 48
        outer.presentationVisible = false
        outerHost.layoutSubtreeIfNeeded()
        innerHost.layoutSubtreeIfNeeded()
        pumpRunLoop()
        XCTAssertEqual(recorder.lastInset, 48)
        XCTAssertFalse(recorder.lastPresentationVisible)
        XCTAssertEqual(recorder.preservedTokens.count, 1)
    }

    func testHiddenTranscriptHostCoalescesLayoutRequestsForMixedHeight120And121EntryStacks() throws {
        struct MixedHeightRow: Identifiable {
            let id: Int
            let height: CGFloat
        }

        @MainActor
        final class MixedHeightStore: ObservableObject {
            @Published var rows: [MixedHeightRow]

            init(count: Int) {
                rows = (0 ..< count).map { index in
                    MixedHeightRow(id: index, height: index.isMultiple(of: 5) ? 420 : 54)
                }
            }

            func appendRow() {
                let nextID = rows.count
                rows.append(MixedHeightRow(id: nextID, height: nextID.isMultiple(of: 5) ? 420 : 54))
            }
        }

        struct SelectableTextWitness: NSViewRepresentable {
            let textView: NSTextView

            func makeNSView(context _: Context) -> NSTextView {
                textView
            }

            func updateNSView(_: NSTextView, context _: Context) {}
        }

        struct MixedHeightTranscriptContent: View {
            @ObservedObject var store: MixedHeightStore
            let inset: CGFloat
            let recorder: ProbeRecorder
            let selectionWitness: NSTextView
            @Environment(\.windowIsPresentationVisible) private var presentationVisible
            @State private var preservedToken = UUID()

            var body: some View {
                let _ = {
                    recorder.innerBodyCount += 1
                    recorder.lastRowCount = store.rows.count
                    recorder.lastInset = inset
                    recorder.lastPresentationVisible = presentationVisible
                    if recorder.preservedTokens.last != preservedToken {
                        recorder.preservedTokens.append(preservedToken)
                    }
                }()
                ScrollView {
                    TranscriptRowStack(rows: store.rows, spacing: 8) { row in
                        if row.id == 2 {
                            SelectableTextWitness(textView: selectionWitness)
                                .frame(maxWidth: .infinity)
                                .frame(height: row.height)
                                .accessibilityIdentifier("mixed-row-\(row.id)")
                        } else {
                            Color.clear
                                .frame(maxWidth: .infinity)
                                .frame(height: row.height)
                                .accessibilityIdentifier("mixed-row-\(row.id)")
                        }
                    }
                }
            }
        }

        struct MixedHeightOuterHarness: View {
            @ObservedObject var outer: OuterShellModel
            let store: MixedHeightStore
            let recorder: ProbeRecorder
            let selectionWitness: NSTextView
            let composerHeight: CGFloat

            var body: some View {
                let _ = (recorder.outerBodyCount += 1)
                VStack(spacing: 0) {
                    if outer.isTranscriptMounted {
                        AgentTranscriptFixedSizeHost(inputs: outer.composerInset) { environment in
                            MixedHeightTranscriptContent(
                                store: store,
                                inset: outer.composerInset,
                                recorder: recorder,
                                selectionWitness: selectionWitness
                            )
                            .applyingTranscriptHostEnvironment(environment)
                        }
                    } else {
                        Color.clear
                    }
                    Color.clear
                        .frame(height: composerHeight)
                }
                .environment(\.windowIsPresentationVisible, outer.presentationVisible)
            }
        }

        func findScrollView(in root: NSView) -> NSScrollView? {
            if let scrollView = root as? NSScrollView {
                return scrollView
            }
            for subview in root.subviews {
                if let found = findScrollView(in: subview) {
                    return found
                }
            }
            return nil
        }

        _ = NSApplication.shared
        for initialCount in [120, 121] {
            let outer = OuterShellModel()
            let store = MixedHeightStore(count: initialCount)
            let recorder = ProbeRecorder()
            let selectionWitness = NSTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 54))
            selectionWitness.string = "Preserved transcript selection witness"
            let composerHeight: CGFloat = 60

            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 640, height: 500),
                styleMask: [.titled, .resizable],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            defer {
                window.contentView = nil
                window.close()
            }

            let outerHost = CountingOuterHostingView(
                rootView: MixedHeightOuterHarness(
                    outer: outer,
                    store: store,
                    recorder: recorder,
                    selectionWitness: selectionWitness,
                    composerHeight: composerHeight
                )
            )
            outerHost.frame = window.contentLayoutRect
            outerHost.autoresizingMask = [.width, .height]
            window.contentView = outerHost
            outerHost.layoutSubtreeIfNeeded()
            pumpRunLoop()

            let innerHost = try XCTUnwrap(findInnerTranscriptHostingView(in: outerHost))
            let inspectable = try XCTUnwrap(innerHost as? any AgentTranscriptHostingViewDebugInspecting)
            let scrollView = try XCTUnwrap(findScrollView(in: innerHost))
            let anchorOffset = NSPoint(x: 0, y: 180)
            scrollView.contentView.scroll(to: anchorOffset)
            scrollView.reflectScrolledClipView(scrollView.contentView)
            let expectedSelection = NSRange(location: 10, length: 10)
            selectionWitness.setSelectedRange(expectedSelection)
            pumpRunLoop()
            let settledOrigin = scrollView.contentView.bounds.origin

            // Hide while attached and settle the visibility transition.
            outer.presentationVisible = false
            outerHost.layoutSubtreeIfNeeded()
            innerHost.layoutSubtreeIfNeeded()
            pumpRunLoop()
            XCTAssertFalse(recorder.lastPresentationVisible, "count=\(initialCount) should receive hide transition")
            XCTAssertFalse(inspectable.isPresentationVisible)
            XCTAssertFalse(innerHost.needsLayout, "count=\(initialCount) should settle clean before hidden burst")

            let innerBodyBeforeHiddenBurst = recorder.innerBodyCount
            let forwardedBeforeHiddenBurst = inspectable.forwardedNeedsLayoutCount
            let layoutPassesBeforeHiddenBurst = inspectable.layoutPassCount

            // Inject 100 hidden layout requests, an outer input update, and a resize while hidden.
            var forwardedHiddenNeedsLayoutCount = 0
            for _ in 0 ..< 100 {
                innerHost.needsLayout = true
                if innerHost.needsLayout {
                    forwardedHiddenNeedsLayoutCount += 1
                    innerHost.needsLayout = false
                }
            }
            outer.composerInset = 36
            window.setContentSize(NSSize(width: 820, height: 660))
            outerHost.frame = window.contentLayoutRect
            outerHost.layoutSubtreeIfNeeded()
            pumpRunLoop()

            XCTAssertEqual(
                forwardedHiddenNeedsLayoutCount,
                0,
                "count=\(initialCount) must coalesce hidden needsLayout=true requests without forwarding to AppKit"
            )
            XCTAssertEqual(
                inspectable.forwardedNeedsLayoutCount,
                forwardedBeforeHiddenBurst,
                "count=\(initialCount) must forward 0 needsLayout=true calls while hidden"
            )
            XCTAssertEqual(
                inspectable.layoutPassCount,
                layoutPassesBeforeHiddenBurst,
                "count=\(initialCount) must run 0 AppKit layout passes while hidden"
            )
            XCTAssertEqual(
                recorder.innerBodyCount,
                innerBodyBeforeHiddenBurst,
                "count=\(initialCount) must not churn hosted rootView while already hidden"
            )

            // Also mutate the hosted transcript store while hidden: AppKit layout must still stay coalesced.
            store.appendRow()
            pumpRunLoop()

            XCTAssertEqual(
                inspectable.forwardedNeedsLayoutCount,
                forwardedBeforeHiddenBurst,
                "count=\(initialCount) must forward 0 needsLayout=true calls after hidden store mutation"
            )
            XCTAssertEqual(
                inspectable.layoutPassCount,
                layoutPassesBeforeHiddenBurst,
                "count=\(initialCount) must run 0 AppKit layout passes after hidden store mutation"
            )
            XCTAssertTrue(
                inspectable.hasPendingHiddenLayout,
                "count=\(initialCount) must record pending hidden layout for reveal catch-up"
            )
            XCTAssertFalse(
                innerHost.needsLayout,
                "count=\(initialCount) must not leave AppKit needsLayout dirty while hidden"
            )

            // Reveal: must replay one coalesced catch-up layout with latest state, frame size, anchor, and @State.
            outer.presentationVisible = true
            outerHost.layoutSubtreeIfNeeded()
            XCTAssertTrue(inspectable.isPresentationVisible)
            XCTAssertFalse(inspectable.hasPendingHiddenLayout)
            XCTAssertEqual(
                inspectable.forwardedNeedsLayoutCount,
                forwardedBeforeHiddenBurst + 1,
                "count=\(initialCount) reveal must replay super.needsLayout = true exactly once"
            )
            innerHost.layoutSubtreeIfNeeded()
            pumpRunLoop()

            XCTAssertEqual(
                inspectable.layoutPassCount,
                layoutPassesBeforeHiddenBurst + 1,
                "count=\(initialCount) reveal must perform one coalesced catch-up layout pass"
            )
            XCTAssertTrue(recorder.lastPresentationVisible)
            XCTAssertEqual(recorder.lastRowCount, initialCount + 1)
            XCTAssertEqual(recorder.lastInset, 36)
            XCTAssertEqual(innerHost.frame.width, 820, accuracy: 0.5)
            XCTAssertEqual(innerHost.frame.height, 600, accuracy: 0.5)
            XCTAssertEqual(recorder.preservedTokens.count, 1, "count=\(initialCount) must preserve inner @State")
            XCTAssertEqual(
                selectionWitness.selectedRange(),
                expectedSelection,
                "count=\(initialCount) must preserve text selection across hide/reveal"
            )
            XCTAssertEqual(
                scrollView.contentView.bounds.origin.y,
                settledOrigin.y,
                accuracy: 2.0,
                "count=\(initialCount) must preserve scroll anchor across hide/reveal"
            )

            // Detach while hidden with a pending layout via dismantle + window removal:
            // must clear pending state with zero late replays after detach.
            outer.presentationVisible = false
            outerHost.layoutSubtreeIfNeeded()
            innerHost.layoutSubtreeIfNeeded()
            pumpRunLoop()
            innerHost.needsLayout = true
            XCTAssertTrue(inspectable.hasPendingHiddenLayout)
            XCTAssertFalse(innerHost.needsLayout)

            outer.isTranscriptMounted = false
            outerHost.layoutSubtreeIfNeeded()
            pumpRunLoop()
            XCTAssertNil(innerHost.window)
            XCTAssertFalse(inspectable.hasPendingHiddenLayout, "count=\(initialCount) detach must clear pending hidden layout")

            let needsLayoutAfterDetach = innerHost.needsLayout
            let innerBodyAfterDetach = recorder.innerBodyCount
            let forwardedAfterDetach = inspectable.forwardedNeedsLayoutCount
            let layoutPassesAfterDetach = inspectable.layoutPassCount
            inspectable.setPresentationVisible(true)
            outer.presentationVisible = true
            outerHost.layoutSubtreeIfNeeded()
            pumpRunLoop()
            XCTAssertEqual(
                innerHost.needsLayout,
                needsLayoutAfterDetach,
                "count=\(initialCount) must not replay pending hidden layout after detach"
            )
            XCTAssertFalse(inspectable.hasPendingHiddenLayout)
            XCTAssertEqual(inspectable.forwardedNeedsLayoutCount, forwardedAfterDetach)
            XCTAssertEqual(inspectable.layoutPassCount, layoutPassesAfterDetach)
            XCTAssertEqual(recorder.innerBodyCount, innerBodyAfterDetach)
        }
    }
}
