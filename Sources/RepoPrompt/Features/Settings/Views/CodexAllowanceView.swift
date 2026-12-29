import Combine
import RepoPromptCodexProvider
import SwiftUI

@MainActor
final class CodexAllowanceStore: ObservableObject {
    /// The connection setter invalidates the epoch synchronously. Read defaults only on Check.
    static let shared = CodexAllowanceStore(service: .shared, fence: .shared, checkConnection: {
        UserDefaults.standard.bool(forKey: "CodexCLIConnected")
    }, connected: { !CodexManagedSessionFence.shared.isFenced })

    private let service: CodexManagedAuthRecoveryService
    private let fence: CodexManagedSessionFence
    private let checkConnection: () -> Bool
    private let connected: () -> Bool
    private var publication: CodexManagedSessionFence.Token?
    @Published private var report: CodexAllowance?
    @Published private(set) var checking = false
    @Published private(set) var lastCheck: Date?
    private var subscriptions = Set<AnyCancellable>()

    init(service: CodexManagedAuthRecoveryService, fence: CodexManagedSessionFence, checkConnection: @escaping () -> Bool = { true }, connected: @escaping () -> Bool) {
        self.checkConnection = checkConnection
        self.service = service
        self.fence = fence
        self.connected = connected
        NotificationCenter.default.publisher(for: .codexConnectionChanged)
            .sink { [epoch = service.allowanceEpoch] _ in epoch.invalidate() }
            .store(in: &subscriptions)
        NotificationCenter.default.publisher(for: CodexAllowanceEpoch.changed)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, let report, report.generation != service.allowanceEpoch.current else { return }
                self.report = nil
            }.store(in: &subscriptions)
        fence.$isFenced.sink { [weak self] fenced in
            if fenced {
                self?.report = nil
            }
        }.store(in: &subscriptions)
    }

    func check() async {
        guard !checking else { return }
        checking = true
        report = nil
        defer {
            lastCheck = Date()
            checking = false
        }
        let token = fence.capturePublicationToken()
        guard checkConnection(), connected(), fence.allowsCodexSessionInstallation(token),
              let result = await service.checkAllowance(), checkConnection(), connected(), fence.allowsCodexSessionInstallation(token),
              result.isCurrent(at: Date(), epoch: service.allowanceEpoch) else { return }
        publication = token
        report = result
    }

    var current: CodexAllowance? {
        guard connected(), let publication, fence.allowsCodexSessionInstallation(publication),
              let report, report.isCurrent(at: Date(), epoch: service.allowanceEpoch) else { return nil }
        return report
    }

    func chooserAllowance() -> String? {
        current?.chooserText(at: Date(), epoch: service.allowanceEpoch)
    }
}

struct CodexAllowanceView: View {
    @ObservedObject private var store = CodexAllowanceStore.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button(store.checking ? "Checking…" : "Check Codex allowance") {
                Task { await store.check() }
            }
            .disabled(store.checking)
            if !store.checking, let check = store.lastCheck {
                TimelineView(.explicit([check, store.current?.expiry ?? check])) { _ in
                    VStack(alignment: .leading, spacing: 3) {
                        if let report = store.current {
                            Text(verbatim: report.account.identityLabel)
                            ForEach(report.windows.indices, id: \.self) { index in
                                let window = report.windows[index]
                                Text("\(window.duration) · \(window.remaining)% remaining · Resets \(window.reset.formatted())")
                            }
                        } else {
                            Text("Allowance unknown. Check again for current limits.")
                        }
                        Text("Last checked \(check.formatted())").foregroundStyle(.secondary)
                    }
                }
            }
        }
    }
}
