import Foundation
import Sparkle

/// Only changes Sparkle's user-facing labels. The updater still compares the original versions.
final class SparkleVersionDisplay: NSObject, SPUStandardUserDriverDelegate, SUVersionDisplay {
    static var installedBuildLabel: String {
        installedLabel(
            bundleVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
            release: installedRelease
        )
    }

    private static var installedRelease: String? {
        Bundle.main.object(forInfoDictionaryKey: "MakeWorkRelease") as? String
    }

    static func installedLabel(bundleVersion: String?, release: String?) -> String {
        if let release = trimmed(release) { return release }
        return buildLabel(bundleVersion)
    }

    private static func trimmed(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value
    }

    private static func buildLabel(_ number: String?) -> String {
        guard let number = trimmed(number) else { return "" }
        return "build \(number)"
    }

    func standardUserDriverRequestsVersionDisplayer() -> (any SUVersionDisplay)? {
        self
    }

    /// Sparkle asks for just the installed build when the app is up to date.
    @objc(formatBundleDisplayVersion:withBundleVersion:matchingUpdate:)
    func formatBundleDisplayVersion(
        _ bundleDisplayVersion: String,
        withBundleVersion bundleVersion: String,
        matchingUpdate: SUAppcastItem?
    ) -> String {
        Self.installedLabel(bundleVersion: bundleVersion, release: Self.installedRelease)
    }

    func formatUpdateVersion(
        fromUpdate update: SUAppcastItem,
        andBundleDisplayVersion inOutBundleDisplayVersion: AutoreleasingUnsafeMutablePointer<NSString>,
        withBundleVersion bundleVersion: String
    ) -> String {
        Self.apply(
            availableBuild: update.versionString,
            channel: MakeWorkReleasePolicy.releaseChannel(from: update),
            availableDownloadURL: update.fileURL,
            installedBuild: bundleVersion,
            installedRelease: Self.installedRelease,
            toInstalledDisplayVersion: inOutBundleDisplayVersion
        )
    }

    static func apply(
        availableBuild: String,
        channel: UpdateChannel? = .stable,
        availableDownloadURL: URL? = nil,
        installedBuild: String,
        installedRelease: String? = nil,
        toInstalledDisplayVersion installedDisplayVersion: AutoreleasingUnsafeMutablePointer<NSString>
    ) -> String {
        installedDisplayVersion.pointee = installedLabel(bundleVersion: installedBuild, release: installedRelease) as NSString
        if let channel, let releaseName = AvailableUpdateNotice.parsedReleaseName(from: availableDownloadURL, channel: channel) {
            return releaseName
        }
        let available = buildLabel(availableBuild)
        return channel == .alpha ? "alpha \(available)" : available
    }
}
