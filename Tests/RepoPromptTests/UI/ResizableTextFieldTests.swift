import AppKit
import KeyboardShortcuts
@testable import RepoPromptApp
import SwiftUI
import XCTest

@MainActor
final class ResizableTextFieldTests: XCTestCase {
    func testFocusedEditorRejectsStaleBindingUpdate() {
        XCTAssertFalse(
            CustomTextField.shouldApplyTextSynchronization(
                isFirstResponder: true,
                hasMarkedText: false,
                hasPendingExternalUpdate: false
            )
        )
    }

    func testFocusedEditorAcceptsExplicitExternalUpdate() {
        XCTAssertTrue(
            CustomTextField.shouldApplyTextSynchronization(
                isFirstResponder: true,
                hasMarkedText: false,
                hasPendingExternalUpdate: true
            )
        )
    }

    func testMarkedTextAlwaysRejectsProgrammaticReplacement() {
        XCTAssertFalse(
            CustomTextField.shouldApplyTextSynchronization(
                isFirstResponder: false,
                hasMarkedText: true,
                hasPendingExternalUpdate: true
            )
        )
    }

    func testUnfocusedEditorAcceptsBindingUpdate() {
        XCTAssertTrue(
            CustomTextField.shouldApplyTextSynchronization(
                isFirstResponder: false,
                hasMarkedText: false,
                hasPendingExternalUpdate: false
            )
        )
    }

    func testStaleBindingEchoPreservesNativeTextCaretAndUndo() throws {
        let fixture = try ResizableTextFieldHostingFixture(initialText: "hel")
        defer { fixture.tearDown() }

        fixture.insertNativeText("l")
        XCTAssertEqual(fixture.textView.string, "hell")
        XCTAssertEqual(fixture.textView.selectedRange(), NSRange(location: 4, length: 0))
        XCTAssertEqual(fixture.publishedTexts.value.last, "hell")
        XCTAssertTrue(fixture.undoManager.canUndo)

        try fixture.render(bindingText: "hel", externalUpdateTick: 0)
        XCTAssertEqual(fixture.textView.string, "hell")
        XCTAssertEqual(fixture.textView.selectedRange(), NSRange(location: 4, length: 0))
        XCTAssertTrue(fixture.undoManager.canUndo)

        fixture.insertNativeText("o")
        XCTAssertEqual(fixture.textView.string, "hello")
        XCTAssertEqual(fixture.textView.selectedRange(), NSRange(location: 5, length: 0))

        fixture.undoManager.undo()
        XCTAssertEqual(fixture.textView.string, "hell")
        XCTAssertEqual(fixture.textView.selectedRange(), NSRange(location: 4, length: 0))
    }

    func testExplicitExternalRevisionAppliesOnceAndClearsObsoleteUndoHistory() throws {
        let fixture = try ResizableTextFieldHostingFixture(initialText: "newer draft")
        defer { fixture.tearDown() }

        fixture.insertNativeText("!")
        XCTAssertTrue(fixture.undoManager.canUndo)

        let externalText = "restored\nnewer draft!"
        try fixture.render(bindingText: externalText, externalUpdateTick: 1)

        XCTAssertEqual(fixture.textView.string, externalText)
        XCTAssertEqual(fixture.textView.selectedRange(), NSRange(location: 12, length: 0))
        XCTAssertEqual(fixture.coordinator.lastAppliedExternalUpdateTick, 1)
        XCTAssertNil(fixture.coordinator.pendingExternalTextUpdate)
        XCTAssertFalse(fixture.undoManager.canUndo)
        XCTAssertFalse(fixture.undoManager.canRedo)

        fixture.textView.setSelectedRange(
            NSRange(location: (externalText as NSString).length, length: 0)
        )
        fixture.insertNativeText("?")
        let nativeText = externalText + "?"
        let nativeCaret = NSRange(location: (nativeText as NSString).length, length: 0)
        XCTAssertEqual(fixture.textView.string, nativeText)
        XCTAssertEqual(fixture.textView.selectedRange(), nativeCaret)
        XCTAssertTrue(fixture.undoManager.canUndo)

        try fixture.render(bindingText: externalText, externalUpdateTick: 1)
        XCTAssertEqual(fixture.textView.string, nativeText)
        XCTAssertEqual(fixture.textView.selectedRange(), nativeCaret)
        XCTAssertEqual(fixture.coordinator.lastAppliedExternalUpdateTick, 1)
        XCTAssertTrue(fixture.undoManager.canUndo)

        fixture.undoManager.undo()
        XCTAssertEqual(fixture.textView.string, externalText)
        XCTAssertEqual(
            fixture.textView.selectedRange(),
            NSRange(location: (externalText as NSString).length, length: 0)
        )
    }

    func testMarkedTextDefersExternalRevisionUntilCompositionEnds() throws {
        let fixture = try ResizableTextFieldHostingFixture(initialText: "draft")
        defer { fixture.tearDown() }

        fixture.beginMarkedText("かな")
        XCTAssertTrue(fixture.textView.hasMarkedText())
        let composedText = fixture.textView.string
        let composedSelection = fixture.textView.selectedRange()
        XCTAssertTrue(fixture.publishedTexts.value.isEmpty)

        try fixture.render(bindingText: "restored draft", externalUpdateTick: 1)
        XCTAssertTrue(fixture.textView.hasMarkedText())
        XCTAssertEqual(fixture.textView.string, composedText)
        XCTAssertEqual(fixture.textView.selectedRange(), composedSelection)
        XCTAssertEqual(fixture.coordinator.lastAppliedExternalUpdateTick, 0)
        XCTAssertEqual(fixture.coordinator.pendingExternalTextUpdate?.text, "restored draft")
        XCTAssertEqual(fixture.coordinator.pendingExternalTextUpdate?.tick, 1)
        XCTAssertTrue(fixture.publishedTexts.value.isEmpty)

        fixture.completeMarkedText()
        XCTAssertFalse(fixture.textView.hasMarkedText())
        XCTAssertEqual(fixture.textView.string, "restored draft")
        XCTAssertEqual(fixture.coordinator.lastAppliedExternalUpdateTick, 1)
        XCTAssertNil(fixture.coordinator.pendingExternalTextUpdate)
        XCTAssertTrue(fixture.publishedTexts.value.isEmpty)
        XCTAssertFalse(fixture.undoManager.canUndo)
        XCTAssertFalse(fixture.undoManager.canRedo)
    }

    func testReturnUsesDeliveredKeyEventInsteadOfNonKeyboardWindowEvent() throws {
        var returns = 0
        let fixture = try ResizableTextFieldHostingFixture(initialText: "draft", onReturn: { returns += 1 })
        defer { fixture.tearDown() }
        let windowEvent = try XCTUnwrap(NSEvent.otherEvent(
            with: .appKitDefined, location: .zero, modifierFlags: [], timestamp: 1,
            windowNumber: fixture.window.windowNumber, context: nil, subtype: 4, data1: 0, data2: 0
        ))
        try fixture.sendReturn(currentWindowEvent: windowEvent)
        XCTAssertEqual(returns, 1)
        try fixture.sendReturn(repeatKey: true, currentWindowEvent: windowEvent)
        XCTAssertEqual(returns, 1, "The delivered key event still owns repeat suppression")
        try fixture.sendReturn(modifiers: .shift, currentWindowEvent: windowEvent)
        XCTAssertEqual(returns, 1, "A stale window event must not turn Shift+Return into Send")
        XCTAssertEqual(fixture.textView.string, "draft\n")
        XCTAssertNil(fixture.textView.currentKeyDownEvent, "Key-event ownership ends with native delivery")

        // Programmatic commands have no keyDown owner. The window fallback must not query
        // key-only properties on a KitDefined event.
        fixture.window.injectedEvent = windowEvent
        defer { fixture.window.injectedEvent = nil }
        XCTAssertTrue(fixture.coordinator.textView(fixture.textView, doCommandBy: #selector(NSResponder.insertNewline(_:))))
        XCTAssertEqual(returns, 2)
    }

    func testReturnUsesExactModifiersAndNeverRepeatsSubmission() throws {
        var submits = 0
        let fixture = try ResizableTextFieldHostingFixture(initialText: "draft", onReturn: { submits += 1 })
        defer { fixture.tearDown() }

        try fixture.sendReturn()
        XCTAssertEqual(submits, 1)
        try fixture.sendReturn(repeatKey: true)
        XCTAssertEqual(submits, 1)
        try fixture.sendReturn(modifiers: .shift)
        XCTAssertEqual(fixture.textView.string, "draft\n")
        XCTAssertEqual(submits, 1)

        let otherModifiers: [NSEvent.ModifierFlags] = [.command, .option, .control, [.command, .shift], [.command, .option], [.command, .control], [.shift, .option]]
        for modifiers in otherModifiers {
            try fixture.sendReturn(modifiers: modifiers)
        }
        XCTAssertEqual(submits, 1, "Other modifier combinations retain native ownership and must not submit")
        XCTAssertTrue(fixture.window.firstResponder === fixture.textView)
    }

    func testQueueReturnShortcutRespectsActiveIdleOverlayIMEAndCommandRemap() throws {
        var queueCalls = 0
        var isRunning = true
        var overlayActive = false
        var assigned: KeyboardShortcuts.Shortcut? = .init(.return, modifiers: .option)
        let fixture = try ResizableTextFieldHostingFixture(
            initialText: "follow up",
            onQueueReturn: {
                guard isRunning else { return false }
                queueCalls += 1
                return true
            },
            queueReturnMatcher: { event in assigned.map { LocalKeyboardShortcut.matches(event, $0) } ?? false }
        )
        defer { fixture.tearDown() }
        fixture.textView.hasActiveOverlayProvider = { overlayActive }

        // Active: Option+Return queues once; key repeat is suppressed.
        try fixture.sendReturn(modifiers: .option)
        try fixture.sendReturn(modifiers: .option, repeatKey: true)
        XCTAssertEqual(queueCalls, 1)

        // Active mention/slash overlay yields Option+Return without queuing.
        overlayActive = true
        try fixture.sendReturn(modifiers: .option)
        XCTAssertEqual(queueCalls, 1)
        overlayActive = false

        // Active IME composition yields Option+Return without queuing.
        fixture.beginMarkedText("かな")
        try fixture.sendReturn(modifiers: .option)
        XCTAssertEqual(queueCalls, 1)
        fixture.completeMarkedText()

        // Command-based remap dispatches through performKeyEquivalent and suppresses repeat.
        assigned = .init(.return, modifiers: [.command, .option])
        try fixture.sendReturn(modifiers: [.command, .option])
        try fixture.sendReturn(modifiers: [.command, .option], repeatKey: true)
        XCTAssertEqual(queueCalls, 2)

        // Idle fallthrough: handler returns false so AppKit inserts newlines on BOTH initial
        // keypress and key repeat instead of swallowing repeated Option+Return.
        assigned = .init(.return, modifiers: .option)
        isRunning = false
        let textBeforeIdleOptionReturn = fixture.textView.string
        fixture.textView.setSelectedRange(NSRange(location: textBeforeIdleOptionReturn.utf16.count, length: 0))
        try fixture.sendReturn(modifiers: .option)
        try fixture.sendReturn(modifiers: .option, repeatKey: true)
        XCTAssertEqual(queueCalls, 2)
        XCTAssertEqual(
            fixture.textView.string,
            textBeforeIdleOptionReturn + "\n\n",
            "Idle Option+Return initial press and key repeat must both fall through to AppKit newline insertion"
        )
    }

    func testNativeSnapshotTracksVisibleTextAndCompositionForTheRenderedIdentity() throws {
        let editor = TextFieldNativeEditor()
        let firstIdentity = AnyHashable(UUID())
        let nextIdentity = AnyHashable(UUID())
        let fixture = try ResizableTextFieldHostingFixture(
            initialText: "draft", nativeEditor: editor, nativeEditorIdentity: firstIdentity
        )
        defer { fixture.tearDown() }

        XCTAssertEqual(editor.snapshot(matching: firstIdentity)?.text, "draft")
        XCTAssertNil(editor.snapshot(matching: nextIdentity))
        fixture.insertNativeText("!")
        XCTAssertEqual(editor.snapshot(matching: firstIdentity)?.text, "draft!", "Submission must see native text even before its binding echo renders")
        fixture.beginMarkedText("かな")
        XCTAssertEqual(editor.snapshot(matching: firstIdentity)?.text, fixture.textView.string)
        XCTAssertEqual(editor.snapshot(matching: firstIdentity)?.hasMarkedText, true)
        fixture.completeMarkedText()
        XCTAssertEqual(editor.snapshot(matching: firstIdentity)?.hasMarkedText, false)

        try fixture.render(bindingText: "Other tab", externalUpdateTick: 1, nativeEditorIdentity: nextIdentity)
        XCTAssertNil(editor.snapshot(matching: firstIdentity))
        XCTAssertEqual(editor.snapshot(matching: nextIdentity)?.text, "Other tab")
    }

    func testDismantlingAnOldEditorCannotDetachANewerNativeSnapshot() throws {
        let editor = TextFieldNativeEditor()
        let firstIdentity = AnyHashable(UUID())
        let nextIdentity = AnyHashable(UUID())
        let first = try ResizableTextFieldHostingFixture(
            initialText: "First", nativeEditor: editor, nativeEditorIdentity: firstIdentity
        )
        defer { first.tearDown() }
        let next = try ResizableTextFieldHostingFixture(
            initialText: "Next", nativeEditor: editor, nativeEditorIdentity: nextIdentity
        )
        defer { next.tearDown() }

        first.tearDown()
        XCTAssertNil(editor.snapshot(matching: firstIdentity))
        XCTAssertEqual(editor.snapshot(matching: nextIdentity)?.text, "Next")
        next.tearDown()
        XCTAssertNil(editor.snapshot(matching: nextIdentity))
    }

    func testTabChangeDuringCompositionCannotAdoptThePriorTabsMarkedText() throws {
        let editor = TextFieldNativeEditor()
        let firstIdentity = AnyHashable(UUID())
        let nextIdentity = AnyHashable(UUID())
        let fixture = try ResizableTextFieldHostingFixture(
            initialText: "First tab",
            nativeEditor: editor,
            nativeEditorIdentity: firstIdentity
        )
        defer { fixture.tearDown() }

        fixture.beginMarkedText("かな")
        let previousTabComposition = fixture.textView.string
        try fixture.render(
            bindingText: "Next tab draft", externalUpdateTick: 1,
            nativeEditorIdentity: nextIdentity
        )
        XCTAssertEqual(editor.snapshot(matching: firstIdentity)?.text, previousTabComposition)
        XCTAssertNil(editor.snapshot(matching: nextIdentity), "The new tab must not expose the previous tab's native draft")

        fixture.beginMarkedText("続き")
        XCTAssertEqual(fixture.coordinator.pendingExternalTextUpdate?.text, "Next tab draft")
        fixture.completeMarkedText()
        XCTAssertTrue(fixture.publishedTexts.value.allSatisfy { $0 == "Next tab draft" }, "The previous composition must never be echoed into the new tab")
        XCTAssertEqual(fixture.textView.string, "Next tab draft")
        XCTAssertNil(editor.snapshot(matching: firstIdentity))
        XCTAssertEqual(editor.snapshot(matching: nextIdentity)?.text, "Next tab draft")

        fixture.textView.setSelectedRange(NSRange(location: (fixture.textView.string as NSString).length, length: 0))
        fixture.insertNativeText("!")
        XCTAssertEqual(fixture.publishedTexts.value.last, "Next tab draft!")
    }
}

@MainActor
private final class TextFieldEventWindow: NSWindow {
    var injectedEvent: NSEvent?
    override var currentEvent: NSEvent? {
        injectedEvent ?? super.currentEvent
    }
}

@MainActor
final class ResizableTextFieldHostingFixture {
    fileprivate let publishedTexts = ValueBox<[String]>([])
    let textView: AttachmentAwareTextView
    let coordinator: CustomTextField.Coordinator
    let scrollView: NSScrollView
    fileprivate let window: TextFieldEventWindow

    private let boundText: ValueBox<String>
    private let externalUpdateTick: ValueBox<Int>
    private let heightPresetIndex = ValueBox(0)
    private let hostingView: NSHostingView<CustomTextField>
    private let onReturn: () -> Void
    private let onQueueReturn: (() -> Bool)?
    private let queueReturnMatcher: ((NSEvent) -> Bool)?
    private let nativeEditor: TextFieldNativeEditor?
    private var nativeEditorIdentity: AnyHashable?
    private var isTornDown = false

    var undoManager: UndoManager {
        coordinator.undoManager(for: textView)!
    }

    init(
        initialText: String,
        initialExternalUpdateTick: Int = 0,
        onReturn: @escaping () -> Void = {},
        onQueueReturn: (() -> Bool)? = nil,
        queueReturnMatcher: ((NSEvent) -> Bool)? = nil,
        nativeEditor: TextFieldNativeEditor? = nil,
        nativeEditorIdentity: AnyHashable? = nil
    ) throws {
        let boundText = ValueBox(initialText)
        let externalUpdateTick = ValueBox(initialExternalUpdateTick)
        self.boundText = boundText
        self.externalUpdateTick = externalUpdateTick
        self.onReturn = onReturn
        self.onQueueReturn = onQueueReturn
        self.queueReturnMatcher = queueReturnMatcher
        self.nativeEditor = nativeEditor
        self.nativeEditorIdentity = nativeEditorIdentity

        let hostingView = NSHostingView(
            rootView: Self.makeParent(
                boundText: boundText,
                publishedTexts: publishedTexts,
                heightPresetIndex: heightPresetIndex,
                externalUpdateTick: externalUpdateTick,
                onReturn: onReturn,
                onQueueReturn: onQueueReturn,
                queueReturnMatcher: queueReturnMatcher,
                nativeEditor: nativeEditor,
                nativeEditorIdentity: nativeEditorIdentity
            )
        )
        hostingView.frame = NSRect(x: 0, y: 0, width: 320, height: 120)
        self.hostingView = hostingView

        let window = TextFieldEventWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 120),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.contentView = hostingView
        self.window = window

        Self.flushHostedUpdates(hostingView)
        let scrollView = try XCTUnwrap(Self.hostedScrollViews(in: hostingView).only)
        let textView = try XCTUnwrap(scrollView.documentView as? AttachmentAwareTextView)
        let coordinator = try XCTUnwrap(textView.delegate as? CustomTextField.Coordinator)
        self.scrollView = scrollView
        self.textView = textView
        self.coordinator = coordinator

        XCTAssertTrue(window.makeFirstResponder(textView))
        XCTAssertTrue(window.firstResponder === textView)
        textView.setSelectedRange(
            NSRange(location: (initialText as NSString).length, length: 0)
        )
        undoManager.groupsByEvent = false
        undoManager.removeAllActions()
    }

    func render(
        bindingText: String,
        externalUpdateTick: Int,
        nativeEditorIdentity: AnyHashable? = nil
    ) throws {
        boundText.value = bindingText
        self.externalUpdateTick.value = externalUpdateTick
        if let nativeEditorIdentity { self.nativeEditorIdentity = nativeEditorIdentity }
        hostingView.rootView = Self.makeParent(
            boundText: boundText,
            publishedTexts: publishedTexts,
            heightPresetIndex: heightPresetIndex,
            externalUpdateTick: self.externalUpdateTick,
            onReturn: onReturn,
            onQueueReturn: onQueueReturn,
            queueReturnMatcher: queueReturnMatcher,
            nativeEditor: nativeEditor,
            nativeEditorIdentity: self.nativeEditorIdentity
        )
        Self.flushHostedUpdates(hostingView)

        let updatedScrollView = try XCTUnwrap(Self.hostedScrollViews(in: hostingView).only)
        let updatedTextView = try XCTUnwrap(updatedScrollView.documentView as? AttachmentAwareTextView)
        XCTAssertTrue(updatedScrollView === scrollView)
        XCTAssertTrue(updatedTextView === textView)
        XCTAssertTrue(updatedTextView.delegate === coordinator)
        XCTAssertTrue(window.firstResponder === textView)
    }

    func insertNativeText(_ text: String) {
        performNativeMutation {
            undoManager.beginUndoGrouping()
            textView.insertText(text, replacementRange: textView.selectedRange())
            textView.breakUndoCoalescing()
            undoManager.endUndoGrouping()
        }
        deliverTextDidChange()
    }

    func sendReturn(modifiers: NSEvent.ModifierFlags = [], repeatKey: Bool = false, currentWindowEvent: NSEvent? = nil) throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 1,
            windowNumber: window.windowNumber, context: nil, characters: "\r",
            charactersIgnoringModifiers: "\r", isARepeat: repeatKey, keyCode: 36
        ))
        XCTAssertTrue(window.firstResponder === textView)
        window.injectedEvent = currentWindowEvent ?? event
        defer { window.injectedEvent = nil }
        if modifiers.contains(.command), textView.performKeyEquivalent(with: event) { return }
        undoManager.beginUndoGrouping()
        window.sendEvent(event)
        // An accepted Return clears the editor's undo history, closing the group.
        if undoManager.groupingLevel == 0 {
            XCTAssertTrue(textView.string.isEmpty)
        } else {
            undoManager.endUndoGrouping()
        }
        XCTAssertEqual(undoManager.groupingLevel, 0)
    }

    func beginMarkedText(_ text: String) {
        performNativeMutation {
            undoManager.beginUndoGrouping()
            textView.setMarkedText(
                text,
                selectedRange: NSRange(location: (text as NSString).length, length: 0),
                replacementRange: NSRange(location: NSNotFound, length: 0)
            )
            undoManager.endUndoGrouping()
        }
        deliverTextDidChange()
    }

    func completeMarkedText() {
        performNativeMutation {
            textView.unmarkText()
        }
        deliverTextDidChange()
    }

    func tearDown() {
        guard !isTornDown else { return }
        isTornDown = true
        CustomTextField.dismantleNSView(scrollView, coordinator: coordinator)
        window.contentView = nil
        window.orderOut(nil)
    }

    private func performNativeMutation(_ operation: () -> Void) {
        coordinator.internalUpdateInProgress = true
        operation()
        coordinator.internalUpdateInProgress = false
    }

    private func deliverTextDidChange() {
        coordinator.textDidChange(
            Notification(name: NSText.didChangeNotification, object: textView)
        )
    }

    private static func makeParent(
        boundText: ValueBox<String>,
        publishedTexts: ValueBox<[String]>,
        heightPresetIndex: ValueBox<Int>,
        externalUpdateTick: ValueBox<Int>,
        onReturn: @escaping () -> Void,
        onQueueReturn: (() -> Bool)?,
        queueReturnMatcher: ((NSEvent) -> Bool)?,
        nativeEditor: TextFieldNativeEditor?,
        nativeEditorIdentity: AnyHashable?
    ) -> CustomTextField {
        CustomTextField(
            text: Binding(
                get: { boundText.value },
                set: { publishedTexts.value.append($0) }
            ),
            placeholder: "",
            onReturn: onReturn,
            onAttachmentPaste: nil,
            features: .plain,
            externalUpdateTick: externalUpdateTick.value,
            onQueueReturn: onQueueReturn,
            queueReturnMatcher: queueReturnMatcher,
            nativeEditor: nativeEditor,
            nativeEditorIdentity: nativeEditorIdentity,
            currentHeightPresetIndex: Binding(
                get: { heightPresetIndex.value },
                set: { heightPresetIndex.value = $0 }
            )
        )
    }

    private static func flushHostedUpdates(_ hostingView: NSHostingView<CustomTextField>) {
        hostingView.needsLayout = true
        hostingView.layoutSubtreeIfNeeded()
        hostingView.needsDisplay = true
        hostingView.displayIfNeeded()
    }

    private static func hostedScrollViews(in rootView: NSView) -> [NSScrollView] {
        var matches: [NSScrollView] = []
        if let scrollView = rootView as? NSScrollView,
           scrollView.documentView is AttachmentAwareTextView
        {
            matches.append(scrollView)
        }
        for subview in rootView.subviews {
            matches.append(contentsOf: hostedScrollViews(in: subview))
        }
        return matches
    }
}

private final class ValueBox<Value> {
    var value: Value

    init(_ value: Value) {
        self.value = value
    }
}

private extension Array {
    var only: Element? {
        count == 1 ? first : nil
    }
}
