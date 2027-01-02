import AppKit
import QuartzCore
import RepoPromptAgentRuntime
import RepoPromptAIContracts
@testable import RepoPromptApp
import SwiftUI
import XCTest

/// The running row's arc spins on the render server: a Core Animation rotation on its own shape
/// layer, not a SwiftUI `repeatForever` that re-renders the whole window every frame on main.
@MainActor
final class AgentRowActivityArcLayerViewTests: XCTestCase {
    func testRunningArcSpinsWithARenderServerRotation() throws {
        let hosted = hostRunningArc()
        defer { hosted.window.close() }

        let arcs = arcViews(in: hosted.host)
        XCTAssertEqual(arcs.count, 1, "the running row's arc is the layer-backed arc")
        let arc = try XCTUnwrap(arcs.first)
        XCTAssertEqual(arc.bounds.size, CGSize(width: 15, height: 15), "the arc keeps its 15 pt frame")
        let rotation = try XCTUnwrap(
            arc.arcLayer.animation(forKey: AgentRowActivityArcLayerView.animationKey) as? CABasicAnimation,
            "the rotation is a Core Animation layer animation"
        )
        XCTAssertEqual(rotation.keyPath, "transform.rotation.z")
        XCTAssertEqual(rotation.repeatCount, .infinity)
        XCTAssertEqual(rotation.duration, 1.0)
        XCTAssertEqual(try XCTUnwrap(rotation.fromValue as? CGFloat), 0)
        XCTAssertEqual(try XCTUnwrap(rotation.toValue as? CGFloat), 2 * .pi, accuracy: 1e-9)
        XCTAssertEqual(rotation.timingFunction, CAMediaTimingFunction(name: .linear))
        XCTAssertFalse(rotation.isRemovedOnCompletion)
    }

    /// SwiftUI draws in y-down space, so `rotationEffect(.degrees(+360))` spins clockwise and
    /// `Circle().trim(0, 0.7)` runs clockwise from 3 o'clock, leaving its gap at the top right. The
    /// layer arc must match: AppKit flips the flipped host view's backing layer, so the arc layer is
    /// effectively y-down on screen, its identical path runs clockwise, and a positive
    /// `transform.rotation.z` turns it clockwise.
    func testHostedArcRunsAndSpinsClockwiseLikeTheSwiftUIArc() throws {
        let hosted = hostRunningArc()
        defer { hosted.window.close() }
        let arc = try XCTUnwrap(arcViews(in: hosted.host).first)
        arc.layoutSubtreeIfNeeded()
        let viewLayer = try XCTUnwrap(arc.layer)
        XCTAssertTrue(arc.arcLayer.contentsAreFlipped(), "the arc layer renders y-down, like SwiftUI")

        let bounds = arc.arcLayer.bounds
        let swiftUIPath = Circle().path(in: bounds).cgPath
        XCTAssertEqual(try pathPoints(XCTUnwrap(arc.arcLayer.path)), pathPoints(swiftUIPath))

        func inWindow(_ point: CGPoint) -> CGPoint {
            arc.convert(arc.arcLayer.convert(point, to: viewLayer), to: nil)
        }
        let center = inWindow(CGPoint(x: bounds.midX, y: bounds.midY))
        let start = inWindow(CGPoint(x: bounds.maxX, y: bounds.midY))
        let quarter = inWindow(CGPoint(x: bounds.midX, y: bounds.maxY))
        // Window coordinates are y-up: 3 o'clock, then 6 o'clock below the center, is clockwise.
        XCTAssertGreaterThan(start.x, center.x)
        XCTAssertEqual(start.y, center.y, accuracy: 0.001)
        XCTAssertLessThan(quarter.y, center.y, "the path runs clockwise, so the trimmed gap is at the top right")

        arc.arcLayer.transform = CATransform3DMakeRotation(0.2, 0, 0, 1)
        let rotatedStart = inWindow(CGPoint(x: bounds.maxX, y: bounds.midY))
        arc.arcLayer.transform = CATransform3DIdentity
        XCTAssertLessThan(rotatedStart.y, start.y, "a positive rotation turns 3 o'clock downward: clockwise")
    }

    func testArcGeometryMatchesTheSwiftUIArc() {
        let arc = AgentRowActivityArcLayerView(frame: NSRect(x: 0, y: 0, width: 15, height: 15))
        arc.layout()

        XCTAssertEqual(arc.intrinsicContentSize, NSSize(width: 15, height: 15))
        XCTAssertEqual(arc.arcLayer.frame, arc.bounds)
        XCTAssertEqual(arc.arcLayer.path?.boundingBox, CGRect(x: 0, y: 0, width: 15, height: 15))
        XCTAssertEqual(arc.arcLayer.strokeStart, 0)
        XCTAssertEqual(arc.arcLayer.strokeEnd, 0.7)
        XCTAssertEqual(arc.arcLayer.lineWidth, 1.5)
        XCTAssertEqual(arc.arcLayer.lineCap, .round)
        XCTAssertNil(arc.arcLayer.fillColor)
    }

    func testRotationStartsOnlyInAWindowOnceAndStopsWhenDetached() {
        let arc = AgentRowActivityArcLayerView(frame: NSRect(x: 0, y: 0, width: 15, height: 15))
        arc.startAnimatingIfNeeded()
        XCTAssertNil(arc.arcLayer.animation(forKey: AgentRowActivityArcLayerView.animationKey))

        let window = makeWindow()
        defer { window.close() }
        window.contentView?.addSubview(arc)
        let installed = arc.arcLayer.animation(forKey: AgentRowActivityArcLayerView.animationKey)
        XCTAssertNotNil(installed)
        arc.startAnimatingIfNeeded()
        XCTAssertTrue(
            arc.arcLayer.animation(forKey: AgentRowActivityArcLayerView.animationKey) === installed,
            "repeated updates keep the running rotation instead of restarting it"
        )

        arc.removeFromSuperview()
        XCTAssertNil(arc.arcLayer.animation(forKey: AgentRowActivityArcLayerView.animationKey))
    }

    func testTintIsStrokedAtTheSwiftUIArcOpacity() throws {
        let arc = AgentRowActivityArcLayerView(frame: NSRect(x: 0, y: 0, width: 15, height: 15))
        arc.tint = NSColor(srgbRed: 1, green: 0.5, blue: 0, alpha: 1)

        XCTAssertEqual(try strokeComponents(of: arc), [1, 0.5, 0, 0.75])
    }

    /// AppKit reports accent-colour as well as light and dark changes through
    /// `viewDidChangeEffectiveAppearance`; the stroke re-resolves the dynamic tint there, the way
    /// SwiftUI re-resolves `Color.accentColor`.
    func testAppearanceChangeReResolvesTheDynamicTint() throws {
        let arc = AgentRowActivityArcLayerView(frame: NSRect(x: 0, y: 0, width: 15, height: 15))
        arc.appearance = NSAppearance(named: .aqua)
        arc.tint = NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
                ? NSColor(srgbRed: 0, green: 0, blue: 1, alpha: 1)
                : NSColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)
        }
        XCTAssertEqual(try strokeComponents(of: arc), [1, 0, 0, 0.75])

        arc.appearance = NSAppearance(named: .darkAqua)
        XCTAssertEqual(try strokeComponents(of: arc), [0, 0, 1, 0.75])
    }

    /// Decorative, like the SwiftUI shape it replaces: clicks on the arc reach the plate and the row.
    func testArcIsTransparentToClicks() throws {
        let hosted = hostRunningArc()
        defer { hosted.window.close() }
        let arc = try XCTUnwrap(arcViews(in: hosted.host).first)
        let center = NSPoint(x: arc.bounds.midX, y: arc.bounds.midY)

        XCTAssertNil(arc.hitTest(arc.convert(center, to: arc.superview)))
        XCTAssertFalse(hosted.host.hitTest(arc.convert(center, to: hosted.host.superview)) is AgentRowActivityArcLayerView)
    }

    // MARK: - Helpers

    /// The sidebar row's own running arc, hosted in a window the way the row hosts it.
    private func hostRunningArc() -> (host: NSHostingView<AgentRowActivityArc>, window: NSWindow) {
        let host = NSHostingView(rootView: AgentRowActivityArc())
        let window = makeWindow()
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        return (host, window)
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        return window
    }

    /// The stroke's sRGB components, alpha last, rounded so equal colours compare equal.
    private func strokeComponents(of arc: AgentRowActivityArcLayerView) throws -> [CGFloat] {
        let stroke = try XCTUnwrap(arc.arcLayer.strokeColor)
        let sRGB = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let components = try XCTUnwrap(stroke.converted(to: sRGB, intent: .defaultIntent, options: nil)?.components)
        return components.map { ($0 * 100).rounded() / 100 }
    }

    private func pathPoints(_ path: CGPath) -> [CGPoint] {
        var points: [CGPoint] = []
        path.applyWithBlock { element in
            let count = switch element.pointee.type {
            case .moveToPoint, .addLineToPoint: 1
            case .addQuadCurveToPoint: 2
            case .addCurveToPoint: 3
            case .closeSubpath: 0
            @unknown default: 0
            }
            for index in 0 ..< count {
                let point = element.pointee.points[index]
                // Rounded so equal geometry built by different APIs compares equal.
                points.append(CGPoint(x: (point.x * 1000).rounded() / 1000, y: (point.y * 1000).rounded() / 1000))
            }
        }
        return points
    }

    func testIdleOracleWaitTextIsShownAsRunning() {
        var run = AgentRunInteractionUISnapshot.empty
        run.currentTabID = UUID()
        run.runState = .idle
        run.oracleRunsWhileIdle = true
        XCTAssertEqual(run.runningIndicatorText(in: .empty), "Waiting for Oracle…")
    }

    private func arcViews(in view: NSView) -> [AgentRowActivityArcLayerView] {
        let own: [AgentRowActivityArcLayerView] = (view as? AgentRowActivityArcLayerView).map { [$0] } ?? []
        return own + view.subviews.flatMap { arcViews(in: $0) }
    }
}

/// Tests the real CALayer playback boundary without creating a window or hosting SwiftUI.
@MainActor
final class AgentRowActivityArcVisibilityTests: XCTestCase {
    func testHidingStopsRotationAndShowingRestartsOnlyWhileAttached() throws {
        let arc = AgentRowActivityArcLayerView(frame: NSRect(x: 0, y: 0, width: 15, height: 15))
        arc.updateAnimation(isAttachedToWindow: true)
        let rotation = try XCTUnwrap(arc.arcLayer.animation(forKey: AgentRowActivityArcLayerView.animationKey))
        arc.updateAnimation(isAttachedToWindow: true)
        XCTAssertTrue(arc.arcLayer.animation(forKey: AgentRowActivityArcLayerView.animationKey) === rotation)

        arc.isPresentationVisible = false
        arc.updateAnimation(isAttachedToWindow: true)
        XCTAssertNil(arc.arcLayer.animation(forKey: AgentRowActivityArcLayerView.animationKey))
        XCTAssertEqual(arc.arcLayer.strokeEnd, 0.7, "the same arc remains visible, standing still")
        XCTAssertEqual(arc.intrinsicContentSize, NSSize(width: 15, height: 15))

        arc.isPresentationVisible = true
        arc.updateAnimation(isAttachedToWindow: false)
        XCTAssertNil(arc.arcLayer.animation(forKey: AgentRowActivityArcLayerView.animationKey))
        arc.updateAnimation(isAttachedToWindow: true)
        let resumed = try XCTUnwrap(
            arc.arcLayer.animation(forKey: AgentRowActivityArcLayerView.animationKey) as? CABasicAnimation
        )
        XCTAssertEqual(resumed.keyPath, "transform.rotation.z")
        XCTAssertEqual(resumed.duration, 1)
        XCTAssertEqual(resumed.repeatCount, .infinity)
        arc.updateAnimation(isAttachedToWindow: false)
        XCTAssertNil(arc.arcLayer.animation(forKey: AgentRowActivityArcLayerView.animationKey))
    }
}

/// The transcript's running-indicator slot keeps its height but does not build its native
/// indeterminate progress indicator while nothing is running.
@MainActor
final class AgentReservedIndicatorSlotTests: XCTestCase {
    func testAntigravityReplyDoesNotImplyThinkingOrCompletion() {
        var run = AgentRunInteractionUISnapshot.empty
        run.currentTabID = UUID()
        run.runState = .running
        run.selectedAgent = .antigravity
        run.runningStatusText = "Thinking…"
        let reply = AgentTranscriptPresentationSnapshot(tabID: run.currentTabID, workingRows: [.assistant("Answer", isStreaming: true)])
        XCTAssertEqual(run.runningIndicatorText(in: reply), "Thinking…", "a retained reply from an earlier attempt is not activity")
        run.runningStatusText = "Antigravity · tools pending"
        XCTAssertEqual(run.runningIndicatorText(in: reply), "Antigravity · tools pending")
        XCTAssertEqual(run.runningIndicatorText(in: .empty), "Thinking…")
        run.runningStatusText = "Connecting…"
        XCTAssertEqual(run.runningIndicatorText(in: reply), "Connecting…")
        run.runningStatusText = nil
        XCTAssertEqual(run.runningIndicatorText(in: reply), "Thinking…")
        run.selectedAgent = .claudeCode
        XCTAssertEqual(run.runningIndicatorText(in: reply), "Thinking…")
    }

    func testHiddenSlotBuildsNoProgressIndicatorAndKeepsItsReservedHeight() {
        let hidden = hostSlot(isShown: false)
        let shown = hostSlot(isShown: true)
        defer {
            hidden.window.close()
            shown.window.close()
        }

        XCTAssertEqual(progressIndicatorCount(in: hidden.host), 0, "no native spinner while not shown")
        XCTAssertEqual(progressIndicatorCount(in: shown.host), 1, "positive control: the shown slot spins")
        XCTAssertEqual(hidden.host.fittingSize.height, Self.reservedHeight)
        XCTAssertEqual(shown.host.fittingSize.height, Self.reservedHeight)
    }

    // MARK: - Helpers

    private static let reservedHeight: CGFloat = 24

    private func hostSlot(isShown: Bool) -> (host: NSHostingView<AnyView>, window: NSWindow) {
        let host = NSHostingView(rootView: AnyView(
            AgentReservedIndicatorSlot(isShown: isShown, reservedHeight: Self.reservedHeight) {
                HStack(spacing: 6) {
                    ProgressView()
                        .scaleEffect(0.7)
                    Text("Thinking…")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(width: 300)
        ))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 100),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        return (host, window)
    }

    private func progressIndicatorCount(in view: NSView) -> Int {
        (view is NSProgressIndicator ? 1 : 0) + view.subviews.reduce(0) { $0 + progressIndicatorCount(in: $1) }
    }
}

@MainActor
final class CancelSpinnerVisibilityTests: XCTestCase {
    @MainActor
    private final class SpinnerHostModel: ObservableObject {
        @Published var isPresentationVisible = true
        @Published var isShowingCancel = true
        @Published var redundantTick = 0
    }

    private struct EquatableFirewall: View, @MainActor Equatable {
        let isShowingCancel: Bool

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.isShowingCancel == rhs.isShowingCancel
        }

        var body: some View {
            if isShowingCancel {
                CancelButton(source: .agentInput) {}
            } else {
                Color.clear.frame(width: 40, height: 40)
            }
        }
    }

    private struct CancelButtonHarness: View {
        @ObservedObject var model: SpinnerHostModel

        var body: some View {
            let _ = model.redundantTick
            EquatableFirewall(isShowingCancel: model.isShowingCancel)
                .equatable()
                .environment(\.windowIsPresentationVisible, model.isPresentationVisible)
        }
    }

    func testHostedCancelButtonSpinnerGatesRotationOnPresentationVisibilityAndDismantle() {
        _ = NSApplication.shared
        let model = SpinnerHostModel()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 120, height: 120),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer {
            window.contentView = nil
            window.close()
        }

        let host = NSHostingView(rootView: CancelButtonHarness(model: model))
        host.frame = window.contentLayoutRect
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        pumpRunLoop()

        // Visible while attached: 1 keyed rotation.
        XCTAssertEqual(cancelSpinnerRotationCount(in: host), 1, "visible Stop button must install one rotation")

        // Hidden while still attached (even across redundant updates): 0 rotations.
        model.isPresentationVisible = false
        host.layoutSubtreeIfNeeded()
        pumpRunLoop()
        XCTAssertEqual(cancelSpinnerRotationCount(in: host), 0, "hidden Stop button must remove its rotation")

        model.redundantTick += 1
        host.layoutSubtreeIfNeeded()
        pumpRunLoop()
        XCTAssertEqual(cancelSpinnerRotationCount(in: host), 0, "redundant updates while hidden must not restart rotation")

        // Revealed while still running: 1 keyed rotation resumes.
        model.isPresentationVisible = true
        host.layoutSubtreeIfNeeded()
        pumpRunLoop()
        XCTAssertEqual(cancelSpinnerRotationCount(in: host), 1, "revealed Stop button must resume its rotation")

        // Stopped while hidden, then revealed: 0 rotations.
        model.isPresentationVisible = false
        host.layoutSubtreeIfNeeded()
        pumpRunLoop()
        XCTAssertEqual(cancelSpinnerRotationCount(in: host), 0)

        model.isShowingCancel = false
        host.layoutSubtreeIfNeeded()
        pumpRunLoop()
        XCTAssertEqual(cancelSpinnerRotationCount(in: host), 0)

        model.isPresentationVisible = true
        host.layoutSubtreeIfNeeded()
        pumpRunLoop()
        XCTAssertEqual(cancelSpinnerRotationCount(in: host), 0, "dismantled Stop button must stay stopped after reveal")
    }

    func testInitialHiddenCancelSpinnerInstallsStaticLayerAndStartsOnReveal() throws {
        _ = NSApplication.shared
        let model = SpinnerHostModel()
        model.isPresentationVisible = false
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 120, height: 120),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer {
            window.contentView = nil
            window.close()
        }

        let host = NSHostingView(rootView: CancelButtonHarness(model: model))
        host.frame = window.contentLayoutRect
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        pumpRunLoop()

        let spinner = try XCTUnwrap(spinnerViews(in: host).first)
        XCTAssertNotNil(spinner.arcLayer.superlayer, "initial-hidden spinner must install its static arc layer")
        let path = try XCTUnwrap(spinner.arcLayer.path, "initial-hidden spinner must size its static arc path")
        XCTAssertFalse(path.boundingBox.isEmpty)
        XCTAssertEqual(cancelSpinnerRotationCount(in: host), 0, "initial-hidden spinner must not rotate while hidden")

        model.isPresentationVisible = true
        host.layoutSubtreeIfNeeded()
        pumpRunLoop()
        XCTAssertEqual(cancelSpinnerRotationCount(in: host), 1, "initial-hidden spinner must rotate once revealed")
    }

    func testCancelSpinnerLayerViewGatesOnAttachmentAndPresentationVisibility() throws {
        let spinner = CancelSpinnerLayerView(frame: NSRect(x: 0, y: 0, width: 24, height: 24))
        spinner.updateAnimation(isAttachedToWindow: false)
        XCTAssertNil(spinner.arcLayer.animation(forKey: CancelSpinnerLayerView.animationKey))

        spinner.updateAnimation(isAttachedToWindow: true)
        let installed = try XCTUnwrap(spinner.arcLayer.animation(forKey: CancelSpinnerLayerView.animationKey))
        spinner.updateAnimation(isAttachedToWindow: true)
        XCTAssertTrue(
            spinner.arcLayer.animation(forKey: CancelSpinnerLayerView.animationKey) === installed,
            "redundant visible updates keep the existing rotation"
        )

        spinner.isPresentationVisible = false
        spinner.updateAnimation(isAttachedToWindow: true)
        XCTAssertNil(spinner.arcLayer.animation(forKey: CancelSpinnerLayerView.animationKey))

        spinner.isPresentationVisible = true
        spinner.updateAnimation(isAttachedToWindow: false)
        XCTAssertNil(spinner.arcLayer.animation(forKey: CancelSpinnerLayerView.animationKey))

        spinner.updateAnimation(isAttachedToWindow: true)
        XCTAssertNotNil(spinner.arcLayer.animation(forKey: CancelSpinnerLayerView.animationKey))

        spinner.updateAnimation(isAttachedToWindow: false)
        XCTAssertNil(spinner.arcLayer.animation(forKey: CancelSpinnerLayerView.animationKey))
    }

    private func cancelSpinnerRotationCount(in view: NSView) -> Int {
        spinnerViews(in: view).reduce(0) { count, spinner in
            count + (spinner.arcLayer.animation(forKey: CancelSpinnerLayerView.animationKey) != nil ? 1 : 0)
        }
    }

    private func spinnerViews(in view: NSView) -> [CancelSpinnerLayerView] {
        let own: [CancelSpinnerLayerView] = (view as? CancelSpinnerLayerView).map { [$0] } ?? []
        return own + view.subviews.flatMap { spinnerViews(in: $0) }
    }

    private func pumpRunLoop(turns: Int = 6) {
        for _ in 0 ..< turns {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
    }
}
