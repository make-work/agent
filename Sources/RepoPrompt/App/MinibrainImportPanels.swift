import AppKit
import Foundation
import RepoPromptShared

/// The panels of the setup flow. They run before the app's main loop and keep no state.
@MainActor
struct MinibrainImportPanels: MinibrainImportInterface {
    private let product = MCPFilesystemIdentity.current.sentenceName
    private let source = MCPFilesystemIdentity.repoPromptCE(.release).productDisplayName

    func chooseSetup() -> MinibrainImportController.Choice {
        let alert = alert("Set up \(MCPFilesystemIdentity.current.productDisplayName)", """
        Start with an empty profile, or copy your workspaces and conversations from \(source).

        This is offered once. After you start fresh, a copy can no longer be imported into this profile. \(source) keeps working \
        either way, and nothing in it is changed.
        """, buttons: ["Start Fresh", "Import a Copy from \(source)…", "Quit"])
        switch alert.runModal() {
        case .alertFirstButtonReturn: return .startFresh
        case .alertSecondButtonReturn: return .importCopy
        default: return .quit
        }
    }

    func chooseDomain(_ domains: [MinibrainImportController.Domain]) -> String? {
        guard domains.count > 1 else { return domains.first?.name }
        let alert = alert("Which settings should be copied?", """
        More than one version of \(source) has saved settings on this Mac. Settings are copied from one of them only. If one \
        names its own workspace folder, that folder can also decide which workspaces are found.
        """, buttons: ["Continue", "Back"])
        let menu = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 420, height: 26))
        for domain in domains {
            menu.addItem(withTitle: domain.customFolder.map { "\(domain.name) (workspaces in \($0))" } ?? domain.name)
        }
        alert.accessoryView = menu
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        return domains[menu.indexOfSelectedItem].name
    }

    func confirm(folders: [URL]) -> Bool {
        alert("Read these folders too?", """
        Some workspaces are kept outside \(source)'s own folder. They will be copied into \(product). The folders themselves are only read.

        \(folders.map(\.path).joined(separator: "\n"))
        """, buttons: ["Continue", "Back"]).runModal() == .alertFirstButtonReturn
    }

    func confirm(_ plan: MinibrainImportPlan) -> Bool {
        let title = "Copy \(plan.workspaces.count) workspaces and \(plan.conversationCount) conversations?"
        let alert = alert(title, Self.terms(source: source, product: product), buttons: ["Copy", "Back"])
        alert.accessoryView = details(Self.summary(plan))
        return alert.runModal() == .alertFirstButtonReturn
    }

    nonisolated static func terms(source: String, product: String) -> String {
        """
        Keep \(source) closed until the copy is done. If anything in it changes, the copy stops and nothing is imported.

        Both apps will have the same conversations, with the same IDs. Continuing one here starts a new session with the AI provider \
        and does not change the other app's copy. Conversations keep their Auto-wake and edit-review choices, but Keep-alive is off. \
        Links are kept as history only. Conversations no longer own the ones they started.

        App-wide permissions are not copied. By default, \(product) gives Overseers full access and new conversations apply edits \
        without review. You can change both.

        Not copied: sign-ins, connected devices, tool configuration, Git data and worktrees, and the settings for chat, \
        models, providers and automation. \(product) creates its own device identity and MCP configuration. Conversations that ran in \
        a \(source) worktree can be read but not continued. Provider keys saved by an earlier Make Work build may still be available.
        """
    }

    nonisolated static func summary(_ plan: MinibrainImportPlan) -> String {
        let space = ByteCountFormatter.string(fromByteCount: plan.requiredBytes, countStyle: .file)
        let left = plan.omissions.map(line)
        return (
            ["Read from:"] + plan.readRoots.map { "  " + $0.path }.sorted() + ["Settings from: \(plan.source.domain)", "Space needed: \(space)"]
                + (left.isEmpty ? [] : ["Left behind:"] + left)
        ).joined(separator: "\n")
    }

    func recover(from error: Error) -> MinibrainImportController.Recovery {
        // Looking again would find the same settings.
        let keepsSettings = MinibrainProfileBootstrap.Recovery(error) == .keepCurrentSettings
        let alert = alert(
            "Nothing was imported", error.localizedDescription + "\n\n\(source) was not changed.",
            buttons: [keepsSettings ? "Keep Current Settings" : "Check Again", "Start Fresh", "Back", "Quit"]
        )
        switch alert.runModal() {
        case .alertFirstButtonReturn: return keepsSettings ? .keepCurrentSettings : .checkAgain
        case .alertSecondButtonReturn: return .startFresh
        case .alertThirdButtonReturn: return .back
        default: return .quit
        }
    }

    func confirmCleanup(_ items: [MinibrainAbandonedImports.Item]) -> Bool {
        let alert = alert("Remove unfinished setup data?", """
        An earlier setup of \(product) was interrupted and left a partial copy behind. It is not used, and \(source) does not need it.
        """, buttons: ["Keep", "Remove"])
        alert.accessoryView = details(items.map { "\($0.startedAt.formatted()): \($0.url.path)" }.joined(separator: "\n"))
        return alert.runModal() == .alertSecondButtonReturn
    }

    func showCompletion(_ report: MinibrainImportReport) {
        let counts = report.counts
        var text = "\(counts.workspaces) workspaces, \(counts.conversations) conversations and \(counts.chats) chats were copied."
        if counts.blockedConversations > 0 {
            text += " \(counts.blockedConversations) conversations ran in a folder that was not copied. You can read them, and start a new chat to continue."
        }
        let alert = alert("The copy is ready", text, buttons: ["Open \(MCPFilesystemIdentity.current.productDisplayName)"])
        let details = Self.details(report)
        if !details.isEmpty { alert.accessoryView = self.details(details) }
        alert.runModal()
    }

    /// Former links are shown as addresses this app can open. Linking the conversations again is up to the user.
    nonisolated static func details(_ report: MinibrainImportReport) -> String {
        let links = report.links.compactMap { link -> String? in
            let ends = [link.first, link.second].compactMap { end in
                end.url.flatMap { isSession($0) ? "  \(end.name): \($0.absoluteString)" : nil }
            }
            return ends.count == 2 ? ends.joined(separator: "\n") : nil
        }
        return (
            (links.isEmpty ? [] : ["Conversations that were linked:"] + links)
                + (report.omissions.isEmpty ? [] : ["Left behind:"] + report.omissions.map(line))
        ).joined(separator: "\n")
    }

    private nonisolated static func isSession(_ url: URL) -> Bool {
        if case .route(.sessionLookup) = AppDeepLinkRoute.parse(url: url) { true } else { false }
    }

    private nonisolated static func line(_ omission: MinibrainImportReport.Omission) -> String {
        "  " + omission.item + (omission.reason == .unsupportedOrDamaged ? " (damaged or not supported)" : "")
    }

    // MARK: - Work

    func perform<Value>(
        _ title: String, control: MinibrainImportControl,
        _ work: @escaping (@escaping (MinibrainProfileImporter.Progress) -> Void) throws -> Value
    ) throws -> Value {
        // Until the work has cleaned up after itself, a request to terminate only stops it.
        let termination = DebugStateBootstrap.TerminationRequest.install()
        defer { termination?.finish() }
        let shared = SharedState<Value>()
        let panel = ProgressPanel(title: title) { control.stop() }
        let session = NSApplication.shared.beginModalSession(for: panel.window)
        defer {
            NSApplication.shared.endModalSession(session)
            panel.window.orderOut(nil)
        }
        DispatchQueue.global(qos: .userInitiated).async {
            shared.finish(Result { try work { shared.report($0) } })
        }
        while true {
            let (progress, result) = shared.read()
            if let result { return try result.get() }
            panel.show(progress)
            _ = NSApplication.shared.runModalSession(session)
            RunLoop.current.run(mode: .modalPanel, before: Date(timeIntervalSinceNow: 0.05))
        }
    }

    private final class SharedState<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var progress: MinibrainProfileImporter.Progress?
        private var result: Result<Value, Error>?

        func report(_ value: MinibrainProfileImporter.Progress) {
            lock.withLock { progress = value }
        }

        func finish(_ value: Result<Value, Error>) {
            lock.withLock { result = value }
        }

        func read() -> (MinibrainProfileImporter.Progress?, Result<Value, Error>?) {
            lock.withLock { (progress, result) }
        }
    }

    @MainActor private final class ProgressPanel: NSObject {
        let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 380, height: 110), styleMask: [.titled], backing: .buffered, defer: false)
        private let bar = NSProgressIndicator(frame: NSRect(x: 20, y: 62, width: 340, height: 16))
        private let cancel: () -> Void

        init(title: String, cancel: @escaping () -> Void) {
            self.cancel = cancel
            super.init()
            window.title = title
            window.isReleasedWhenClosed = false
            bar.isIndeterminate = true
            bar.startAnimation(nil)
            let button = NSButton(title: "Cancel", target: self, action: #selector(stop))
            button.keyEquivalent = "\u{1b}"
            button.frame = NSRect(x: 270, y: 16, width: 90, height: 28)
            [bar, button].forEach { window.contentView?.addSubview($0) }
            window.center()
        }

        func show(_ progress: MinibrainProfileImporter.Progress?) {
            guard let progress, progress.totalBytes > 0 else { return }
            bar.isIndeterminate = false
            bar.maxValue = Double(progress.totalBytes)
            bar.doubleValue = Double(progress.completedBytes)
        }

        @objc private func stop(_ sender: NSButton) {
            sender.isEnabled = false
            cancel()
        }
    }

    private func alert(_ title: String, _ text: String, buttons: [String]) -> NSAlert {
        NSApplication.shared.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        for button in buttons {
            alert.addButton(withTitle: button)
        }
        return alert
    }

    private func details(_ text: String) -> NSView {
        let scroll = NSTextView.scrollableTextView()
        scroll.frame = NSRect(x: 0, y: 0, width: 420, height: 140)
        if let view = scroll.documentView as? NSTextView {
            view.isEditable = false
            view.string = text
        }
        return scroll
    }
}
