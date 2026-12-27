import AppKit
import RepoPromptDesignSystem
import RepoPromptDomainRuntime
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
    let copyToPasteboard: @MainActor @Sendable (Data) -> Bool

    @ObservedObject private var fontScale = FontScaleManager.shared
    private var fontPreset: FontScalePreset {
        fontScale.preset
    }

    @State private var snapshot: AgentsMapConnection.Snapshot?
    @State private var pendingReplacement: AgentsMapConnection.Snapshot?
    @State private var justCopied = false
    @State private var errorMessage: String?
    @State private var isWorking = false
    @State private var showReplaceConfirmation = false

    init(
        connection: AgentsMapConnection = .shared, initialSnapshot: AgentsMapConnection.Snapshot? = nil,
        copyToPasteboard: @escaping @MainActor @Sendable (Data) -> Bool = { AgentsMapConnectionClipboard.copyConnectJSON($0) }
    ) {
        _snapshot = State(initialValue: initialSnapshot)
        self.connection = connection
        self.copyToPasteboard = copyToPasteboard
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                if let snapshot, case .connected = snapshot.state {
                    Label("Connected", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    Spacer()
                    Button("Disconnect") { performDisconnect(snapshot) }
                } else {
                    Text(snapshot?.state == .unreadable ? "The saved connection can't be read. Connect again to replace it." : "Not connected")
                    Spacer()
                    Button("Connect \(AgentsMapDirectSend.displayName)", action: openMap).buttonStyle(.borderedProminent)
                    if let snapshot, snapshot.state == .unreadable { Button("Disconnect") { performDisconnect(snapshot) } }
                }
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

    private static let mapRoot = "http://127.0.0.1:47613/"

    static func connectionPage(for response: URLResponse) -> URL? {
        guard let http = response as? HTTPURLResponse, http.url?.absoluteString == mapRoot,
              http.statusCode == 200, http.value(forHTTPHeaderField: "X-Agents-Map") != nil else { return nil }
        return URL(string: mapRoot + "#connect-minibrain-agent")
    }

    private func openMap() {
        guard let url = URL(string: Self.mapRoot) else { return }
        isWorking = true
        errorMessage = nil
        Task {
            defer { isWorking = false }
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 2)
            request.httpMethod = "HEAD"
            do {
                let (_, response) = try await URLSession.shared.data(for: request)
                guard let page = Self.connectionPage(for: response) else { throw URLError(.badServerResponse) }
                NSWorkspace.shared.open(page)
            } catch {
                errorMessage = "\(AgentsMapDirectSend.shortName) isn't running on this Mac. Open it, then try again."
            }
        }
    }

    private func refreshState() {
        Task {
            let next = await connection.snapshot()
            if snapshot != next {
                justCopied = false
                errorMessage = nil
            }
            snapshot = next
        }
    }

    private func performConnect(_ expected: AgentsMapConnection.Snapshot) {
        isWorking = true
        justCopied = false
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

    private func performDisconnect(_ expected: AgentsMapConnection.Snapshot) {
        isWorking = true
        justCopied = false
        errorMessage = nil
        Task {
            do {
                try await connection.disconnect(ifUnchanged: expected)
                snapshot = await connection.snapshot()
                isWorking = false
            } catch {
                snapshot = await connection.snapshot()
                errorMessage = "Couldn't remove the connection. It still works."
                isWorking = false
            }
        }
    }
}
