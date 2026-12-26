import Foundation
@testable import RepoPromptMCPCore
import RepoPromptShared
import XCTest

final class RuntimePolicyStorageTests: XCTestCase {
    func testCLIPolicyRuntimeUsesIsolatedWritableXCTestStorage() throws {
        let locations = AppProfileLocations.current
        let root = AppProfileLocations.currentDomainRuntimeStorageDirectory
        let isSandboxed = AppProfileLocations.isSandboxedTestStorageDirectory(locations.applicationSupportRoot)
        var openedProfileLease: DebugProfileAccessLease?
        defer { openedProfileLease?.release() }

        if isSandboxed {
            XCTAssertEqual(root, locations.applicationSupportRoot)
            XCTAssertEqual(AppProfileLocations.currentDomainRuntimeWorkspaceDirectory, locations.workspaceRoot)
            if locations.identity.isolatesState,
               locations.identity.product == .minibrainAgent,
               !FileManager.default.fileExists(atPath: locations.applicationSupportRoot.path)
            {
                XCTAssertThrowsError(try RuntimePolicyAdministration.makeRuntime()) { error in
                    XCTAssertEqual(
                        error as? MinibrainProfileReceipt.Failure,
                        .missing(locations.applicationSupportRoot.path)
                    )
                }
                openedProfileLease = try MinibrainProfileAdmission.open(locations)
            }
        } else {
            XCTAssertFalse(root.resolvingSymlinksInPath().pathComponents.starts(
                with:
                locations.applicationSupportRoot.resolvingSymlinksInPath().pathComponents
            ))
        }

        let runtime = try RuntimePolicyAdministration.makeRuntime()
        XCTAssertEqual(runtime.configuration.storageDirectory, root)
        XCTAssertEqual(runtime.configuration.workspaceStorageDirectory, AppProfileLocations.currentDomainRuntimeWorkspaceDirectory)

        let probe = root.appendingPathComponent("cli-runtime-policy-\(UUID().uuidString).json")
        let policy = runtime.configuration.metadataPathPolicy
        if locations.identity.isolatesState {
            XCTAssertEqual(try XCTUnwrap(policy).roots, [root])
        }
        try policy?.validate(probe)
        defer { try? FileManager.default.removeItem(at: probe) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let bytes = Data("{}".utf8)
        try bytes.write(to: probe, options: .atomic)
        try policy?.validate(probe)
        XCTAssertEqual(try Data(contentsOf: probe), bytes)
    }

    func testRuntimeStorageResolutionPreservesProductionAndExplicitOverride() throws {
        let production = URL(fileURLWithPath: "/fixture/Library/Application Support/RepoPrompt", isDirectory: true)
        let override = URL(fileURLWithPath: "/fixture/explicit", isDirectory: true)
        let isolated = URL(fileURLWithPath: "/fixture/isolated", isDirectory: true)
        XCTAssertEqual(AppProfileLocations.domainRuntimeStorageDirectory(
            defaultDirectory: production, isUnitTestProcess: false, testDirectory: isolated, environment: [:]
        ), production)
        XCTAssertEqual(AppProfileLocations.domainRuntimeStorageDirectory(
            defaultDirectory: production, isUnitTestProcess: true, testDirectory: isolated, environment: [:]
        ), isolated)
        XCTAssertEqual(AppProfileLocations.domainRuntimeStorageDirectory(
            defaultDirectory: production, overrideDirectory: override, isUnitTestProcess: true, testDirectory: isolated, environment: [:]
        ), override)

        // Verified CI sandbox keeps its sandboxed default directory unified across stores.
        let sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("RuntimePolicySandbox-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: sandbox) }
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
        let sandboxDefault = sandbox
            .appendingPathComponent("home/Library/Application Support/RepoPrompt CE Debug", isDirectory: true)
        let sandboxEnv = [AppProfileLocations.testSandboxEnvironmentKey: sandbox.path]
        // Even without the marker file, a temporary-directory HOME stays unified.
        XCTAssertEqual(AppProfileLocations.domainRuntimeStorageDirectory(
            defaultDirectory: sandboxDefault, isUnitTestProcess: true, testDirectory: isolated, environment: [:]
        ), sandboxDefault)
        // A real-home default must stay isolated even when a sandbox env var points elsewhere.
        let userHomeDefault = URL(fileURLWithPath: "/Users/fixture/Library/Application Support/Minibrain Agent Debug", isDirectory: true)
        XCTAssertEqual(AppProfileLocations.domainRuntimeStorageDirectory(
            defaultDirectory: userHomeDefault, isUnitTestProcess: true, testDirectory: isolated, environment: sandboxEnv
        ), isolated)
        // Traversal or lookalike temp prefixes must not disable isolation.
        for nonTemp in [
            "/tmp",
            "/tmp-other/Library/Application Support/RepoPrompt",
            "/tmp/../Users/fixture/Library/Application Support/RepoPrompt",
            "/var/folders/ab/owner/C/Library/Application Support/RepoPrompt"
        ] {
            let candidate = URL(fileURLWithPath: nonTemp, isDirectory: true)
            XCTAssertEqual(AppProfileLocations.domainRuntimeStorageDirectory(
                defaultDirectory: candidate, isUnitTestProcess: true, testDirectory: isolated, environment: [:]
            ), isolated, nonTemp)
        }
        // A non-temporary sandbox root is honored only when its marker file is present.
        let nonTempSandbox = URL(fileURLWithPath: "/fixture/custom-sandbox", isDirectory: true)
        let nonTempDefault = nonTempSandbox.appendingPathComponent("home/Library/Application Support/RepoPrompt", isDirectory: true)
        XCTAssertEqual(AppProfileLocations.domainRuntimeStorageDirectory(
            defaultDirectory: nonTempDefault, isUnitTestProcess: true, testDirectory: isolated,
            environment: [AppProfileLocations.testSandboxEnvironmentKey: nonTempSandbox.path]
        ), isolated)
        try Data().write(to: sandbox.appendingPathComponent(".issue944-test-sandbox"))
        XCTAssertTrue(AppProfileLocations.isSandboxedTestStorageDirectory(sandboxDefault, environment: sandboxEnv))
    }
}
