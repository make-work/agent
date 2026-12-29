import Foundation

/// The feed version remains available for diagnostics. Only the build identifies a release in the UI.
struct AvailableUpdateNotice: Equatable {
    let channel: UpdateChannel
    let version: String
    let buildNumber: String?
    let shortCommitSHA: String?
    let date: Date?
    let releaseNotes: String?
    let downloadURL: URL?

    private var normalizedBuildNumber: String? {
        guard let buildNumber = buildNumber?.trimmingCharacters(in: .whitespacesAndNewlines),
              !buildNumber.isEmpty else { return nil }
        return buildNumber
    }

    private var updateLabel: String {
        switch channel {
        case .stable: normalizedBuildNumber.map { "Build \($0)" } ?? "An update"
        case .alpha: normalizedBuildNumber.map { "Alpha build \($0)" } ?? "An alpha update"
        case .tip: normalizedBuildNumber.map { "Tip build \($0)" } ?? "A Tip update"
        }
    }

    var toolbarLabel: String {
        switch channel {
        case .stable: normalizedBuildNumber.map { "Update to build \($0)" } ?? "Update"
        case .alpha: normalizedBuildNumber.map { "Update to alpha build \($0)" } ?? "Alpha update"
        case .tip: normalizedBuildNumber.map { "Tip build \($0)" } ?? "Tip update"
        }
    }

    var availabilityStatus: String {
        "\(updateLabel) is available"
    }

    var availableTooltip: String {
        "\(availabilityStatus) — click to update and relaunch"
    }

    var notReadyTooltip: String {
        "\(availabilityStatus), but updates are not ready yet"
    }

    var accessibilityLabel: String {
        availabilityStatus
    }

    var accessibilityHint: String {
        "Opens the update dialog to install this update and relaunch the app."
    }

    var menuInstallTitle: String {
        channel == .tip ? "\(installButtonTitle)…" : installButtonTitle
    }

    var installButtonTitle: String {
        switch channel {
        case .stable: normalizedBuildNumber.map { "Update & Relaunch to build \($0)…" } ?? "Update & Relaunch…"
        case .alpha: normalizedBuildNumber.map { "Update & Relaunch to alpha build \($0)…" } ?? "Update & Relaunch to alpha…"
        case .tip: normalizedBuildNumber.map { "Install Tip Build \($0)" } ?? "Install Tip Update"
        }
    }

    static func shortCommitSHA(fromTipTitle title: String?) -> String? {
        guard let title,
              let separator = title.range(of: " · commit ", options: .caseInsensitive)
        else { return nil }

        let candidate = title[separator.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        guard (7 ... 40).contains(candidate.count),
              candidate.unicodeScalars.allSatisfy({ CharacterSet(charactersIn: "0123456789abcdefABCDEF").contains($0) })
        else { return nil }
        return candidate
    }
}
