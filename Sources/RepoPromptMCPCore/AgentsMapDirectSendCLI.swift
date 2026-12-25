import Foundation
import MCP
import RepoPromptShared

enum AgentsMapSendMethod: MCP.Method {
    static let name = AgentsMapDirectSend.method
    typealias Parameters = AgentsMapDirectSend.Document
    typealias Result = AgentsMapDirectSend.Response
}

enum ExternalClientSendMethod: MCP.Method {
    static let name = ExternalClientSend.method
    typealias Parameters = ExternalClientSend.Request
    typealias Result = ExternalClientSend.Response
}

package enum AgentsMapDirectSendCLI {
    enum CallFailure: Error {
        case notSent
        case unsupportedMethod
        case outcomeUnknown
    }

    enum OutboundRequest: Sendable {
        case agentsMap(AgentsMapDirectSend.Document)
        case externalClient(ExternalClientSend.Request)
    }

    package static func run(validArguments: Bool, externalClient: Bool = false) async -> Int32 {
        let response: AgentsMapDirectSend.Response
        if validArguments {
            do {
                response = try await exchange(readDocument(FileHandle.standardInput), externalClient: externalClient)
            } catch {
                response = failure(.invalidRequest)
            }
        } else {
            response = failure(.invalidRequest)
        }
        do {
            var output = try JSONEncoder().encode(response)
            output.append(0x0A)
            try FileHandle.standardOutput.write(contentsOf: output)
            return 0
        } catch {
            return MCPCLIExitCode.connectionFailed.rawValue
        }
    }

    static func readDocument(_ input: FileHandle, limit: Int = AgentsMapDirectSend.maximumRequestBytes) throws -> Data {
        var document = Data()
        while document.count <= limit {
            let remaining = limit + 1 - document.count
            guard let chunk = try input.read(upToCount: remaining), !chunk.isEmpty else { break }
            document.append(chunk)
        }
        return document
    }

    private struct OperationShape {
        enum Kind {
            case resolve
            case revoke
            case receiptShaped
        }

        let id: UUID?
        let kind: Kind
        let unknownBeforeSend: Bool
        let unknownOnUncertainOutcome: Bool

        var lookupShape: Bool {
            switch kind {
            case .resolve, .revoke: true
            case .receiptShaped: false
            }
        }

        func accepts(_ reply: AgentsMapDirectSend.Response) -> Bool {
            switch (kind, reply) {
            case let (.resolve, .resolve(status, _, _)):
                status != .revoked
            case let (.revoke, .resolve(status, _, _)):
                status != .ready
            case let (.receiptShaped, .receipt(replyID, _, _, _, _, _, _, _)):
                replyID == id
            default:
                false
            }
        }
    }

    static func exchange(
        _ document: Data,
        externalClient: Bool,
        send: (@Sendable (OutboundRequest) async throws -> AgentsMapDirectSend.Response)? = nil
    ) async -> AgentsMapDirectSend.Response {
        let outbound: OutboundRequest
        let shape: OperationShape
        do {
            if externalClient {
                let decoded = try ExternalClientSend.Request.decodeDocument(document)
                outbound = .externalClient(decoded)
                shape = operationShape(for: decoded.legacyIdentity)
            } else {
                let decoded = try AgentsMapDirectSend.Document.decodeDocument(document)
                outbound = .agentsMap(decoded)
                switch decoded {
                case let .request(request, _):
                    shape = operationShape(for: request)
                case .revoke:
                    shape = OperationShape(
                        id: nil,
                        kind: .revoke,
                        unknownBeforeSend: false,
                        unknownOnUncertainOutcome: true
                    )
                }
            }
        } catch {
            let code: AgentsMapDirectSend.Reason.Code = if case AgentsMapDirectSend.ValidationError.unsupportedVersion = error {
                .unsupportedVersion
            } else {
                .invalidRequest
            }
            guard document.count <= AgentsMapDirectSend.maximumRequestBytes,
                  String(data: document, encoding: .utf8) != nil,
                  let object = (try? JSONSerialization.jsonObject(with: document)) as? [String: Any]
            else { return failure(code) }
            let id = (object["request_id"] as? String).flatMap(UUID.init(uuidString:))
            let op = object["op"] as? String
            let lookupShape = op == "resolve" || (!externalClient && op == "revoke")
            return failure(code, id: id, lookupShape: lookupShape, unknown: op == "receipt")
        }

        if let send {
            return await executeSend(outbound: outbound, shape: shape, send: send)
        }

        let session = InteractiveMCPClientSession(
            sessionToken: UUID().uuidString,
            clientName: externalClient ? ExternalClientSend.clientName : AgentsMapDirectSend.clientName
        )
        do {
            try await session.connect(fetchInitialTools: false, deadline: ContinuousClock.now.advanced(by: .seconds(5)))
        } catch {
            let code: AgentsMapDirectSend.Reason.Code = switch error {
            case InteractiveSessionError.appNotRunning, InteractiveSessionError.bootstrapSocketUnavailable:
                .appUnavailable
            case InteractiveSessionError.approvalDenied, MCPError.connectionClosed:
                .connectionDenied
            case CallFailure.unsupportedMethod:
                .unsupportedMethod
            default:
                .transportNotSent
            }
            return failure(code, id: shape.id, lookupShape: shape.lookupShape, unknown: shape.unknownBeforeSend)
        }

        let response = await executeSend(outbound: outbound, shape: shape) { request in
            switch request {
            case let .agentsMap(document):
                try await session.sendAgentsMapRequest(document)
            case let .externalClient(externalRequest):
                try await session.sendExternalClientRequest(externalRequest)
            }
        }
        await session.disconnect()
        return response
    }

    private static func executeSend(
        outbound: OutboundRequest,
        shape: OperationShape,
        send: (OutboundRequest) async throws -> AgentsMapDirectSend.Response
    ) async -> AgentsMapDirectSend.Response {
        do {
            let reply = try await send(outbound)
            if shape.accepts(reply) {
                return reply
            }
            return failure(
                .outcomeUnknown,
                id: shape.id,
                lookupShape: shape.lookupShape,
                unknown: shape.unknownOnUncertainOutcome
            )
        } catch MCPError.methodNotFound {
            return failure(.unsupportedMethod, id: shape.id, lookupShape: shape.lookupShape, unknown: shape.unknownBeforeSend)
        } catch CallFailure.notSent {
            return failure(.transportNotSent, id: shape.id, lookupShape: shape.lookupShape, unknown: shape.unknownBeforeSend)
        } catch {
            return failure(
                .outcomeUnknown,
                id: shape.id,
                lookupShape: shape.lookupShape,
                unknown: shape.unknownOnUncertainOutcome
            )
        }
    }

    private static func operationShape(for request: AgentsMapDirectSend.Request) -> OperationShape {
        switch request {
        case .resolve:
            OperationShape(id: nil, kind: .resolve, unknownBeforeSend: false, unknownOnUncertainOutcome: false)
        case let .submit(requestID, _, _):
            OperationShape(id: requestID, kind: .receiptShaped, unknownBeforeSend: false, unknownOnUncertainOutcome: true)
        case let .receipt(requestID, _):
            OperationShape(id: requestID, kind: .receiptShaped, unknownBeforeSend: true, unknownOnUncertainOutcome: true)
        }
    }

    private static func failure(
        _ code: AgentsMapDirectSend.Reason.Code, id: UUID? = nil, lookupShape: Bool = false, unknown: Bool = false
    ) -> AgentsMapDirectSend.Response {
        let reason = AgentsMapDirectSend.Reason(code, acceptanceUnknown: unknown)
        if lookupShape {
            return .resolve(status: .error, target: nil, reason: reason)
        }
        return .receipt(
            id: id, status: .error, accepted: false, persisted: false, dispatched: false,
            transcriptItemID: nil, target: nil, reason: reason
        )
    }
}
