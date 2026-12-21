import Combine
import RepoPromptDesignSystem
import SwiftUI

enum UpdateAvailableToolbarSnapshot: Equatable {
    case hidden
    case available(notice: AvailableUpdateNotice, canPerformAction: Bool)
}

@MainActor
final class UpdateAvailableToolbarStateObserver: ObservableObject {
    @Published private(set) var snapshot: UpdateAvailableToolbarSnapshot

    private var cancellables = Set<AnyCancellable>()

    init(sparkleManager: SparkleUpdaterManager) {
        snapshot = Self.makeSnapshot(
            availableUpdate: sparkleManager.availableUpdate,
            canPerformAction: sparkleManager.canInstallAvailableUpdate
        )

        Publishers.CombineLatest4(
            sparkleManager.$availableUpdate.removeDuplicates(),
            sparkleManager.$updaterStarted.removeDuplicates(),
            sparkleManager.$sparkleConfigurationValid.removeDuplicates(),
            sparkleManager.$canCheckForUpdates.removeDuplicates()
        )
        .map { availableUpdate, updaterStarted, sparkleConfigurationValid, canCheckForUpdates in
            Self.makeSnapshot(
                availableUpdate: availableUpdate,
                canPerformAction: SparkleUpdaterManager.canInstallAvailableUpdate(
                    updaterStarted: updaterStarted,
                    sparkleConfigurationValid: sparkleConfigurationValid,
                    canCheckForUpdates: canCheckForUpdates
                )
            )
        }
        .removeDuplicates()
        .receive(on: RunLoop.main)
        .sink { [weak self] snapshot in
            guard let self, self.snapshot != snapshot else { return }
            self.snapshot = snapshot
        }
        .store(in: &cancellables)
    }

    private nonisolated static func makeSnapshot(
        availableUpdate: AvailableUpdateNotice?,
        canPerformAction: Bool
    ) -> UpdateAvailableToolbarSnapshot {
        guard let availableUpdate else { return .hidden }
        return .available(
            notice: availableUpdate,
            canPerformAction: canPerformAction
        )
    }
}

/// Compact toolbar affordance for a known available app update.
@MainActor
struct UpdateAvailableToolbarPill: View {
    private let sparkleManager: SparkleUpdaterManager
    @StateObject private var observer: UpdateAvailableToolbarStateObserver

    init(sparkleManager: SparkleUpdaterManager) {
        self.sparkleManager = sparkleManager
        _observer = StateObject(wrappedValue: UpdateAvailableToolbarStateObserver(sparkleManager: sparkleManager))
    }

    var body: some View {
        switch observer.snapshot {
        case .hidden:
            EmptyView()
        case let .available(notice, canPerformAction):
            Button {
                guard sparkleManager.availableUpdate != nil,
                      sparkleManager.canInstallAvailableUpdate
                else { return }
                sparkleManager.installUpdate()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "arrow.down.circle.fill")
                        .imageScale(.small)
                    Text(notice.toolbarLabel)
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .frame(minWidth: 76)
                .foregroundStyle(.white)
                .background(
                    Capsule(style: .continuous)
                        .fill(Color.accentColor)
                )
            }
            .buttonStyle(.plain)
            .padding(.trailing, 8)
            .disabled(!canPerformAction)
            .hoverTooltip(
                canPerformAction ? notice.availableTooltip : notice.notReadyTooltip,
                .bottom
            )
            .accessibilityLabel(notice.accessibilityLabel)
            .accessibilityHint(
                canPerformAction ? notice.accessibilityHint : "The update action is not available yet."
            )
        }
    }
}
