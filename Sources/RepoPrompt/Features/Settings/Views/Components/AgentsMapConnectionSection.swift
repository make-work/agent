import AppKit
import Combine
import RepoPromptDesignSystem
import RepoPromptDomainRuntime
import RepoPromptSettingsCore
import RepoPromptSettingsUI
import RepoPromptShared
import SwiftUI

enum AgentsMapConnectionClipboard {
    static let concealedType = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")

    @MainActor
    static func copyConnectJSON(_ data: Data, to pasteboard: NSPasteboard = .general) -> Bool {
        guard let json = String(data: data, encoding: .utf8) else { return false }
        pasteboard.prepareForNewContents(with: .currentHostOnly)
        let item = NSPasteboardItem()
        guard item.setString(json, forType: .string),
              item.setData(Data(), forType: concealedType)
        else { return false }
        return pasteboard.writeObjects([item])
    }
}

struct AgentsMapConnectionSection: View {
    /// Lets a hosting view count sections without inspecting the connection or the clipboard.
    struct SectionCount: PreferenceKey {
        static let defaultValue = 0
        static func reduce(value: inout Int, nextValue: () -> Int) {
            value += nextValue()
        }
    }

    let connection: AgentsMapConnection
    private let featureChanges: AnyPublisher<OptionalFeatureSnapshot, Never>
    let copyToPasteboard: @MainActor @Sendable (Data) -> Bool

    @ObservedObject private var fontScale = FontScaleManager.shared
    private var fontPreset: FontScalePreset {
        fontScale.preset
    }

    @State private var computerUse: AgentsMapConnection.ComputerUseChoice
    @State private var snapshot: AgentsMapConnection.Snapshot?
    @State private var pendingReplacement: AgentsMapConnection.Snapshot?
    @State private var justCopied = false
    @State private var errorMessage: String?
    @State private var isWorking = false
    @State private var showReplaceConfirmation = false
    @State private var pairing: AgentsMapNavigation.Pairing?
    @State private var promptCopied = false

    static let installPrompt = """
    Install \(AgentsMapDirectSend.displayName) on this Mac following https://github.com/make-work/minibrain/blob/main/plugins/app/SETUP.md
    Reuse an existing installation. Ask before enabling startup at login. Verify Map is running and let me confirm the connection in Agent. Keep connection codes out of chat.
    """

    init(
        connection: AgentsMapConnection = AppDomainRuntimeComposition.agentsMapConnection,
        initialSnapshot: AgentsMapConnection.Snapshot? = nil,
        copyToPasteboard: @escaping @MainActor @Sendable (Data) -> Bool = { AgentsMapConnectionClipboard.copyConnectJSON($0) }
    ) {
        _snapshot = State(initialValue: initialSnapshot)
        _computerUse = State(initialValue: connection.computerUseChoice)
        self.connection = connection
        featureChanges = connection === AppDomainRuntimeComposition.agentsMapConnection
            ? GlobalSettingsStore.shared.optionalFeatureChanges
            : Empty().eraseToAnyPublisher()
        self.copyToPasteboard = copyToPasteboard
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                if let snapshot, snapshot.state != .notConnected {
                    if snapshot.state == .unreadable {
                        Text("The saved connection can’t be read. Disconnect first, then connect again.")
                    } else {
                        Text("Connection saved in Agent. Check Map to confirm it works.")
                    }
                    Spacer()
                    Button("Disconnect") { performDisconnect(snapshot) }
                } else if let snapshot {
                    Text("Not connected")
                    Spacer()
                    Button(pairing == nil ? "Connect Map" : "Retry") { openMap(snapshot) }
                        .buttonStyle(.borderedProminent)
                } else {
                    Text("Checking saved connection…")
                }
            }
            if let snapshot, case .connected = snapshot.state, snapshot.mapEnabled {
                SettingToggle(
                    title: "Allow model changes without asking",
                    description: "Until Agent quits, this connection can change models and reasoning effort, including during Computer Use. Costs can change. Switching providers still requires approval.",
                    isOn: Binding(
                        get: { snapshot.routineAllowed },
                        set: { setRoutineAllowed($0, for: snapshot) }
                    )
                )
                .fixedSize(horizontal: false, vertical: true)
            }
            SettingToggle(
                title: "Allow Computer Use without asking",
                description: AgentsMapConfirmation.computerUseWarning,
                isOn: Binding(get: { computerUse.allowed }, set: { setComputerUseAllowed($0, for: computerUse) })
            )
            .fixedSize(horizontal: false, vertical: true)
            if snapshot?.state == .notConnected {
                if pairing == .unavailable {
                    Text("Map didn’t respond. Open it and retry, or use the setup prompt below.")
                } else if pairing == .openFailed {
                    Text("Map responded, but Agent couldn’t open its connection page.")
                }
                DisclosureGroup("Install with an agent") {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Paste into a chat with an agent on this Mac.")
                        Text(verbatim: Self.installPrompt).textSelection(.enabled)
                        Button(promptCopied ? "Copied" : "Copy prompt") {
                            let board = NSPasteboard.general
                            board.clearContents()
                            promptCopied = board.setString(Self.installPrompt, forType: .string)
                            errorMessage = promptCopied ? nil : "Couldn’t copy the prompt. Select the text to copy it."
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.font(fontPreset.captionFont)
            }
            DisclosureGroup("Connect an older \(AgentsMapDirectSend.shortName)") {
                VStack(alignment: .leading, spacing: 8) {
                    if let snapshot, snapshot.state == .notConnected {
                        Button("Copy connection code") { performConnect(snapshot) }
                    } else if let snapshot, case .connected = snapshot.state {
                        Button("Replace connection…") {
                            pendingReplacement = snapshot
                            showReplaceConfirmation = true
                        }
                    }
                    if justCopied {
                        Text("Copied. Paste the code into \(AgentsMapDirectSend.shortName) now. You can't view it again.")
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.font(fontPreset.captionFont).disabled(snapshot == nil || snapshot?.state == .unreadable)

            if let errorMessage {
                Text(errorMessage)
                    .font(fontPreset.captionFont)
                    .foregroundColor(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .disabled(isWorking)
        .preference(key: SectionCount.self, value: 1)
        .onReceive(NotificationCenter.default.publisher(for: AgentsMapConnection.didChange, object: connection).receive(on: DispatchQueue.main)) { _ in
            refreshState()
        }
        .onReceive(featureChanges) { features in
            if snapshot?.matchesMap(features) != true { refreshState() }
        }
        .onAppear {
            justCopied = false
            errorMessage = nil
            refreshState()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshState()
        }
        .alert("Replace the connection?", isPresented: $showReplaceConfirmation, presenting: pendingReplacement) { expected in
            Button("Replace", role: .destructive) {
                performConnect(expected)
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("\(AgentsMapDirectSend.shortName) can't use its current connection after this.")
        }
    }

    private func openMap(_ expected: AgentsMapConnection.Snapshot) {
        isWorking = true
        errorMessage = nil
        promptCopied = false
        Task {
            defer { isWorking = false }
            let result = await AgentsMapNavigation(connection: connection).startPairing(expected)
            guard snapshot == expected else { return }
            if result == .changed {
                refreshState()
            } else {
                pairing = result
            }
        }
    }

    private func setComputerUseAllowed(_ allowed: Bool, for expected: AgentsMapConnection.ComputerUseChoice) {
        isWorking = true
        errorMessage = nil
        Task {
            do {
                try await connection.setComputerUseAllowed(allowed, ifUnchanged: expected)
            } catch {
                errorMessage = "Couldn’t save the Computer Use permission. Check the current setting."
            }
            computerUse = connection.computerUseChoice
            isWorking = false
        }
    }

    private func refreshState() {
        computerUse = connection.computerUseChoice
        Task {
            let next = await connection.snapshot()
            if snapshot != next {
                pairing = nil
                justCopied = false
                errorMessage = nil
            }
            snapshot = next
        }
    }

    private func performConnect(_ expected: AgentsMapConnection.Snapshot) {
        isWorking = true
        justCopied = false
        pairing = nil
        errorMessage = nil
        Task {
            do {
                let payload = try await connection.connect(ifUnchanged: expected)
                snapshot = await connection.snapshot()
                if copyToPasteboard(payload) {
                    justCopied = true
                    errorMessage = nil
                } else {
                    justCopied = false
                    errorMessage = "Couldn't copy the connection. Choose Replace connection… to make a new one."
                }
                isWorking = false
            } catch {
                snapshot = await connection.snapshot()
                justCopied = false
                errorMessage = "Couldn't save the connection. Nothing changed."
                isWorking = false
            }
        }
    }

    private func setRoutineAllowed(_ allowed: Bool, for expected: AgentsMapConnection.Snapshot) {
        isWorking = true
        errorMessage = nil
        Task {
            do {
                try await connection.setRoutineAllowed(allowed, ifUnchanged: expected)
            } catch {
                errorMessage = "The connection or permission changed. Check the current setting."
            }
            snapshot = await connection.snapshot()
            isWorking = false
        }
    }

    private func performDisconnect(_ expected: AgentsMapConnection.Snapshot) {
        isWorking = true
        justCopied = false
        pairing = nil
        errorMessage = nil
        Task {
            do {
                try await connection.disconnect(ifUnchanged: expected)
                snapshot = await connection.snapshot()
                isWorking = false
            } catch {
                snapshot = await connection.snapshot()
                errorMessage = "Couldn’t disconnect. Check the connection and try again."
                isWorking = false
            }
        }
    }
}

/// Map's connection record has no port. Only use the same fixed endpoint as pairing,
/// never a port supplied by a message.
struct AgentsMapNavigation {
    static let port = 47613
    static let root = "http://127.0.0.1:\(port)/"
    let connection: AgentsMapConnection
    var reachable: @Sendable () async -> Bool = { await AgentsMapNavigation.probe() }
    var hasHandler: @MainActor (URL) -> Bool = { NSWorkspace.shared.urlForApplication(toOpen: $0) != nil }
    var open: @MainActor (URL) -> Bool = { NSWorkspace.shared.open($0) }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _: URLSession, task _: URLSessionTask, willPerformHTTPRedirection _: HTTPURLResponse,
            newRequest _: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }

    static func isMap(_ response: URLResponse) -> Bool {
        guard let http = response as? HTTPURLResponse, http.url?.absoluteString == root,
              http.statusCode == 200, let version = http.value(forHTTPHeaderField: "X-Agents-Map") else { return false }
        return !version.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static func probe() async -> Bool {
        guard let url = URL(string: root) else { return false }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 2)
        request.httpMethod = "HEAD"
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        do {
            let (_, response) = try await session.data(for: request, delegate: NoRedirect())
            return isMap(response)
        } catch {
            return false
        }
    }

    private static func destination(_ url: URL) -> URL? {
        let raw = url.absoluteString
        guard raw.utf8.count <= 2048,
              let prefix = [root, "http://localhost:\(port)/"].first(where: { raw.hasPrefix($0 + "?") }) else { return nil }
        let query = raw.dropFirst(prefix.count + 1)
        // Decode once. Reject Map page tokens (48 hex digits) and Agent codes (64),
        // including when embedded in an otherwise valid identifier.
        guard let separator = query.firstIndex(of: "="),
              let key = String(query[query.index(after: separator)...]).removingPercentEncoding,
              key.firstMatch(of: /[a-fA-F0-9]{48}/) == nil else { return nil }
        switch query[..<separator] {
        case "card":
            let parts = key.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count == 2, parts.allSatisfy({
                $0.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9._-]{0,63}/) != nil
            }) else { return nil }
            return URL(string: "web+minibrain://card/" + key)
        case "agent":
            guard key.wholeMatch(of: /(?:minibrain-agent:|t3code:)?[A-Za-z0-9][A-Za-z0-9-]{0,79}/) != nil else { return nil }
            return URL(string: "web+minibrain://agent/" + key.replacingOccurrences(of: ":", with: "%3A"))
        default:
            return nil
        }
    }

    @MainActor
    func handleClick(_ original: URL) -> Bool {
        guard let target = Self.destination(original), hasHandler(target) else { return false }
        // Once AppKit's synchronous delegate returns true we own the original HTTP fallback.
        Task {
            let expected = await connection.snapshot()
            guard case .connected = expected.state, await reachable(),
                  await connection.snapshot() == expected, open(target)
            else {
                _ = open(original)
                return
            }
        }
        return true
    }

    enum Pairing: Equatable { case unavailable, openFailed, awaitingApproval, changed }

    @MainActor
    func startPairing(_ expected: AgentsMapConnection.Snapshot) async -> Pairing {
        guard expected.state == .notConnected, await connection.snapshot() == expected else { return .changed }
        let available = await reachable()
        guard await connection.snapshot() == expected else { return .changed }
        guard available else { return .unavailable }
        guard let page = URL(string: Self.root + "#connect-minibrain-agent"), open(page) else { return .openFailed }
        return .awaitingApproval
    }
}
