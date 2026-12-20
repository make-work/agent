import Foundation

/// Immutable identity and presentation for a detected app update.
struct AvailableUpdateNotice: Equatable {
    let channel: UpdateChannel
    let version: String
    let buildNumber: String?
    let shortCommitSHA: String?
    let date: Date?
    let releaseNotes: String?
    let downloadURL: URL?

    init(
        channel: UpdateChannel,
        version: String,
        buildNumber: String?,
        shortCommitSHA: String?,
        date: Date?,
        releaseNotes: String?,
        downloadURL: URL? = nil
    ) {
        self.channel = channel
        self.version = version
        self.buildNumber = buildNumber
        self.shortCommitSHA = shortCommitSHA
        self.date = date
        self.releaseNotes = releaseNotes
        self.downloadURL = downloadURL
    }

    var versionLabel: String {
        let trimmedVersion = version.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedVersion.isEmpty else { return "Unknown" }
        return trimmedVersion.lowercased().hasPrefix("v") ? trimmedVersion : "v\(trimmedVersion)"
    }

    var detailedVersionLabel: String {
        switch channel {
        case .stable:
            var components = ["Version \(versionLabel)"]
            if let normalizedBuildNumber {
                components.append("Build \(normalizedBuildNumber)")
            }
            return components.joined(separator: " · ")
        case .tip:
            var components = [normalizedBuildNumber.map { "Tip build \($0)" } ?? "Tip update"]
            components.append("Version \(versionLabel)")
            if let normalizedShortCommitSHA {
                components.append("Commit \(normalizedShortCommitSHA)")
            }
            return components.joined(separator: " · ")
        }
    }

    var toolbarLabel: String {
        switch channel {
        case .stable:
            "Update \(versionLabel)"
        case .tip:
            normalizedBuildNumber.map { "Tip build \($0)" } ?? "Tip \(versionLabel)"
        }
    }

    var availabilityStatus: String {
        "\(detailedVersionLabel) is available"
    }

    var availableTooltip: String {
        "\(detailedVersionLabel) is available — click to update and relaunch"
    }

    var notReadyTooltip: String {
        "\(detailedVersionLabel) is available, but updates are not ready yet"
    }

    var accessibilityLabel: String {
        "\(detailedVersionLabel) update available"
    }

    var accessibilityHint: String {
        "Opens the update dialog to install this update and relaunch the app."
    }

    var menuInstallTitle: String {
        switch channel {
        case .stable:
            guard let normalizedBuildNumber else { return "Update & Relaunch to \(versionLabel)…" }
            return "Update & Relaunch to \(versionLabel) (build \(normalizedBuildNumber))…"
        case .tip:
            var context = [versionLabel]
            if let normalizedShortCommitSHA {
                context.append("commit \(normalizedShortCommitSHA)")
            }
            let tipBuild = normalizedBuildNumber.map { "Tip Build \($0)" } ?? "Tip Update"
            return "Install \(tipBuild) (\(context.joined(separator: ", ")))…"
        }
    }

    var installButtonTitle: String {
        switch channel {
        case .stable:
            guard let normalizedBuildNumber else { return "Update & Relaunch…" }
            return "Update & Relaunch to \(versionLabel) (build \(normalizedBuildNumber))…"
        case .tip:
            return normalizedBuildNumber.map { "Install Tip Build \($0)" } ?? "Install Tip Update"
        }
    }

    static func marketingVersion(fromTipTitle title: String?) -> String? {
        guard let title = title?.trimmingCharacters(in: .whitespacesAndNewlines),
              title.lowercased().hasPrefix("tip build "),
              let versionSeparator = title.range(of: " · v", options: .caseInsensitive),
              let commitSeparator = title.range(
                  of: " · commit ",
                  options: .caseInsensitive,
                  range: versionSeparator.upperBound ..< title.endIndex
              )
        else { return nil }

        let candidate = title[versionSeparator.upperBound ..< commitSeparator.lowerBound]
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let allowedCharacters = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-"))
        guard !candidate.isEmpty,
              candidate.unicodeScalars.allSatisfy({ allowedCharacters.contains($0) })
        else { return nil }
        return candidate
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

    private var normalizedBuildNumber: String? {
        guard let buildNumber = buildNumber?.trimmingCharacters(in: .whitespacesAndNewlines),
              !buildNumber.isEmpty else { return nil }
        return buildNumber
    }

    private var normalizedShortCommitSHA: String? {
        guard let shortCommitSHA = shortCommitSHA?.trimmingCharacters(in: .whitespacesAndNewlines),
              !shortCommitSHA.isEmpty else { return nil }
        return shortCommitSHA
    }
}
