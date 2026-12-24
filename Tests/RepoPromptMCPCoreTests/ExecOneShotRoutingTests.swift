import MCP
@testable import RepoPromptMCPCore
import XCTest

#if DEBUG
    final class ExecOneShotRoutingTests: XCTestCase {
        func testContextIDRoutesSingleShotTargetCallToSelectedContext() async throws {
            let fixture = try await makeFixture()
            addTeardownBlock { await fixture.cleanup() }

            let contextID = "C72119FC-64CD-42E4-B14A-0E6A28DD4DC1"
            var options = ExecOptions()
            options.contextID = contextID
            options.oneShot = .call(toolName: "workspace_context", jsonPayload: nil)

            try await run(options, fixture)

            let calls = await fixture.recorder.recordedCalls()
            XCTAssertEqual(calls.map(\.name), ["bind_context", "workspace_context"])
            XCTAssertEqual(calls[0].arguments?["context_id"], .string(contextID))
            XCTAssertEqual(calls[0].arguments?["_rawJSON"], .bool(true))
            XCTAssertEqual(calls[1].arguments?["context_id"], .string(contextID))
        }

        func testTabSelectorResolvesAndBindsBeforeSingleShotTargetCall() async throws {
            let fixture = try await makeFixture()
            addTeardownBlock { await fixture.cleanup() }

            var options = ExecOptions()
            options.tabID = "Review Tab"
            options.oneShot = .call(toolName: "workspace_context", jsonPayload: nil)

            try await run(options, fixture)

            let calls = await fixture.recorder.recordedCalls()
            XCTAssertEqual(calls.map(\.name), ["bind_context", "bind_context", "workspace_context"])
            XCTAssertEqual(calls[0].arguments?["op"], .string("list"))
            XCTAssertEqual(calls[0].arguments?["_rawJSON"], .bool(true))
            XCTAssertEqual(calls[1].arguments?["context_id"], .string(fixture.namedTabContextID))
            XCTAssertEqual(calls[1].arguments?["_rawJSON"], .bool(true))
            XCTAssertEqual(calls[2].arguments?["context_id"], .string(fixture.namedTabContextID))
        }

        func testContextIDTakesPrecedenceWithoutAttemptingTabResolution() async throws {
            let fixture = try await makeFixture()
            addTeardownBlock { await fixture.cleanup() }

            let contextID = "8FC92199-2D4B-4324-9790-98155550F0BF"
            var options = ExecOptions()
            options.contextID = contextID
            options.tabID = "Review Tab"
            options.oneShot = .call(toolName: "workspace_context", jsonPayload: nil)

            try await run(options, fixture)

            let calls = await fixture.recorder.recordedCalls()
            XCTAssertEqual(calls.map(\.name), ["bind_context", "workspace_context"])
            XCTAssertEqual(calls[0].arguments?["op"], .string("bind"))
            XCTAssertEqual(calls[0].arguments?["context_id"], .string(contextID))
            XCTAssertEqual(calls[0].arguments?["_rawJSON"], .bool(true))
            XCTAssertEqual(calls[1].arguments?["context_id"], .string(contextID))
        }

        func testWindowOnlySingleShotInjectsHiddenWindowWithoutBinding() async throws {
            let fixture = try await makeFixture()
            addTeardownBlock { await fixture.cleanup() }

            var options = ExecOptions()
            options.windowID = 7
            options.oneShot = .call(toolName: "workspace_context", jsonPayload: nil)

            try await run(options, fixture)

            let calls = await fixture.recorder.recordedCalls()
            XCTAssertEqual(calls.count, 1)
            XCTAssertEqual(calls.first?.name, "workspace_context")
            XCTAssertEqual(calls.first?.arguments?["_windowID"], .int(7))
            XCTAssertNil(calls.first?.arguments?["context_id"])
        }

        func testAuthorityRefusalDoesNotSelectOrExportTheRequestedContext() async throws {
            let fixture = try await makeFixture(refuseBinding: true)
            addTeardownBlock { await fixture.cleanup() }
            var options = ExecOptions()
            options.contextID = fixture.namedTabContextID
            options.windowID = 7
            options.oneShot = .call(toolName: "workspace_context", jsonPayload: nil)
            do {
                try await run(options, fixture)
                XCTFail("A retained binding is not a successful bind")
            } catch let InteractiveSessionError.handshakeFailed(reason) {
                XCTAssertEqual(reason, "Workspace file authority unavailable")
            }
            let selected = await fixture.session.selectedContextID
            XCTAssertNil(selected)
            let calls = await fixture.recorder.recordedCalls()
            XCTAssertEqual(calls.map(\.name), ["bind_context"], "A refused bind must not run the call elsewhere")
        }

        func testFailedToolResultFailsTheInvocationAfterOneCall() async throws {
            let fixture = try await makeFixture(failTool: true)
            addTeardownBlock { await fixture.cleanup() }
            var options = ExecOptions()
            options.oneShot = .call(toolName: "workspace_context", jsonPayload: nil)
            do {
                try await run(options, fixture)
                XCTFail("A failed tool result must fail the invocation")
            } catch ExecError.commandFailed {}
            let calls = await fixture.recorder.recordedCalls()
            XCTAssertEqual(calls.map(\.name), ["workspace_context"])
        }

        private func run(_ options: ExecOptions, _ fixture: ExecOneShotRoutingFixture) async throws {
            try await ExecMCPService(options: options).test_runConnectedSession(fixture.session) { _ in }
        }

        private func makeFixture(refuseBinding: Bool = false, failTool: Bool = false) async throws -> ExecOneShotRoutingFixture {
            let transports = await InMemoryTransport.createConnectedPair()
            let recorder = ExecOneShotToolCallRecorder()
            let namedTabContextID = "EC558D4B-0292-4935-AD42-CEFC6121A31A"
            let server = Server(
                name: "CLI single-shot routing test server",
                version: "1.0",
                capabilities: .init(tools: .init())
            )
            await server.withMethodHandler(CallTool.self) { params in
                await recorder.record(params)
                let text = if params.name == "bind_context",
                              params.arguments?["_rawJSON"] != .bool(true)
                {
                    """
                    ## Context Binding

                    Bound to the requested context.
                    """
                } else if params.name == "bind_context", params.arguments?["op"] == .string("list") {
                    """
                    {"windows":[{"window_id":7,"workspace":null,"tabs":[{"context_id":"\(namedTabContextID)","name":"Review Tab"}]}],"binding":{"binding_kind":"unbound","window_id":null,"context_id":null,"workspace_name":null}}
                    """
                } else if params.name == "bind_context", refuseBinding {
                    """
                    {"binding":{"binding_kind":"unbound"},"changed":false,"error":"Workspace file authority unavailable","error_code":"workspace_authority_unavailable"}
                    """
                } else if params.name == "bind_context",
                          case let .string(contextID)? = params.arguments?["context_id"]
                {
                    """
                    {"binding":{"binding_kind":"tab","window_id":7,"context_id":"\(contextID)","workspace_name":"Test Workspace"}}
                    """
                } else {
                    "ok"
                }
                return .init(
                    content: [.text(text: text, annotations: nil, _meta: nil)],
                    isError: failTool && params.name != "bind_context"
                )
            }
            try await server.start(transport: transports.server)

            let requestSendBarrier = MCPRequestSendBarrier()
            let clientTransport = OrderedMCPTransport(
                underlying: transports.client,
                requestSendBarrier: requestSendBarrier,
                logger: transports.client.logger
            )
            let client = Client(name: "CLI single-shot routing test client", version: "1.0")
            _ = try await client.connect(transport: clientTransport)
            let session = InteractiveMCPClientSession(
                connectedClientForTesting: client,
                requestSendBarrier: requestSendBarrier
            )
            return ExecOneShotRoutingFixture(
                client: client,
                server: server,
                session: session,
                recorder: recorder,
                namedTabContextID: namedTabContextID
            )
        }
    }

    private struct ExecOneShotRecordedToolCall {
        let name: String
        let arguments: [String: Value]?
    }

    private actor ExecOneShotToolCallRecorder {
        private var calls: [ExecOneShotRecordedToolCall] = []

        func record(_ params: CallTool.Parameters) {
            calls.append(.init(name: params.name, arguments: params.arguments))
        }

        func recordedCalls() -> [ExecOneShotRecordedToolCall] {
            calls
        }
    }

    private struct ExecOneShotRoutingFixture {
        let client: Client
        let server: Server
        let session: InteractiveMCPClientSession
        let recorder: ExecOneShotToolCallRecorder
        let namedTabContextID: String

        func cleanup() async {
            await client.disconnect()
            await server.stop()
        }
    }
#endif
