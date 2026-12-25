import Foundation
@testable import RepoPromptMCPCore
import RepoPromptShared
import XCTest

final class RuntimePolicyStorageTests: XCTestCase {
    func testCLIPolicyRuntimeUsesIsolatedWritableXCTestStorage() throws {
        let runtime = try RuntimePolicyAdministration.makeRuntime()
        let root = AppProfileLocations.currentDomainRuntimeStorageDirectory
        XCTAssertEqual(runtime.configuration.storageDirectory, root)
        XCTAssertEqual(runtime.configuration.workspaceStorageDirectory, AppProfileLocations.currentDomainRuntimeWorkspaceDirectory)
        XCTAssertFalse(root.resolvingSymlinksInPath().pathComponents.starts(with:
            AppProfileLocations.current.applicationSupportRoot.resolvingSymlinksInPath().pathComponents
        ))

        let probe = root.appendingPathComponent("cli-runtime-policy-\(UUID().uuidString).json")
        let policy = runtime.configuration.metadataPathPolicy
        if AppProfileLocations.current.identity.isolatesState {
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

    func testRuntimeStorageResolutionPreservesProductionAndExplicitOverride() {
        let production = URL(fileURLWithPath: "/fixture/Library/Application Support/RepoPrompt", isDirectory: true)
        let override = URL(fileURLWithPath: "/fixture/explicit", isDirectory: true)
        let isolated = URL(fileURLWithPath: "/fixture/isolated", isDirectory: true)
        XCTAssertEqual(AppProfileLocations.domainRuntimeStorageDirectory(
            defaultDirectory: production, isUnitTestProcess: false, testDirectory: isolated
        ), production)
        XCTAssertEqual(AppProfileLocations.domainRuntimeStorageDirectory(
            defaultDirectory: production, isUnitTestProcess: true, testDirectory: isolated
        ), isolated)
        XCTAssertEqual(AppProfileLocations.domainRuntimeStorageDirectory(
            defaultDirectory: production, overrideDirectory: override, isUnitTestProcess: true, testDirectory: isolated
        ), override)
    }
}
