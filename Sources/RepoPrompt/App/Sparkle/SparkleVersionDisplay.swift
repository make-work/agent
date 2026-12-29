import Foundation
import Sparkle

/// Only changes Sparkle's user-facing labels. The updater still compares the original versions.
final class SparkleVersionDisplay: NSObject, SPUStandardUserDriverDelegate, SUVersionDisplay {
    static var installedBuildLabel: String {
        buildLabel(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String)
    }

    private static func buildLabel(_ number: String?) -> String {
        guard let number = number?.trimmingCharacters(in: .whitespacesAndNewlines), !number.isEmpty else { return "" }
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
        Self.buildLabel(bundleVersion)
    }

    func formatUpdateVersion(
        fromUpdate update: SUAppcastItem,
        andBundleDisplayVersion inOutBundleDisplayVersion: AutoreleasingUnsafeMutablePointer<NSString>,
        withBundleVersion bundleVersion: String
    ) -> String {
        Self.apply(
            availableBuild: update.versionString,
            isAlpha: MakeWorkReleasePolicy.releaseChannel(from: update) == .alpha,
            installedBuild: bundleVersion,
            toInstalledDisplayVersion: inOutBundleDisplayVersion
        )
    }

    static func apply(
        availableBuild: String,
        isAlpha: Bool = false,
        installedBuild: String,
        toInstalledDisplayVersion installedDisplayVersion: AutoreleasingUnsafeMutablePointer<NSString>
    ) -> String {
        installedDisplayVersion.pointee = buildLabel(installedBuild) as NSString
        let available = buildLabel(availableBuild)
        return isAlpha ? "alpha \(available)" : available
    }
}
