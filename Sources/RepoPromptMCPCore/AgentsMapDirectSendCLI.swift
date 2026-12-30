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

enum ExternalSessionCreationMethod: MCP.Method {
    static let name = ExternalSessionCreation.method
    typealias Parameters = ExternalSessionCreation.Request
    typealias Result = AgentsMapDirectSend.Response
}

package enum AgentsMapDirectSendCLI {
    enum CallFailure: Error {
        case notSent
        case unsupportedMethod
        case outcomeUnknown
    }

    enum OutboundRequest {
        case agentsMap(AgentsMapDirectSend.Document)
        case externalClient(ExternalClientSend.Request)
        case creation(ExternalSessionCreation.Request)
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

    private enum ReplyShape {
        case connect
        case lookup
        case pending
        case controls
        case controlsV2
        case receipt
        case creation
    }

    private struct OperationShape {
        enum Kind {
            case connect
            case resolve
            case revoke
            case pending
            case presence
            case controls(AgentsMapDirectSend.Target)
            case controlsV2(AgentsMapDirectSend.Target)
            case setControl(AgentsMapDirectSend.Target)
            case receiptShaped(connectedReceipt: Bool = false)
            case creation(ExternalSessionCreation.Request)
        }

        let id: UUID?
        let kind: Kind
        let unknownBeforeSend: Bool
        let unknownOnUncertainOutcome: Bool

        var replyShape: ReplyShape {
            switch kind {
            case .creation: .creation
            case .connect: .connect
            case .resolve, .revoke, .presence: .lookup
            case .pending: .pending
            case .controls: .controls
            case .controlsV2: .controlsV2
            case .setControl, .receiptShaped: .receipt
            }
        }

        func accepts(_ reply: AgentsMapDirectSend.Response) -> Bool {
            switch (kind, reply) {
            case let (.creation(request), .creation(result)):
                result.matches(request)
            case let (.connect, .connect(replyID, _, _)):
                replyID == id
            case let (.resolve, .resolve(status, _, _)):
                status != .revoked
            case let (.revoke, .resolve(status, _, _)):
                status != .ready
            case (.presence, .presence), (.presence, .resolve(.error, nil, _?)):
                true
            case (.pending, .pending):
                true
            case let (.controls(expected), .controls(.controls, target, _?, nil)),
                 let (.controlsV2(expected), .controlsV2(.controls, target, _?, nil)):
                target == expected
            case let (.controls, .controls(status, nil, nil, _?)),
                 let (.controlsV2, .controlsV2(status, nil, nil, _?)):
                status.isControlFailure
            case let (.setControl(expected), .receipt(replyID, .accepted, true, false, false, nil, target, nil)):
                replyID == id && target == expected
            case let (.setControl, .receipt(replyID, status, false, false, false, nil, nil, _?)):
                replyID == id && status.isControlFailure
            case let (.receiptShaped(connectedReceipt), .receipt(replyID, status, _, _, _, _, _, _)):
                replyID == id && (status != .accepted || connectedReceipt)
            default:
                false
            }
        }
    }

    private struct OperationHeader: Decodable { let op: String }

    static func exchange(
        _ document: Data,
        externalClient: Bool,
        send: (@Sendable (OutboundRequest) async throws -> AgentsMapDirectSend.Response)? = nil
    ) async -> AgentsMapDirectSend.Response {
        let outbound: OutboundRequest
        let shape: OperationShape
        do {
            if externalClient, document.count <= AgentsMapDirectSend.maximumRequestBytes,
               let header = try? JSONDecoder().decode(OperationHeader.self, from: document), header.op == "create_session"
            {
                guard String(data: document, encoding: .utf8) != nil else { throw AgentsMapDirectSend.ValidationError.invalidRequest }
                let request = try JSONDecoder().decode(ExternalSessionCreation.Request.self, from: document)
                outbound = .creation(request)
                shape = OperationShape(id: request.key, kind: .creation(request), unknownBeforeSend: request.retry, unknownOnUncertainOutcome: true)
            } else if externalClient {
                let decoded = try ExternalClientSend.Request.decodeDocument(document)
                outbound = .externalClient(decoded)
                shape = operationShape(for: decoded.legacyIdentity)
            } else {
                let decoded = try AgentsMapDirectSend.Document.decodeDocument(document)
                outbound = .agentsMap(decoded)
                switch decoded {
                case let .request(request, token):
                    shape = operationShape(for: request, connected: token != nil)
                case let .connect(id):
                    shape = OperationShape(id: id, kind: .connect, unknownBeforeSend: false, unknownOnUncertainOutcome: true)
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
            if externalClient, op == "create_session" {
                return failure(code, id: (object["idempotency_key"] as? String).flatMap(UUID.init(uuidString:)), shape: .creation)
            }
            let replyShape: ReplyShape = if op == "resolve" || (!externalClient && (op == "revoke" || op == "presence")) {
                .lookup
            } else if !externalClient, op == "connect" {
                .connect
            } else if !externalClient, op == "controls" {
                .controls
            } else if !externalClient, op == "controls_v2" {
                .controlsV2
            } else if !externalClient, op == "pending" {
                .pending
            } else {
                .receipt
            }
            return failure(code, id: id, shape: replyShape, unknown: op == "receipt")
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
            return failure(code, id: shape.id, shape: shape.replyShape, unknown: shape.unknownBeforeSend)
        }

        let response = await executeSend(outbound: outbound, shape: shape) { request in
            switch request {
            case let .agentsMap(document):
                try await session.sendAgentsMapRequest(document)
            case let .creation(request):
                try await session.createExternalSession(request)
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
                shape: shape.replyShape,
                unknown: shape.unknownOnUncertainOutcome
            )
        } catch MCPError.methodNotFound {
            return failure(.unsupportedMethod, id: shape.id, shape: shape.replyShape, unknown: shape.unknownBeforeSend)
        } catch CallFailure.notSent {
            return failure(.transportNotSent, id: shape.id, shape: shape.replyShape, unknown: shape.unknownBeforeSend)
        } catch {
            return failure(
                .outcomeUnknown,
                id: shape.id,
                shape: shape.replyShape,
                unknown: shape.unknownOnUncertainOutcome
            )
        }
    }

    private static func operationShape(for request: AgentsMapDirectSend.Request, connected: Bool = false) -> OperationShape {
        switch request {
        case .presence:
            OperationShape(id: nil, kind: .presence, unknownBeforeSend: false, unknownOnUncertainOutcome: false)
        case let .controls(target):
            OperationShape(id: nil, kind: .controls(target), unknownBeforeSend: false, unknownOnUncertainOutcome: false)
        case let .controlsV2(target):
            OperationShape(id: nil, kind: .controlsV2(target), unknownBeforeSend: false, unknownOnUncertainOutcome: false)
        case let .setControl(id, target, _, _):
            OperationShape(id: id, kind: .setControl(target), unknownBeforeSend: false, unknownOnUncertainOutcome: true)
        case .resolve:
            OperationShape(id: nil, kind: .resolve, unknownBeforeSend: false, unknownOnUncertainOutcome: false)
        case .pending:
            OperationShape(id: nil, kind: .pending, unknownBeforeSend: false, unknownOnUncertainOutcome: false)
        case let .submit(requestID, _, _, _), let .respond(requestID, _, _, _),
             let .stop(requestID, _, _), let .create(requestID, _, _):
            OperationShape(id: requestID, kind: .receiptShaped(), unknownBeforeSend: false, unknownOnUncertainOutcome: true)
        case let .receipt(requestID, _):
            OperationShape(id: requestID, kind: .receiptShaped(connectedReceipt: connected), unknownBeforeSend: true, unknownOnUncertainOutcome: true)
        }
    }

    private static func failure(
        _ code: AgentsMapDirectSend.Reason.Code, id: UUID? = nil, shape: ReplyShape = .receipt, unknown: Bool = false
    ) -> AgentsMapDirectSend.Response {
        let reason = AgentsMapDirectSend.Reason(code, acceptanceUnknown: unknown)
        switch shape {
        case .creation:
            return .creation(.init(key: id, status: .refused, reason: reason))
        case .connect:
            return .connect(id: id, connection: nil, reason: reason)
        case .lookup:
            return .resolve(status: .error, target: nil, reason: reason)
        case .controls:
            return .controls(status: .error, target: nil, controls: nil, reason: reason)
        case .controlsV2:
            return .controlsV2(status: .error, target: nil, controls: nil, reason: reason)
        case .pending:
            return .pending(status: .error, target: nil, interaction: nil, reason: reason)
        case .receipt:
            return .receipt(
                id: id, status: .error, accepted: false, persisted: false, dispatched: false,
                transcriptItemID: nil, target: nil, reason: reason
            )
        }
    }
}
