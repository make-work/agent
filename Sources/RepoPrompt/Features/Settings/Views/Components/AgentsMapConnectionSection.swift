import AppKit
import RepoPromptDesignSystem
import RepoPromptDomainRuntime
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

    @State private var connectionState: AgentsMapConnection.State = .notConnected
    @State private var justCopied = false
    @State private var errorMessage: String?
    @State private var isWorking = false
    @State private var showReplaceConfirmation = false

    init(
        connection: AgentsMapConnection = .shared,
        copyToPasteboard: @escaping @MainActor @Sendable (Data) -> Bool = { AgentsMapConnectionClipboard.copyConnectJSON($0) }
    ) {
        self.connection = connection
        self.copyToPasteboard = copyToPasteboard
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch connectionState {
            case .notConnected:
                Text("Anything on this Mac that can read the saved connection can send as Agents Map.")
                    .font(fontPreset.captionFont)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Button("Connect Agents Map") {
                    performConnect()
                }
                .buttonStyle(CustomButtonStyle())
                .disabled(isWorking)

            case let .connected(tokenID, createdAt):
                VStack(alignment: .leading, spacing: 4) {
                    Text("Connection \(tokenID), created \(Self.formatCreatedDate(createdAt)).")
                        .font(fontPreset.captionFont)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    if justCopied {
                        Text("Copied. Paste it into Agents Map now. It can't be shown again.")
                            .font(fontPreset.captionFont)
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                HStack(spacing: 10) {
                    Button("Replace…") {
                        showReplaceConfirmation = true
                    }
                    .buttonStyle(CustomButtonStyle())
                    .disabled(isWorking)

                    Button("Disconnect") {
                        performDisconnect()
                    }
                    .buttonStyle(CustomButtonStyle())
                    .disabled(isWorking)
                }

            case .unreadable:
                Text("The saved connection can't be read. Connect again to replace it.")
                    .font(fontPreset.captionFont)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 10) {
                    Button("Connect Agents Map") {
                        performConnect()
                    }
                    .buttonStyle(CustomButtonStyle())
                    .disabled(isWorking)

                    Button("Disconnect") {
                        performDisconnect()
                    }
                    .buttonStyle(CustomButtonStyle())
                    .disabled(isWorking)
                }
            }

            if let errorMessage {
                Text(errorMessage)
                    .font(fontPreset.captionFont)
                    .foregroundColor(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .preference(key: SectionCount.self, value: 1)
        .onAppear {
            justCopied = false
            errorMessage = nil
            refreshState()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshState()
        }
        .alert("Replace the connection?", isPresented: $showReplaceConfirmation) {
            Button("Replace", role: .destructive) {
                performConnect()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Agents Map can't use its current one after this.")
        }
    }

    private func refreshState() {
        Task {
            let next = await connection.state()
            connectionState = next
            if case .connected = next {} else {
                justCopied = false
            }
        }
    }

    private func performConnect() {
        isWorking = true
        justCopied = false
        errorMessage = nil
        Task {
            do {
                let payload = try await connection.connect()
                let next = await connection.state()
                connectionState = next
                if copyToPasteboard(payload) {
                    justCopied = true
                    errorMessage = nil
                } else {
                    justCopied = false
                    errorMessage = "Couldn't copy the connection. Choose Replace… to make a new one."
                }
                isWorking = false
            } catch {
                let next = await connection.state()
                connectionState = next
                justCopied = false
                errorMessage = "Couldn't save the connection. Nothing changed."
                isWorking = false
            }
        }
    }

    private func performDisconnect() {
        isWorking = true
        justCopied = false
        errorMessage = nil
        Task {
            do {
                try await connection.disconnect()
                let next = await connection.state()
                connectionState = next
                isWorking = false
            } catch {
                let next = await connection.state()
                connectionState = next
                errorMessage = "Couldn't remove the connection. It still works."
                isWorking = false
            }
        }
    }

    static func formatCreatedDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "d MMM yyyy"
        return formatter.string(from: date)
    }
}
