import Foundation
import RepoPromptACPProviders
import RepoPromptAIContracts
import XCTest

final class OpenCodeACPModelPollingOwnerTests: XCTestCase {
    private struct RefreshClient: OpenCodeACPModelDiscoveryClient {
        let result: ACPDiscoveredSessionModels?
        let failure: (any Error)?

        func discoverModels(workspacePath _: String?, modelRaw _: String?) async throws -> OpenCodeACPModelDiscoveryResult? {
            if let failure { throw failure }
            guard let result else { return nil }
            return OpenCodeACPModelDiscoveryResult(catalog: result, parameterState: nil)
        }
    }

    func testIdenticalRefreshVerifiesWarmCatalogAndShutdownStopsRefresh() async {
        let catalog = ACPDiscoveredSessionModels(
            options: [.init(rawValue: "warm", displayName: "Warm", description: nil, isPlaceholderDefault: false, isProviderDefault: false)],
            currentModelRaw: "warm"
        )
        let service = OpenCodeACPModelPollingService(
            client: RefreshClient(result: catalog, failure: nil),
            registry: .init(update: { _ in false }, snapshot: { catalog }, snapshotAfterWarm: { catalog })
        )
        let warm = await service.latestSnapshot()
        XCTAssertEqual(warm?.isLiveDiscovery, false)
        let outcome = await service.refreshNow(workspacePath: nil)
        XCTAssertEqual(outcome, .unchanged)
        let live = await service.latestSnapshot()
        XCTAssertEqual(live?.models, warm?.models)
        XCTAssertEqual(live?.isLiveDiscovery, true)
        await service.shutdown()
        let stopped = await service.refreshNow(workspacePath: nil)
        XCTAssertEqual(stopped, .skipped)
    }

    func testInjectedRegistryWarmsAndPublishesNormalizedCatalog() async {
        final class RegistryBox: @unchecked Sendable {
            private let lock = NSLock()
            private var storedSnapshot: ACPDiscoveredSessionModels?
            private var storedWarmCount = 0
            private var storedUpdateCount = 0

            var snapshot: ACPDiscoveredSessionModels? {
                lock.withLock { storedSnapshot }
            }

            var warmCount: Int {
                lock.withLock { storedWarmCount }
            }

            var updateCount: Int {
                lock.withLock { storedUpdateCount }
            }

            func update(with value: ACPDiscoveredSessionModels) -> Bool {
                lock.withLock {
                    storedUpdateCount += 1
                    storedSnapshot = value
                    return true
                }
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
        let registry = OpenCodeACPModelPollingService.Registry(
            update: { _ in box.update(with: normalized) },
            snapshot: { box.snapshot },
            snapshotAfterWarm: { box.warmAndRead() }
        )
        let service = OpenCodeACPModelPollingService(client: RefreshClient(result: input, failure: nil), registry: registry)
        let before = await service.latestSnapshot()
        XCTAssertNil(before)
        XCTAssertEqual(box.warmCount, 1)
        let result = await service.refreshNow(workspacePath: nil)
        XCTAssertEqual(result, .updated)
        let snapshot = await service.latestSnapshot()
        XCTAssertEqual(snapshot?.models, normalized)
        XCTAssertEqual(snapshot?.isLiveDiscovery, true)
        XCTAssertEqual(box.updateCount, 1)
        await service.shutdown()
    }

    private struct GatedClient: OpenCodeACPModelDiscoveryClient {
        let gate: DiscoveryGate

        func discoverModels(workspacePath _: String?, modelRaw: String?) async throws -> OpenCodeACPModelDiscoveryResult? {
            let models = await gate.discover()
            return OpenCodeACPModelDiscoveryResult(
                catalog: models,
                parameterState: modelRaw == nil ? nil : .noUsableParameters
            )
        }
    }

    private func makeGatedService(gate: DiscoveryGate, isSuspended: Bool) -> OpenCodeACPModelPollingService {
        OpenCodeACPModelPollingService(
            client: GatedClient(gate: gate),
            registry: .init(update: { _ in true }, snapshot: { DiscoveryGate.models }, snapshotAfterWarm: { nil }),
            isSuspended: isSuspended
        )
    }

    func testSubscribingWhileSuspendedStartsDiscoveryOnlyAfterResume() async {
        let gate = DiscoveryGate()
        let service = makeGatedService(gate: gate, isSuspended: true)
        let stream = await service.subscribe(workspacePath: nil)
        let outcome = await service.refreshNow(workspacePath: nil)
        XCTAssertEqual(outcome, .skipped)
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

    func testQuickResumeDuringSlowDiscoveryWaitsForTheCancelledOne() async {
        let gate = DiscoveryGate(isHeld: true)
        let service = makeGatedService(gate: gate, isSuspended: false)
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

    func testParameterSubscriberWaitsForResume() async {
        let gate = DiscoveryGate()
        let service = makeGatedService(gate: gate, isSuspended: true)
        let stream = await service.subscribeModelParameters(workspacePath: nil, modelRaw: "live")
        do {
            _ = try await service.discoverModelParametersOnce(workspacePath: nil, modelRaw: "live")
            XCTFail("A suspended poller must not probe a model")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        let startsWhileSuspended = await gate.starts
        XCTAssertEqual(startsWhileSuspended, 0)

        await service.resume()
        await expectSoon("the attached subscriber receives an outcome") {
            for await snapshot in stream where snapshot.state.isTerminal {
                return
            }
        }
        let startsAfterResume = await gate.starts
        XCTAssertEqual(startsAfterResume, 1)
        await service.shutdown()
    }

    func testSuspendEndsAWaitingParameterProbeWithCancellation() async {
        let gate = DiscoveryGate(isHeld: true)
        let service = makeGatedService(gate: gate, isSuspended: false)
        let probe = Task { try await service.discoverModelParametersOnce(workspacePath: nil, modelRaw: "live") }
        await expectSoon("the probe starts") { await gate.waitForStart() }

        let suspending = Task { await service.suspend() }
        await expectSoon("suspend cancels the probe") { await gate.waitForCancellation() }
        await gate.release()
        await expectSoon("suspend finishes") { await suspending.value }
        do {
            _ = try await probe.value
            XCTFail("The waiting probe must be cancelled")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        await service.shutdown()
    }
}
