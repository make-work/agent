// Modified by Make Work Ltd.

import Foundation
import RepoPromptSecureStorage
import RepoPromptShared
import Sparkle

enum UpdateChannel: String, Identifiable {
    case stable
    case alpha
    case tip

    var id: String {
        rawValue
    }
}

struct MakeWorkReleasePolicy: Equatable {
    struct Admission: Equatable {
        let isAdmitted: Bool
        let disabledReason: String?
        let installedBuild: Int?

        static func admitted(installedBuild: Int) -> Self {
            Self(isAdmitted: true, disabledReason: nil, installedBuild: installedBuild)
        }

        static func rejected(_ reason: String) -> Self {
            Self(isAdmitted: false, disabledReason: reason, installedBuild: nil)
        }
    }

    static let production = productionPolicy(for: .current)

    static func productionPolicy(for identity: MCPFilesystemIdentity) -> Self {
        Self(
            feedURLString: identity.updateFeedURL,
            // The legacy CE feed is frozen and has no alpha sibling.
            alphaFeedURLString: identity.product == .minibrainAgent
                ? "https://raw.githubusercontent.com/make-work/agent-updates/minibrain-agent/alpha/appcast.xml" : nil,
            publicEd25519: "yA5f285WxOqZNz9yHjx6tw0sSjO4jr9gXPVgqOsN6+U=",
            releaseDownloadPrefix: "https://github.com/make-work/agent/releases/download/",
            releaseAssetFilename: "MakeWork-signed.zip"
        )
    }

    let feedURLString: String
    let alphaFeedURLString: String?
    let publicEd25519: String
    let releaseDownloadPrefix: String
    let releaseAssetFilename: String

    /// Sparkle can report nil for a malformed channel. Only a genuinely absent element is stable.
    static func releaseChannel(from item: SUAppcastItem) -> UpdateChannel? {
        let raw = item.propertiesDictionary["sparkle:channel"]
        if raw == nil, item.channel == nil { return .stable }
        guard raw as? String == UpdateChannel.alpha.rawValue,
              item.channel == UpdateChannel.alpha.rawValue else { return nil }
        return .alpha
    }

    /// The last build that shipped as RepoPrompt CE under this bundle identifier. It is the first
    /// entry in this product's update history and must never be installed over it.
    static let lastSharedIdentityBuild = 67

    static func currentAdmission(
        policy: Self = .production,
        bundle: Bundle = .main
    ) -> Admission {
        #if DEBUG
            let isDebugBuild = true
        #else
            let isDebugBuild = false
        #endif
        return policy.evaluateAdmission(
            infoDictionary: bundle.infoDictionary,
            isMakeWorkSigned: SecureKeyValueStorageFactory.isMakeWorkDeveloperIDSigned,
            isDebugBuild: isDebugBuild,
            isUnitTestProcess: AppLaunchConfiguration.isUnitTestProcess
        )
    }

    func evaluateAdmission(
        infoDictionary: [String: Any]?,
        isMakeWorkSigned: Bool,
        isDebugBuild: Bool,
        isUnitTestProcess: Bool
    ) -> Admission {
        if isDebugBuild {
            return .rejected("Updates are disabled in Debug builds.")
        }
        if isUnitTestProcess {
            return .rejected("Updates are disabled while running tests.")
        }
        guard isMakeWorkSigned else {
            return .rejected("Updates are available only for Make Work Developer ID builds.")
        }
        guard let infoDictionary,
              infoDictionary["SUFeedURL"] as? String == feedURLString,
              infoDictionary["SUPublicEDKey"] as? String == publicEd25519,
              Self.exactBool(infoDictionary["SUVerifyUpdateBeforeExtraction"]) == true,
              Self.exactBool(infoDictionary["SURequireSignedFeed"]) == true,
              Self.exactZeroInteger(infoDictionary["SUSignedFeedFailureExpirationInterval"]),
              Self.exactBool(infoDictionary["SUEnableAutomaticChecks"]) == false,
              Self.exactBool(infoDictionary["SUAutomaticallyUpdate"]) == false,
              Self.exactBool(infoDictionary["SUAllowsAutomaticUpdates"]) == false
        else {
            return .rejected("Updates are disabled because this build's Sparkle configuration does not match Make Work Release policy.")
        }
        guard let installedBuild = Self.canonicalBuildNumber(infoDictionary["CFBundleVersion"] as? String) else {
            return .rejected("Updates are disabled because this build's version number is invalid.")
        }
        return .admitted(installedBuild: installedBuild)
    }

    static func canonicalBuildNumber(_ raw: String?) -> Int? {
        guard let raw, !raw.isEmpty, raw.count <= 4 else { return nil }
        let bytes = Array(raw.utf8)
        guard bytes.count == raw.count,
              (UInt8(ascii: "1") ... UInt8(ascii: "9")).contains(bytes[0]),
              bytes.dropFirst().allSatisfy({ (UInt8(ascii: "0") ... UInt8(ascii: "9")).contains($0) })
        else {
            return nil
        }
        return Int(raw)
    }

    static func isCanonicalReleaseTag(_ tag: String) -> Bool {
        let bytes = Array(tag.utf8)
        guard (1 ... 64).contains(bytes.count), bytes.count == tag.count,
              isASCIIAlphanumeric(bytes[0]),
              bytes.dropFirst().allSatisfy({ isASCIIAlphanumeric($0) || $0 == UInt8(ascii: ".") || $0 == UInt8(ascii: "_") || $0 == UInt8(ascii: "-") }),
              !tag.contains("..")
        else {
            return false
        }
        let lower = tag.lowercased()
        guard !lower.hasSuffix("."), !lower.hasSuffix(".lock"), !lower.hasPrefix("tip-") else {
            return false
        }
        let upper = tag.uppercased()
        guard upper != "HEAD", upper != "AUTO_MERGE", upper != "BISECT_LOG", !upper.hasSuffix("_HEAD") else {
            return false
        }
        if (4 ... 64).contains(bytes.count), bytes.allSatisfy(isASCIIHex) {
            return false
        }
        return true
    }

    func isCanonicalReleaseAssetURL(_ url: URL?) -> Bool {
        guard let url,
              url.scheme == "https",
              url.host == "github.com",
              url.user == nil,
              url.password == nil,
              url.port == nil,
              url.query == nil,
              url.fragment == nil
        else {
            return false
        }
        let raw = url.absoluteString
        let suffix = "/\(releaseAssetFilename)"
        guard raw.hasPrefix(releaseDownloadPrefix), raw.hasSuffix(suffix) else { return false }
        let tagStart = raw.index(raw.startIndex, offsetBy: releaseDownloadPrefix.count)
        let tagEnd = raw.index(raw.endIndex, offsetBy: -suffix.count)
        guard tagStart < tagEnd else { return false }
        let tag = String(raw[tagStart ..< tagEnd])
        guard Self.isCanonicalReleaseTag(tag) else { return false }
        return raw == "\(releaseDownloadPrefix)\(tag)\(suffix)"
    }

    func isCanonicalReleaseAssetURLString(_ raw: String?) -> Bool {
        guard let raw,
              let url = URL(string: raw),
              url.absoluteString == raw
        else {
            return false
        }
        return isCanonicalReleaseAssetURL(url)
    }

    static func rawEnclosureURLString(from item: SUAppcastItem) -> String? {
        (item.propertiesDictionary["enclosure"] as? [String: Any])?["url"] as? String
    }

    static func explicitSparkleVersion(from item: SUAppcastItem) -> String? {
        let properties = item.propertiesDictionary
        let elementVersion = properties["sparkle:version"] as? String
        let enclosure = properties["enclosure"] as? [String: Any]
        let enclosureVersion = enclosure?["sparkle:version"] as? String
        switch (elementVersion, enclosureVersion) {
        case let (lhs?, rhs?):
            return lhs == rhs && lhs == item.versionString ? lhs : nil
        case let (version?, nil), let (nil, version?):
            return version == item.versionString ? version : nil
        case (nil, nil):
            return nil
        }
    }

    static func exactBool(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) == CFBooleanGetTypeID()
        else {
            return nil
        }
        return number.boolValue
    }

    private static func exactZeroInteger(_ value: Any?) -> Bool {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID(),
              !CFNumberIsFloatType(number)
        else {
            return false
        }
        return number.int64Value == 0
    }

    private static func isASCIIAlphanumeric(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "0") ... UInt8(ascii: "9")).contains(byte)
            || (UInt8(ascii: "A") ... UInt8(ascii: "Z")).contains(byte)
            || (UInt8(ascii: "a") ... UInt8(ascii: "z")).contains(byte)
    }

    private static func isASCIIHex(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "0") ... UInt8(ascii: "9")).contains(byte)
            || (UInt8(ascii: "A") ... UInt8(ascii: "F")).contains(byte)
            || (UInt8(ascii: "a") ... UInt8(ascii: "f")).contains(byte)
    }
}

@MainActor
final class SparkleUpdateFeedDelegate: NSObject, SPUUpdaterDelegate {
    private static let errorDomain = "dev.minibrain.agent.sparkle"

    let policy: MakeWorkReleasePolicy
    var selectedChannel: ((SPUUpdater) -> UpdateChannel)?
    var postponeInstallation: ((@escaping () -> Void) -> Bool)?
    var mayPerformUpdateCheck: ((SPUUpdater, SPUUpdateCheck) throws -> Void)?
    var didFinishLoadingAppcast: ((SPUUpdater, SUAppcast) -> Void)?
    var shouldProceedWithUpdate: ((SPUUpdater, SUAppcastItem, SPUUpdateCheck) throws -> Void)?
    var didFindValidUpdate: ((SPUUpdater, SUAppcastItem) -> Void)?
    var userDidMakeChoice: ((SPUUpdater, SPUUserUpdateChoice, SUAppcastItem, SPUUserUpdateState) -> Void)?
    var didFinishUpdateCycle: ((SPUUpdater, SPUUpdateCheck, Error?) -> Void)?

    init(policy: MakeWorkReleasePolicy = .production) {
        self.policy = policy
        super.init()
    }

    private func alphaFeedURLString(for updater: SPUUpdater) -> String? {
        selectedChannel?(updater) == .alpha ? policy.alphaFeedURLString : nil
    }

    func feedURLString(for updater: SPUUpdater) -> String? {
        alphaFeedURLString(for: updater) ?? policy.feedURLString
    }

    func allowedChannels(for updater: SPUUpdater) -> Set<String> {
        // Sparkle always includes the default channel (a promoted stable release).
        alphaFeedURLString(for: updater) == nil ? [] : [UpdateChannel.alpha.rawValue]
    }

    func updaterShouldPromptForPermissionToCheck(forUpdates updater: SPUUpdater) -> Bool {
        false
    }

    func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
        guard let mayPerformUpdateCheck else {
            throw Self.refusalError("Update check was refused because the updater is not admitted.")
        }
        try mayPerformUpdateCheck(updater, updateCheck)
    }

    func updater(_ updater: SPUUpdater, didFinishLoading appcast: SUAppcast) {
        didFinishLoadingAppcast?(updater, appcast)
    }

    func updater(
        _ updater: SPUUpdater,
        shouldProceedWithUpdate updateItem: SUAppcastItem,
        updateCheck: SPUUpdateCheck
    ) throws {
        guard let shouldProceedWithUpdate else {
            throw Self.refusalError("Update was refused because the updater is not admitted.")
        }
        try shouldProceedWithUpdate(updater, updateItem, updateCheck)
    }

    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        didFindValidUpdate?(updater, item)
    }

    func updater(
        _ updater: SPUUpdater,
        userDidMake choice: SPUUserUpdateChoice,
        forUpdate item: SUAppcastItem,
        state: SPUUserUpdateState
    ) {
        userDidMakeChoice?(updater, choice, item, state)
    }

    func updater(
        _ updater: SPUUpdater,
        shouldPostponeRelaunchForUpdate item: SUAppcastItem,
        untilInvokingBlock installHandler: @escaping () -> Void
    ) -> Bool {
        postponeInstallation?(installHandler) ?? false
    }

    func updater(
        _ updater: SPUUpdater,
        didFinishUpdateCycleFor updateCheck: SPUUpdateCheck,
        error: Error?
    ) {
        didFinishUpdateCycle?(updater, updateCheck, error)
    }

    static func refusalError(_ message: String) -> NSError {
        NSError(
            domain: errorDomain,
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: message]
        )
    }
}

#if DEBUG
    typealias SparkleUpdaterType = SPUUpdater
    typealias SparkleUserDriverProtocol = SPUUserDriver
    typealias SparkleAppcastItemType = SUAppcastItem
    typealias SparkleAppcastSigningStatusType = SPUAppcastSigningValidationStatus
    typealias SparkleUpdateCheckType = SPUUpdateCheck
    typealias SparkleUserUpdateChoiceType = SPUUserUpdateChoice
    typealias SparkleUserUpdateStateType = SPUUserUpdateState
    typealias SparkleUpdatePermissionRequestType = SPUUpdatePermissionRequest
    typealias SparkleUpdatePermissionResponseType = SUUpdatePermissionResponse
    typealias SparkleDownloadDataType = SPUDownloadData
    let debugSparkleErrorDomain = SUSparkleErrorDomain
    let debugSparkleAppcastParseErrorCode = Int(SUError.appcastParseError.rawValue)
#endif
