import os
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import XCTest

final class AgentSessionMessageDeliveryTests: XCTestCase {
    @AgentSessionActor
    func testPublicationTransfersInputBeforeObservation() async {
        let delivery = AgentSessionMessageDelivery()
        let session = NSObject()
        let identity = ObjectIdentifier(session)
        var presentationDraft = "submitted input"
        var received: [String] = []

        let result = delivery.submit(
            publicationFailure: "missing input",
            publish: { presentationDraft },
            restore: { _, _ in XCTFail("Accepted input must not be restored")
                return false
            },
            record: { _, _, _ in XCTFail("Accepted input must not produce a delivery diagnostic") },
            enqueue: { message, receipt in
                delivery.retain(for: identity, onSettled: {}) {
                    received.append(message)
                    receipt.settle(.accepted)
                }
                return nil
            },
            didEnqueue: { _ in
                XCTAssertTrue(delivery.hasPending(for: identity))
                presentationDraft = "new typing"
            }
        )

        XCTAssertEqual(result, .queued)
        await delivery.drain(for: identity)
        XCTAssertEqual(received, ["submitted input"])
        XCTAssertEqual(presentationDraft, "new typing")
        XCTAssertFalse(delivery.hasPending())
    }

    @AgentSessionActor
    func testRetainedWorkDoesNotRunAsItsCaller() async {
        let delivery = AgentSessionMessageDelivery()
        let session = NSObject()
        let origin = AgentSelfMCPCallOrigin(
            endpoint: DomainAgentSessionLinkEndpointIdentity(
                windowID: 1, workspaceID: UUID(), tabID: UUID(), sessionID: UUID(),
                persistentBindingGeneration: UUID(), bindingTransitionGeneration: 1
            ),
            runID: UUID(), runAttemptID: UUID()
        )
        let seen = OSAllocatedUnfairLock<AgentSelfMCPCallOrigin?>(initialState: nil)
        let task = await AgentSelfMCPCallOrigin.currentTaskLocal.withValue(origin) {
            delivery.retain(for: ObjectIdentifier(session), onSettled: {}) {
                seen.withLock { $0 = AgentSelfMCPCallOrigin.current }
            }
        }
        await task.value
        XCTAssertNil(seen.withLock { $0 })
    }

    @AgentSessionActor
    func testUncertainDeliveryNeverRestoresDraftAndSettlesOnlyOnce() async {
        let delivery = AgentSessionMessageDelivery()
        var receipt: AgentSessionMessageDelivery.Receipt?
        var diagnostics: [String] = []

        let result = delivery.submit(
            publicationFailure: "missing input",
            publish: { "message" },
            restore: { _, _ in XCTFail("A possible write must not restore the draft")
                return false
            },
            record: { _, kind, reason in diagnostics.append("\(kind.rawValue): \(reason)") },
            enqueue: { _, admitted in
                receipt = admitted
                return nil
            },
            didEnqueue: { _ in }
        )

        XCTAssertEqual(result, .queued)
        receipt?.settle(.deliveryUncertain("connection closed"))
        receipt?.settle(.notDispatched("late callback"))
        XCTAssertEqual(diagnostics, ["deliveryUncertain: connection closed"])
    }

    @AgentSessionActor
    func testTransferRefusalRestoresFirstAndPublishesNoAcceptance() async {
        let delivery = AgentSessionMessageDelivery()
        var restored: [String] = []

        let result = delivery.submit(
            publicationFailure: "missing input",
            publish: { "original draft" },
            restore: { draft, _ in restored.append(draft)
                return true
            },
            record: { _, _, _ in XCTFail("Successful rollback must not retain a failure row") },
            enqueue: { _, _ in "writer was withdrawn" },
            didEnqueue: { _ in XCTFail("A refused message must not be published as accepted") }
        )

        XCTAssertEqual(result, .refused("writer was withdrawn"))
        XCTAssertEqual(restored, ["original draft"])
    }
}
