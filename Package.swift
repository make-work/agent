// swift-tools-version: 6.2
import Foundation
import PackageDescription

let environment = ProcessInfo.processInfo.environment
let remoteNetworkingLocalPath = environment["REPOPROMPT_REMOTE_NETWORKING_PATH"]
let remoteNetworkingPackage = remoteNetworkingLocalPath == nil ? "repoprompt-remote" : "RepoPromptRemoteNetworking"
let remoteNetworking: Package.Dependency = if let remoteNetworkingLocalPath {
    .package(name: remoteNetworkingPackage, path: remoteNetworkingLocalPath)
} else {
    .package(
        url: "https://github.com/repoprompt/repoprompt-remote.git",
        revision: "d34e2f500890ede9e5447675aac176f402f50f8d"
    )
}

var packageDependencies: [Package.Dependency] = [
    .package(url: "https://github.com/apple/swift-log.git", exact: "1.6.3"),
    .package(url: "https://github.com/sindresorhus/KeyboardShortcuts.git", exact: "2.3.0"),
    .package(url: "https://github.com/gonzalezreal/swift-markdown-ui", exact: "2.4.1"),
    .package(url: "https://github.com/swiftlang/swift-markdown", exact: "0.6.0"),
    .package(url: "https://github.com/swift-server/swift-service-lifecycle.git", exact: "2.8.0"),
    .package(url: "https://github.com/apple/swift-system.git", exact: "1.6.4"),
    .package(url: "https://github.com/repoprompt/swift-sdk.git", revision: "1b8ca21c560e7678023e524d9a666220e7d7194c"),
    .package(url: "https://github.com/jamesrochabrun/SwiftAnthropic", revision: "b7d030cd7453f314c780f5492385f73d704cbd5d"),
    .package(url: "https://github.com/repoprompt/SwiftOpenAI", revision: "1211782eb337e7968124448a20d9260df1952012"),
    .package(url: "https://github.com/loopwork-ai/JSONSchema.git", exact: "1.3.0"),
    .package(url: "https://github.com/loopwork-ai/ontology.git", exact: "0.6.0"),
    remoteNetworking
]

var repoPromptAppDependencies: [Target.Dependency] = [
    "RepoPromptSettingsUI",
    "RepoPromptDesignSystem",
    "RepoPromptMCPServer",
    "RepoPromptMCPToolOutput",
    "RepoPromptClaudeProvider",
    "RepoPromptAgentProviderContracts",
    "RepoPromptHTTPProviders",
    "RepoPromptACPProviders",
    "RepoPromptCodexProvider",
    "RepoPromptAIContracts",
    "RepoPromptWorkspaceContext",
    "RepoPromptDomainRuntime",
    "RepoPromptAgentRuntime",
    "RepoPromptFoundation",
    "RepoPromptProcess",
    "RepoPromptInstrumentation",
    "RepoPromptSecureStorage",
    "RepoPromptFileSystem",
    "RepoPromptVCS",
    "RepoPromptPersistence",
    "RepoPromptSettingsCore",
    "RepoPromptProviderQuota",
    "RepoPromptRegexCore",
    "RepoPromptWorkspaceCore",
    "RepoPromptShared",
    .product(name: "RepoPromptRemoteProtocol", package: remoteNetworkingPackage),
    "RepoPromptC", "CSwiftPCRE2",
    "Sparkle",
    .product(name: "Logging", package: "swift-log"),
    .product(name: "KeyboardShortcuts", package: "KeyboardShortcuts"),
    .product(name: "MarkdownUI", package: "swift-markdown-ui"),
    .product(name: "Markdown", package: "swift-markdown"),
    .product(name: "MCP", package: "swift-sdk"),
    .product(name: "SwiftAnthropic", package: "SwiftAnthropic"),
    .product(name: "SwiftOpenAI", package: "SwiftOpenAI"),
    "UniversalCharsetDetection",
    "Cuchardet",
    .product(name: "JSONSchema", package: "JSONSchema"),
    .product(name: "Ontology", package: "ontology"),
    "RepoPromptClaudeCompatibleProvider",
    .product(name: "RepoPromptRemoteNetworking", package: remoteNetworkingPackage)
]

var repoPromptAppSwiftSettings: [SwiftSetting] = [
    .define("DEBUG", .when(configuration: .debug)),
    .enableUpcomingFeature("BareSlashRegexLiterals")
]

var repoPromptSettingsCoreSwiftSettings: [SwiftSetting] = [
    .define("DEBUG", .when(configuration: .debug))
]

var repoPromptTestDependencies: [Target.Dependency] = [
    "RepoPromptSettingsUI",
    "RepoPromptDesignSystem",
    "RepoPromptMCPServer",
    "RepoPromptMCPToolOutput",
    "RepoPromptClaudeProvider",
    "RepoPromptAgentProviderContracts",
    "RepoPromptHTTPProviders",
    "RepoPromptACPProviders",
    "RepoPromptCodexProvider",
    "RepoPromptAIContracts",
    "RepoPromptApp",
    .product(name: "RepoPromptRemoteProtocol", package: remoteNetworkingPackage),
    "RepoPromptWorkspaceContext",
    "RepoPromptWorkspaceContextTestSupport",
    "RepoPromptFoundation",
    "RepoPromptProcess",
    "RepoPromptInstrumentation",
    "RepoPromptSecureStorage",
    "RepoPromptFileSystem",
    "RepoPromptVCS",
    "RepoPromptPersistence",
    "RepoPromptSettingsCore",
    "RepoPromptProviderQuota",
    "RepoPromptDomainRuntime",
    "RepoPromptAgentRuntime",
    "RepoPromptMCPCore",
    "RepoPromptShared",
    "RepoPromptTestSupport",
    "RepoPromptTestSandboxPreflight",
    "RepoPromptWorkspaceCore",
    .product(name: "Markdown", package: "swift-markdown")
]

var repoPromptTestSwiftSettings: [SwiftSetting] = [
    .define("DEBUG", .when(configuration: .debug))
]

let swift6LanguageMode: [SwiftSetting] = [
    .swiftLanguageMode(.v6)
]

let package = Package(
    name: "RepoPromptCE",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "RepoPrompt", targets: ["RepoPrompt"]),
        .executable(name: "repoprompt-mcp", targets: ["RepoPromptMCP"]),
        .executable(name: "repoprompt-iroh-spike", targets: ["RepoPromptIrohSpikeMac"]),
        .library(name: "RepoPromptRegex", targets: ["RepoPromptRegexCore"])
    ],
    dependencies: packageDependencies,
    targets: [
        .executableTarget(
            name: "RepoPrompt",
            dependencies: ["RepoPromptApp"],
            path: "Sources/RepoPromptExecutable"
        ),
        // The app and nested provider package compile the same provider source.
        .target(
            name: "RepoPromptClaudeCompatibleProvider",
            path: "Packages/RepoPromptAgentProviders/Sources/RepoPromptClaudeCompatibleProvider",
            swiftSettings: [.define("DEBUG", .when(configuration: .debug)), .swiftLanguageMode(.v5)]
        ),
        .target(
            name: "RepoPromptClaudeProvider",
            dependencies: [
                "RepoPromptAgentProviderContracts",
                "RepoPromptAIContracts",
                "RepoPromptDomainRuntime",
                "RepoPromptFoundation",
                "RepoPromptProcess",
                "RepoPromptProviderQuota",
                "RepoPromptClaudeCompatibleProvider"
            ],
            path: "Sources/RepoPromptClaudeProvider"
        ),
        .testTarget(
            name: "RepoPromptClaudeProviderTests",
            dependencies: ["RepoPromptClaudeProvider", "RepoPromptAgentProviderContracts", "RepoPromptAIContracts", "RepoPromptDomainRuntime", "RepoPromptProcess"],
            path: "Tests/RepoPromptClaudeProviderTests"
        ),
        .target(
            name: "RepoPromptAgentProviderContracts",
            dependencies: ["RepoPromptAIContracts", "RepoPromptDomainRuntime", "RepoPromptProviderQuota"],
            path: "Sources/RepoPromptAgentProviderContracts",
            swiftSettings: swift6LanguageMode
        ),
        .testTarget(
            name: "RepoPromptAgentProviderContractsTests",
            dependencies: ["RepoPromptAgentProviderContracts", "RepoPromptAIContracts", "RepoPromptDomainRuntime"],
            path: "Tests/RepoPromptAgentProviderContractsTests",
            swiftSettings: swift6LanguageMode
        ),
        .target(
            name: "RepoPromptHTTPProviders",
            dependencies: [
                "RepoPromptAgentProviderContracts", "RepoPromptAIContracts", "RepoPromptDomainRuntime", "RepoPromptFoundation",
                .product(name: "SwiftOpenAI", package: "SwiftOpenAI"),
                .product(name: "SwiftAnthropic", package: "SwiftAnthropic")
            ],
            path: "Sources/RepoPromptHTTPProviders"
        ),
        .testTarget(
            name: "RepoPromptHTTPProvidersTests",
            dependencies: [
                "RepoPromptHTTPProviders", "RepoPromptAIContracts", "RepoPromptDomainRuntime", "RepoPromptFoundation",
                .product(name: "SwiftOpenAI", package: "SwiftOpenAI"),
                .product(name: "SwiftAnthropic", package: "SwiftAnthropic")
            ],
            path: "Tests/RepoPromptHTTPProvidersTests"
        ),
        .target(
            name: "RepoPromptCodexProvider",
            dependencies: ["CCodexZstdDecoder", "RepoPromptAIContracts", "RepoPromptDomainRuntime", "RepoPromptMCPCore", "RepoPromptProcess", "RepoPromptProviderQuota", "RepoPromptShared", "RepoPromptAgentProviderContracts", "RepoPromptFoundation"],
            path: "Sources/RepoPromptCodexProvider",
            swiftSettings: [.define("DEBUG", .when(configuration: .debug))]
        ),
        .testTarget(
            name: "RepoPromptCodexProviderTests",
            dependencies: ["RepoPromptCodexProvider", "RepoPromptAIContracts", "RepoPromptShared", "RepoPromptDomainRuntime", "RepoPromptProcess"],
            path: "Tests/RepoPromptCodexProviderTests"
        ),
        .target(
            name: "RepoPromptACPProviders",
            dependencies: ["RepoPromptAgentProviderContracts", "RepoPromptAIContracts", "RepoPromptDomainRuntime", "RepoPromptFoundation", "RepoPromptMCPCore", "RepoPromptProcess"],
            path: "Sources/RepoPromptACPProviders",
            swiftSettings: [.define("DEBUG", .when(configuration: .debug)), .enableUpcomingFeature("BareSlashRegexLiterals")]
        ),
        .testTarget(
            name: "RepoPromptACPProvidersTests",
            dependencies: ["RepoPromptACPProviders", "RepoPromptAgentProviderContracts", "RepoPromptAIContracts", "RepoPromptDomainRuntime", "RepoPromptFileSystem", "RepoPromptFoundation", "RepoPromptProcess"],
            path: "Tests/RepoPromptACPProvidersTests"
        ),
        .target(
            name: "RepoPromptAIContracts",
            dependencies: [],
            path: "Sources/RepoPromptAIContracts",
            swiftSettings: swift6LanguageMode
        ),
        .testTarget(
            name: "RepoPromptAIContractsTests",
            dependencies: ["RepoPromptAIContracts"],
            path: "Tests/RepoPromptAIContractsTests",
            swiftSettings: swift6LanguageMode
        ),
        .target(
            name: "RepoPromptProviderQuota",
            dependencies: [],
            path: "Sources/RepoPromptProviderQuota",
            swiftSettings: swift6LanguageMode
        ),
        .testTarget(
            name: "RepoPromptProviderQuotaTests",
            dependencies: ["RepoPromptProviderQuota"],
            path: "Tests/RepoPromptProviderQuotaTests",
            swiftSettings: swift6LanguageMode
        ),
        .target(
            name: "RepoPromptAgentRuntime",
            dependencies: [
                "RepoPromptACPProviders",
                "RepoPromptAgentProviderContracts",
                "RepoPromptAIContracts",
                "RepoPromptCodexProvider",
                "RepoPromptDomainRuntime",
                "RepoPromptFoundation",
                "RepoPromptInstrumentation",
                "RepoPromptPersistence",
                "RepoPromptSettingsCore",
                "RepoPromptShared",
                "RepoPromptVCS"
            ],
            path: "Sources/RepoPromptAgentRuntime",
            swiftSettings: [.define("DEBUG", .when(configuration: .debug))]
        ),
        .testTarget(
            name: "RepoPromptAgentRuntimeTests",
            dependencies: [
                "RepoPromptACPProviders",
                "RepoPromptAgentProviderContracts",
                "RepoPromptAgentRuntime",
                "RepoPromptAIContracts",
                "RepoPromptCodexProvider",
                "RepoPromptDomainRuntime",
                "RepoPromptInstrumentation",
                "RepoPromptPersistence",
                "RepoPromptSettingsCore",
                "RepoPromptShared",
                "RepoPromptVCS"
            ],
            path: "Tests/RepoPromptAgentRuntimeTests"
        ),
        .target(
            name: "RepoPromptDomainRuntime",
            dependencies: [
                "RepoPromptAIContracts",
                "RepoPromptShared",
                "RepoPromptWorkspaceCore",
                "RepoPromptC",
                .product(name: "Logging", package: "swift-log"),
                .product(name: "MCP", package: "swift-sdk")
            ],
            path: "Sources/RepoPromptDomainRuntime",
            swiftSettings: swift6LanguageMode + [
                .define("DEBUG", .when(configuration: .debug))
            ]
        ),
        .target(
            name: "RepoPromptFoundation",
            dependencies: [
                "RepoPromptWorkspaceCore"
            ],
            path: "Sources/RepoPromptFoundation",
            swiftSettings: swift6LanguageMode + [
                .define("DEBUG", .when(configuration: .debug))
            ]
        ),
        .target(
            name: "RepoPromptProcess",
            dependencies: ["RepoPromptFoundation", "RepoPromptShared"],
            path: "Sources/RepoPromptProcess",
            swiftSettings: swift6LanguageMode + [
                .define("DEBUG", .when(configuration: .debug))
            ]
        ),
        .testTarget(
            name: "RepoPromptFileSystemTests",
            dependencies: ["RepoPromptFileSystem"],
            path: "Tests/RepoPromptFileSystemTests",
            swiftSettings: [.define("DEBUG", .when(configuration: .debug))]
        ),
        .target(
            name: "Cuchardet",
            path: "Vendor/UniversalCharsetDetection/Sources/Cuchardet",
            publicHeadersPath: "include"
        ),
        .target(
            name: "UniversalCharsetDetection",
            dependencies: ["Cuchardet"],
            path: "Vendor/UniversalCharsetDetection/Sources/UniversalCharsetDetection",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "RepoPromptFileSystem",
            dependencies: ["RepoPromptFoundation", "RepoPromptDomainRuntime", "RepoPromptWorkspaceCore", "RepoPromptC", "UniversalCharsetDetection", "Cuchardet"],
            path: "Sources/RepoPromptFileSystem",
            swiftSettings: [.define("DEBUG", .when(configuration: .debug))]
        ),
        .testTarget(
            name: "RepoPromptVCSTests",
            dependencies: [
                "RepoPromptVCS",
                "RepoPromptDomainRuntime",
                "RepoPromptFileSystem",
                "RepoPromptSettingsCore",
                "RepoPromptShared",
                "RepoPromptTestSupport",
                "RepoPromptWorkspaceCore"
            ],
            path: "Tests/RepoPromptVCSTests",
            swiftSettings: [.define("DEBUG", .when(configuration: .debug))]
        ),
        .target(
            name: "RepoPromptVCS",
            dependencies: [
                "RepoPromptFoundation",
                "RepoPromptProcess",
                "RepoPromptInstrumentation",
                "RepoPromptDomainRuntime",
                "RepoPromptFileSystem",
                "RepoPromptSettingsCore",
                "RepoPromptShared",
                "RepoPromptWorkspaceCore"
            ],
            path: "Sources/RepoPromptVCS",
            swiftSettings: [.define("DEBUG", .when(configuration: .debug))]
        ),
        .testTarget(
            name: "RepoPromptPersistenceTests",
            dependencies: ["RepoPromptPersistence", "RepoPromptFoundation", "RepoPromptFileSystem", "RepoPromptVCS"],
            path: "Tests/RepoPromptPersistenceTests",
            swiftSettings: [.define("DEBUG", .when(configuration: .debug))]
        ),
        .target(
            name: "RepoPromptPersistence",
            dependencies: ["RepoPromptFileSystem", "RepoPromptVCS", "RepoPromptShared", "RepoPromptC"],
            path: "Sources/RepoPromptPersistence",
            swiftSettings: [.define("DEBUG", .when(configuration: .debug))]
        ),
        .testTarget(
            name: "RepoPromptSettingsCoreTests",
            dependencies: ["RepoPromptSettingsCore", "RepoPromptProviderQuota"],
            path: "Tests/RepoPromptSettingsCoreTests",
            swiftSettings: [.define("DEBUG", .when(configuration: .debug))]
        ),
        .target(
            name: "RepoPromptSettingsCore",
            dependencies: ["RepoPromptAIContracts", "RepoPromptFoundation", "RepoPromptDomainRuntime", "RepoPromptProviderQuota", "RepoPromptShared"],
            path: "Sources/RepoPromptSettingsCore",
            swiftSettings: repoPromptSettingsCoreSwiftSettings
        ),
        .target(
            name: "RepoPromptSecureStorage",
            path: "Sources/RepoPromptSecureStorage",
            swiftSettings: swift6LanguageMode + [
                .define("DEBUG", .when(configuration: .debug))
            ]
        ),
        .target(
            name: "RepoPromptInstrumentation",
            dependencies: ["RepoPromptFoundation", "RepoPromptShared"],
            path: "Sources/RepoPromptInstrumentation",
            swiftSettings: swift6LanguageMode + [
                .define("DEBUG", .when(configuration: .debug))
            ]
        ),
        .target(
            name: "RepoPromptWorkspaceCore",
            dependencies: [.product(name: "SystemPackage", package: "swift-system")],
            path: "Sources/RepoPromptWorkspaceCore",
            swiftSettings: swift6LanguageMode
        ),
        .target(
            name: "RepoPromptRegexCore",
            dependencies: ["CSwiftPCRE2"],
            path: "Sources/RepoPromptRegexCore",
            swiftSettings: swift6LanguageMode
        ),
        .target(
            name: "RepoPromptWorkspaceContext",
            dependencies: [
                "RepoPromptC", "RepoPromptDomainRuntime",
                "RepoPromptFileSystem", "RepoPromptFoundation", "RepoPromptInstrumentation",
                "RepoPromptPersistence", "RepoPromptRegexCore", "RepoPromptSettingsCore",
                "RepoPromptShared", "RepoPromptVCS", "RepoPromptWorkspaceCore"
            ],
            path: "Sources/RepoPromptWorkspaceContext",
            swiftSettings: [
                .define("DEBUG", .when(configuration: .debug)),
                .enableUpcomingFeature("BareSlashRegexLiterals")
            ]
        ),
        .target(
            name: "RepoPromptWorkspaceContextTestSupport",
            dependencies: [
                "RepoPromptWorkspaceContext", "RepoPromptFileSystem",
                "RepoPromptFoundation", "RepoPromptPersistence", "RepoPromptVCS"
            ],
            path: "Tests/RepoPromptWorkspaceContextTestSupport",
            swiftSettings: [.define("DEBUG", .when(configuration: .debug))]
        ),
        .testTarget(
            name: "RepoPromptWorkspaceContextTests",
            dependencies: [
                "RepoPromptWorkspaceContext", "RepoPromptWorkspaceContextTestSupport",
                "RepoPromptDomainRuntime", "RepoPromptFileSystem", "RepoPromptFoundation",
                "RepoPromptPersistence", "RepoPromptTestSupport", "RepoPromptVCS", "RepoPromptWorkspaceCore"
            ],
            path: "Tests/RepoPromptWorkspaceContextTests",
            swiftSettings: [.define("DEBUG", .when(configuration: .debug))]
        ),
        .target(
            name: "RepoPromptMCPServer",
            dependencies: [
                "RepoPromptDomainRuntime", "RepoPromptShared", "RepoPromptInstrumentation",
                .product(name: "MCP", package: "swift-sdk"),
                .product(name: "Logging", package: "swift-log")
            ],
            path: "Sources/RepoPromptMCPServer",
            swiftSettings: swift6LanguageMode + [.define("DEBUG", .when(configuration: .debug))]
        ),
        .testTarget(
            name: "RepoPromptMCPServerTests",
            dependencies: ["RepoPromptMCPServer", "RepoPromptDomainRuntime", "RepoPromptShared", "RepoPromptInstrumentation", .product(name: "MCP", package: "swift-sdk"), .product(name: "Logging", package: "swift-log")],
            path: "Tests/RepoPromptMCPServerTests",
            swiftSettings: swift6LanguageMode + [.define("DEBUG", .when(configuration: .debug))]
        ),
        .target(name: "CCodexZstdDecoder", path: "Vendor/Zstandard"),
        .target(
            name: "RepoPromptDesignSystem",
            dependencies: [
                "RepoPromptC",
                "RepoPromptInstrumentation",
                "RepoPromptSettingsCore",
                .product(name: "Markdown", package: "swift-markdown")
            ],
            path: "Sources/RepoPromptDesignSystem",
            swiftSettings: [.define("DEBUG", .when(configuration: .debug))]
        ),
        .testTarget(
            name: "RepoPromptDesignSystemTests",
            dependencies: [
                "RepoPromptDesignSystem",
                .product(name: "Markdown", package: "swift-markdown")
            ],
            path: "Tests/RepoPromptDesignSystemTests",
            swiftSettings: [.define("DEBUG", .when(configuration: .debug))]
        ),
        .target(
            name: "RepoPromptSettingsUI",
            dependencies: [
                "RepoPromptDesignSystem",
                "RepoPromptSettingsCore",
                "RepoPromptSecureStorage"
            ],
            path: "Sources/RepoPromptSettingsUI",
            swiftSettings: [.define("DEBUG", .when(configuration: .debug))]
        ),
        .testTarget(
            name: "RepoPromptSettingsUITests",
            dependencies: [
                "RepoPromptSettingsUI",
                "RepoPromptSecureStorage"
            ],
            path: "Tests/RepoPromptSettingsUITests",
            swiftSettings: [.define("DEBUG", .when(configuration: .debug))]
        ),
        .target(
            name: "RepoPromptMCPToolOutput",
            dependencies: [
                "RepoPromptACPProviders",
                "RepoPromptAIContracts",
                "RepoPromptDomainRuntime",
                "RepoPromptFileSystem",
                "RepoPromptFoundation",
                "RepoPromptSettingsCore",
                "RepoPromptShared",
                "RepoPromptWorkspaceContext",
                .product(name: "MCP", package: "swift-sdk")
            ],
            path: "Sources/RepoPromptMCPToolOutput",
            swiftSettings: swift6LanguageMode + [.define("DEBUG", .when(configuration: .debug))]
        ),
        .testTarget(
            name: "RepoPromptMCPToolOutputTests",
            dependencies: [
                "RepoPromptMCPToolOutput",
                "RepoPromptDomainRuntime",
                "RepoPromptFileSystem",
                "RepoPromptFoundation",
                "RepoPromptWorkspaceContext",
                .product(name: "MCP", package: "swift-sdk")
            ],
            path: "Tests/RepoPromptMCPToolOutputTests",
            swiftSettings: swift6LanguageMode + [.define("DEBUG", .when(configuration: .debug))]
        ),
        .target(
            name: "RepoPromptApp",
            dependencies: repoPromptAppDependencies,
            path: "Sources/RepoPrompt",
            swiftSettings: repoPromptAppSwiftSettings
        ),
        .executableTarget(
            name: "RepoPromptMCP",
            dependencies: ["RepoPromptMCPCore", "RepoPromptShared", "RepoPromptDomainRuntime", .product(name: "Logging", package: "swift-log"), .product(name: "MCP", package: "swift-sdk"), .product(name: "ServiceLifecycle", package: "swift-service-lifecycle"), .product(name: "SystemPackage", package: "swift-system")],
            path: "Sources/RepoPromptMCP",
            swiftSettings: [.define("DEBUG", .when(configuration: .debug))]
        ),
        .executableTarget(
            name: "RepoPromptIrohSpikeMac",
            dependencies: [
                .product(name: "RepoPromptRemoteNetworking", package: remoteNetworkingPackage)
            ],
            path: "Spikes/IrohTransportSpikeMac"
        ),
        .target(
            name: "RepoPromptMCPCore",
            dependencies: ["RepoPromptShared", "RepoPromptDomainRuntime", "RepoPromptProcess", "RepoPromptVCS", "RepoPromptC", .product(name: "Logging", package: "swift-log"), .product(name: "MCP", package: "swift-sdk"), .product(name: "ServiceLifecycle", package: "swift-service-lifecycle"), .product(name: "SystemPackage", package: "swift-system")],
            path: "Sources/RepoPromptMCPCore",
            swiftSettings: [.define("DEBUG", .when(configuration: .debug))]
        ),
        .target(
            name: "RepoPromptShared",
            dependencies: [.product(name: "RepoPromptRemoteProtocol", package: remoteNetworkingPackage)],
            path: "Sources/RepoPromptShared",
            swiftSettings: swift6LanguageMode + [
                .define("DEBUG", .when(configuration: .debug))
            ]
        ),
        .target(name: "CSwiftPCRE2", path: "Sources/CSwiftPCRE2", exclude: ["deps/sljit/sljit_src/sljitNativeARM_64.c", "deps/sljit/sljit_src/sljitSerialize.c", "deps/sljit/sljit_src/sljitUtils.c", "deps/sljit/sljit_src/sljitNativeX86_common.c", "deps/sljit/sljit_src/sljitNativeX86_64.c", "deps/sljit/sljit_src/sljitNativeX86_32.c", "deps/sljit/sljit_src/allocator_src/sljitWXExecAllocatorPosix.c", "deps/sljit/sljit_src/allocator_src/sljitProtExecAllocatorPosix.c", "deps/sljit/sljit_src/allocator_src/sljitExecAllocatorPosix.c", "deps/sljit/sljit_src/allocator_src/sljitExecAllocatorCore.c", "deps/sljit/sljit_src/allocator_src/sljitExecAllocatorApple.c"], publicHeadersPath: "include", cSettings: [.headerSearchPath("include"), .headerSearchPath("src"), .define("PCRE2_CODE_UNIT_WIDTH", to: "8"), .define("HAVE_CONFIG_H")]),
        .target(name: "RepoPromptC", path: "Sources/RepoPromptC", publicHeadersPath: "include", cSettings: [.headerSearchPath("include")], linkerSettings: [.linkedLibrary("sqlite3"), .linkedLibrary("icucore")]),
        .binaryTarget(name: "Sparkle", path: "Vendor/Sparkle/Sparkle.xcframework"),
        .testTarget(
            name: "RepoPromptDomainRuntimeTests",
            dependencies: [
                "RepoPromptAIContracts",
                "RepoPromptDomainRuntime",
                .product(name: "MCP", package: "swift-sdk")
            ],
            path: "Tests/RepoPromptDomainRuntimeTests",
            swiftSettings: swift6LanguageMode
        ),
        .testTarget(
            name: "RepoPromptMCPCoreTests",
            dependencies: [
                "RepoPromptTestSandboxPreflight",
                "RepoPromptMCPCore",
                "RepoPromptDomainRuntime",
                "RepoPromptShared",
                "RepoPromptTestSupport",
                "RepoPromptVCS",
                .product(name: "MCP", package: "swift-sdk")
            ],
            path: "Tests/RepoPromptMCPCoreTests"
        ),
        .target(
            name: "RepoPromptTestSandboxPreflight",
            path: "Tests/RepoPromptTestSandboxPreflight",
            publicHeadersPath: "include",
            linkerSettings: [.linkedFramework("Foundation")]
        ),
        // Test-only helpers shared across test targets. Production targets must never depend on it.
        .target(
            name: "RepoPromptTestSupport",
            path: "Tests/RepoPromptTestSupport"
        ),
        .testTarget(
            name: "RepoPromptFoundationTests",
            dependencies: ["RepoPromptFoundation"],
            path: "Tests/RepoPromptFoundationTests",
            swiftSettings: swift6LanguageMode + [
                .define("DEBUG", .when(configuration: .debug))
            ]
        ),
        .testTarget(
            name: "RepoPromptProcessTests",
            dependencies: ["RepoPromptProcess"],
            path: "Tests/RepoPromptProcessTests",
            swiftSettings: swift6LanguageMode + [
                .define("DEBUG", .when(configuration: .debug))
            ]
        ),
        .testTarget(
            name: "RepoPromptSecureStorageTests",
            dependencies: ["RepoPromptSecureStorage", "RepoPromptTestSupport"],
            path: "Tests/RepoPromptSecureStorageTests",
            swiftSettings: swift6LanguageMode + [
                .define("DEBUG", .when(configuration: .debug))
            ]
        ),
        .testTarget(
            name: "RepoPromptInstrumentationTests",
            dependencies: ["RepoPromptInstrumentation", "RepoPromptTestSupport"],
            path: "Tests/RepoPromptInstrumentationTests",
            swiftSettings: swift6LanguageMode + [
                .define("DEBUG", .when(configuration: .debug))
            ]
        ),
        .testTarget(
            name: "RepoPromptWorkspaceCoreTests",
            dependencies: ["RepoPromptWorkspaceCore"],
            path: "Tests/RepoPromptWorkspaceCoreTests",
            swiftSettings: swift6LanguageMode
        ),
        .testTarget(
            name: "RepoPromptRemoteProtocolTests",
            dependencies: [.product(name: "RepoPromptRemoteProtocol", package: remoteNetworkingPackage)],
            path: "Tests/RepoPromptRemoteProtocolTests",
            resources: [.process("Fixtures")]
        ),
        .testTarget(
            name: "RepoPromptRegexCoreTests",
            dependencies: ["RepoPromptRegexCore"],
            path: "Tests/RepoPromptRegexCoreTests",
            swiftSettings: swift6LanguageMode
        ),
        .testTarget(
            name: "RepoPromptRegexPublicAPITests",
            dependencies: ["RepoPromptRegexCore"],
            path: "Tests/RepoPromptRegexPublicAPITests",
            swiftSettings: swift6LanguageMode
        ),
        .testTarget(
            name: "RepoPromptTests",
            dependencies: repoPromptTestDependencies,
            path: "Tests/RepoPromptTests",
            resources: [
                .copy("Fixtures/CodexNativeDeveloperNote.txt")
            ],
            swiftSettings: repoPromptTestSwiftSettings
        )
    ],
    swiftLanguageModes: [.v5]
)
