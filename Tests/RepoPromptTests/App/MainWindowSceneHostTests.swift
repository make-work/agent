import AppKit
@testable import RepoPromptApp
import SwiftUI
import XCTest

@MainActor
final class MainWindowSceneHostTests: XCTestCase {
    private func manager() -> WindowStatesManager {
        WindowStatesManager.makeForTesting(
            windowSessionFileURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        )
    }

    private func makeWindow() -> NSWindow {
        _ = NSApplication.shared
        return NSWindow(contentRect: .zero, styleMask: [.titled, .miniaturizable], backing: .buffered, defer: true)
    }

    func testResolutionPublishesOnceAndRetainsPresentationAcrossDetach() async throws {
        let owner = manager()
        let key = UUID()
        let host = MainWindowSceneHost(sceneSample: .init(initial: key, stateInitial: key), windowStatesManager: owner)
        let window = makeWindow()
        host.attachWindow(window)
        let proxy = window.delegate
        XCTAssertEqual(owner.sceneHosts.map(\.windowID), [host.windowID])
        XCTAssertTrue(owner.allWindows.isEmpty)
        XCTAssertNil(host.state)
        host.receiveScene(.constant(key), attached: true)
        let state = try XCTUnwrap(host.presented)
        XCTAssertEqual(state.windowID, host.windowID)
        XCTAssertEqual(state.sceneID, key)
        XCTAssertTrue(window.delegate === proxy)
        host.attachWindow(nil)
        host.attachWindow(window)
        host.receiveScene(.constant(key), attached: true)
        XCTAssertTrue(host.presented === state)
        XCTAssertEqual(owner.allWindows.map(\.windowID), [host.windowID])
        owner.setTerminatingForTesting(true)
        window.delegate = nil
        host.attachWindow(nil)
        owner.unregisterWindowState(state)
        await state.tearDown()
    }

    func testCloseDuringLoadingFencesDeferredAttachWithoutComposition() {
        let owner = manager()
        owner.restoreCoordinator.beginLoading(awaitNativeRestoration: true)
        let host = MainWindowSceneHost(sceneSample: .init(initial: nil, stateInitial: nil), windowStatesManager: owner)
        let window = makeWindow()
        host.attachWindow(window)
        host.receiveScene(.constant(nil), attached: true)
        host.closeShell()
        host.attachWindow(nil)
        host.attachWindow(window)
        host.receiveScene(.constant(UUID()), attached: true)
        XCTAssertNil(host.nsWindow)
        XCTAssertNil(host.state)
        XCTAssertTrue(owner.sceneHosts.isEmpty)
        owner.restoreCoordinator.cancelForTermination()
    }
}
