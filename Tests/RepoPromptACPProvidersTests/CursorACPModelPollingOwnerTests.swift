import Foundation
@testable import RepoPromptACPProviders
import RepoPromptAIContracts
import XCTest

final class CursorACPModelPollingOwnerTests: XCTestCase {
    func testInjectedRegistryWarmsAndPublishesNormalizedSnapshot() async {
        final class RegistryBox: @unchecked Sendable {
            private let lock = NSLock()
            private var storedSnapshot: ACPDiscoveredSessionModels?
            private var storedWarmCount = 0

            var snapshot: ACPDiscoveredSessionModels? {
                get { lock.withLock { storedSnapshot } }
                set { lock.withLock { storedSnapshot = newValue } }
            }

            var warmCount: Int {
                lock.withLock { storedWarmCount }
            }

            func warmAndRead() -> ACPDiscoveredSessionModels? {
                lock.withLock {
                    storedWarmCount += 1
                    return storedSnapshot
                }
            }
        }
        let box = RegistryBox()
        let input = ACPDiscoveredSessionModels(
            options: [.init(rawValue: "input", displayName: "Input", description: nil, isPlaceholderDefault: false, isProviderDefault: false)],
            currentModelRaw: "input"
        )
        let normalized = ACPDiscoveredSessionModels(
            options: [.init(rawValue: "normalized", displayName: "Normalized", description: nil, isPlaceholderDefault: false, isProviderDefault: false)],
            currentModelRaw: "normalized"
        )
        let registry = CursorACPModelPollingService.Registry(
            update: { _ in box.snapshot = normalized
                return true
            },
            snapshot: { box.snapshot },
            snapshotAfterWarm: { box.warmAndRead() }
        )
        let service = CursorACPModelPollingService(client: RetryingCursorDiscoveryClient(snapshot: input), registry: registry)
        let initial = await service.latestSnapshot()
        XCTAssertNil(initial)
        XCTAssertEqual(box.warmCount, 1)
        _ = await service.refreshCatalog(workspacePath: nil) // first attempt fails
        _ = await service.refreshCatalog(workspacePath: nil)
        let result = await service.latestSnapshot()
        XCTAssertEqual(result?.models, normalized)
        XCTAssertEqual(result?.isLiveDiscovery, true)
        await service.shutdown()
    }

    func testSubscribingWhileSuspendedStartsDiscoveryOnlyAfterResume() async {
        let gate = DiscoveryGate()
        let service = CursorACPModelPollingService(
            client: GatedCursorDiscoveryClient(gate: gate),
            registry: .init(update: { _ in true }, snapshot: { DiscoveryGate.models }, snapshotAfterWarm: { nil }),
            isSuspended: true
        )
        let stream = await service.subscribe(workspacePath: nil)
        let isReady = await service.refreshNow(workspacePath: nil)
        XCTAssertFalse(isReady)
        do {
            _ = try await service.discoverOnce(workspacePath: nil)
            XCTFail("A suspended poller must not discover")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        let startsWhileSuspended = await gate.starts
        XCTAssertEqual(startsWhileSuspended, 0)

        await service.resume()
        await expectSoon("the attached subscriber receives live models") {
            for await snapshot in stream where snapshot.isLiveDiscovery {
                return
            }
        }
        let startsAfterResume = await gate.starts
        XCTAssertEqual(startsAfterResume, 1)
        await service.shutdown()
    }

    func testSuspendStopsAConnectionTestAndDropsItsLateResult() async {
        let gate = DiscoveryGate(isHeld: true)
        let service = CursorACPModelPollingService(
            client: GatedCursorDiscoveryClient(gate: gate),
            registry: .init(update: { _ in true }, snapshot: { DiscoveryGate.models }, snapshotAfterWarm: { nil })
        )
        let discovery = Task { try await service.discoverOnce(workspacePath: nil) }
        await expectSoon("the test starts") { await gate.waitForStart() }

        let suspending = Task { await service.suspend() }
        await expectSoon("suspend cancels the test") { await gate.waitForCancellation() }
        // Switched on again before the cancelled test has ended.
        await service.resume()
        await gate.release()
        await expectSoon("suspend returns") { await suspending.value }
        do {
            _ = try await discovery.value
            XCTFail("A result from before the switch-off must be dropped")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        let latest = await service.latestSnapshot()
        XCTAssertNil(latest)
        await service.shutdown()
    }

    func testQuickResumeDuringSlowDiscoveryWaitsForTheCancelledOne() async {
        let gate = DiscoveryGate(isHeld: true)
        let service = CursorACPModelPollingService(
            client: GatedCursorDiscoveryClient(gate: gate),
            registry: .init(update: { _ in true }, snapshot: { DiscoveryGate.models }, snapshotAfterWarm: { nil }),
            isSuspended: false
        )
        let stream = await service.subscribe(workspacePath: nil)
        await expectSoon("discovery starts") { await gate.waitForStart() }

        let suspending = Task { await service.suspend() }
        await expectSoon("suspend cancels the discovery") { await gate.waitForCancellation() }
        let resuming = Task { await service.resume() }
        await gate.release()
        await expectSoon("suspend and resume finish") {
            await suspending.value
            await resuming.value
        }
        await expectSoon("the subscriber receives live models") {
            for await snapshot in stream where snapshot.isLiveDiscovery {
                return
            }
        }
        let starts = await gate.starts
        let maxConcurrent = await gate.maxConcurrent
        XCTAssertEqual(starts, 2)
        XCTAssertEqual(maxConcurrent, 1)
        await service.shutdown()
    }
}

private struct GatedCursorDiscoveryClient: CursorACPModelDiscoveryClient {
    let gate: DiscoveryGate

    func discoverModels(workspacePath _: String?) async throws -> ACPDiscoveredSessionModels? {
        await gate.discover()
    }
}

private actor RetryingCursorDiscoveryClient: CursorACPModelDiscoveryClient {
    let snapshot: ACPDiscoveredSessionModels
    private var calls = 0

    init(snapshot: ACPDiscoveredSessionModels) {
        self.snapshot = snapshot
    }

    func discoverModels(workspacePath _: String?) async throws -> ACPDiscoveredSessionModels? {
        calls += 1
        if calls == 1 {
            throw NSError(domain: "CursorPollingOwnerTests", code: 1)
        }
        return snapshot
    }
}
