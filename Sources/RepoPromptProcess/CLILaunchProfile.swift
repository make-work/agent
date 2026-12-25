import Foundation

package struct CLILaunchProfile: Equatable {
    package let commandName: String
    package let preferredBasenames: [String]
    package let supplementalSearchPaths: [String]

    /// The installed executable's absolute path, or `nil`. Only checks directories; never starts a process.
    package func installedCommand(environment: [String: String], additionalPaths: [String]? = nil) -> String? {
        let resolved = CommandPathResolver.resolve(
            commandName,
            environment: environment,
            additionalPaths: additionalPaths ?? supplementalSearchPaths,
            preferredBasenames: preferredBasenames,
            shellLookupMode: .disabled
        )
        // `resolve` echoes the bare command back when the search misses.
        guard resolved.hasPrefix("/"), CommandPathResolver.launchability(of: resolved) == .launchable else { return nil }
        return resolved
    }
}

package enum CLILaunchProfiles {
    package static let claudeCodeProviderSpecificPaths: [String] = [
        "~/.claude/local"
    ]

    package static let openCodeProviderSpecificPaths: [String] = [
        "~/.opencode/bin"
    ]
    package static let cursorProviderSpecificPaths: [String] = []
    /// Official Devin installer location.
    package static let devinProviderSpecificPaths: [String] = [
        "~/.local/bin"
    ]

    /// Official Grok Build installer location (`GROK_BIN_DIR` overrides it, but a custom
    /// value is honored through PATH or an explicitly configured absolute command only).
    package static let grokBuildProviderSpecificPaths: [String] = [
        "~/.grok/bin"
    ]

    /// Preserve the committed Codex hint order exactly: shell/package-manager
    /// fallbacks first, then Codex.app resources. System bins are intentionally not
    /// added as supplemental hints because the resolver already searches the built
    /// child PATH, which comes from the user's shell/inherited environment.
    package static let codexSupplementalSearchPaths: [String] = orderedUnique(
        CLINativePathDefaults.homebrewBins +
            CLINativePathDefaults.nodePackageManagerBins +
            [
                "~/.bun/bin"
            ] +
            CLINativePathDefaults.versionManagerShimBins +
            [
                "~/.cargo/bin",
                "~/.local/bin",
                "~/bin",
                "~/go/bin",
                "/Applications/Codex.app/Contents/Resources"
            ]
    )

    package static let claudeCode = CLILaunchProfile(
        commandName: "claude",
        preferredBasenames: ["claude"],
        supplementalSearchPaths: nativeDefaultsSupplemented(with: claudeCodeProviderSpecificPaths)
    )

    package static let codex = CLILaunchProfile(
        commandName: "codex",
        preferredBasenames: ["codex"],
        supplementalSearchPaths: codexSupplementalSearchPaths
    )

    package static let openCode = CLILaunchProfile(
        commandName: "opencode",
        preferredBasenames: ["opencode"],
        supplementalSearchPaths: providerSpecificPathsSupplementedWithNativeDefaults(openCodeProviderSpecificPaths)
    )

    package static let cursor = CLILaunchProfile(
        commandName: "cursor-agent",
        preferredBasenames: ["cursor-agent"],
        supplementalSearchPaths: nativeDefaultsSupplemented(with: cursorProviderSpecificPaths)
    )

    package static let devin = CLILaunchProfile(
        commandName: "devin",
        preferredBasenames: ["devin"],
        supplementalSearchPaths: providerSpecificPathsSupplementedWithNativeDefaults(devinProviderSpecificPaths)
    )

    package static let grokBuild = CLILaunchProfile(
        commandName: "grok",
        preferredBasenames: ["grok"],
        supplementalSearchPaths: providerSpecificPathsSupplementedWithNativeDefaults(grokBuildProviderSpecificPaths)
    )

    package static func nativeDefaultsSupplemented(with providerSpecificPaths: [String]) -> [String] {
        orderedUnique(CLINativePathDefaults.defaultAdditionalPaths + providerSpecificPaths)
    }

    package static func providerSpecificPathsSupplementedWithNativeDefaults(_ providerSpecificPaths: [String]) -> [String] {
        orderedUnique(providerSpecificPaths + CLINativePathDefaults.defaultAdditionalPaths)
    }

    private static func orderedUnique(_ paths: [String]) -> [String] {
        var ordered: [String] = []
        var seen = Set<String>()
        for path in paths where seen.insert(path).inserted {
            ordered.append(path)
        }
        return ordered
    }
}
