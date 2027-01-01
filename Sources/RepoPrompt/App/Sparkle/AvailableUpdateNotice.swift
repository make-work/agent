import Foundation

/// The feed version remains available for diagnostics. The UI names the release, or its build when the
/// download address carries no release name.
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

    /// The name on the release page, such as "89-alpha.2" or "89". The feed title carries only the release and
    /// the build, but the release tag in the signed download address ends in `-b<release>.<alpha>-<commit>`.
    private var releaseName: String? {
        Self.parsedReleaseName(from: downloadURL, channel: channel)
    }

    static func parsedReleaseName(from downloadURL: URL?, channel: UpdateChannel) -> String? {
        guard channel != .tip, let tag = downloadURL?.deletingLastPathComponent().lastPathComponent,
              let match = tag.firstMatch(of: #/-b([0-9]+)\.([0-9]+)-[0-9a-f]{8}$/#)
        else { return nil }
        return channel == .alpha ? "\(match.1)-alpha.\(match.2)" : String(match.1)
    }

    private var updateLabel: String {
        if let releaseName { return "Version \(releaseName)" }
        return switch channel {
        case .stable: normalizedBuildNumber.map { "Build \($0)" } ?? "An update"
        case .alpha: normalizedBuildNumber.map { "Alpha build \($0)" } ?? "An alpha update"
        case .tip: normalizedBuildNumber.map { "Tip build \($0)" } ?? "A Tip update"
        }
    }

    var toolbarLabel: String {
        if let releaseName { return "Update to \(releaseName)" }
        return switch channel {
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
        if let releaseName { return "Update & Relaunch to \(releaseName)…" }
        return switch channel {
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
