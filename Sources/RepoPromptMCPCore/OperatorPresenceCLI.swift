import Foundation
import MCP
import RepoPromptShared

enum OperatorPresenceMethod: MCP.Method {
    static let name = OperatorPresence.method
    typealias Parameters = OperatorPresence.SocketParameters
    typealias Result = OperatorPresence.Response
}

package enum OperatorPresenceCLI {
    typealias Wire = OperatorPresence

    package static func run(validArguments: Bool) async -> Int32 {
        let response: Wire.Response
        do {
            guard validArguments else { throw AgentsMapDirectSend.ValidationError.invalidRequest }
            let data = try AgentsMapDirectSendCLI.readDocument(.standardInput, limit: Wire.maximumRequestBytes)
            let request = try Wire.Request.decodeDocument(data)
            response = await exchange(request, params: .init(document: String(decoding: data, as: UTF8.self)))
        } catch {
            response = .init(requestID: nil, error: "invalid_request")
        }
        do {
            var json = try JSONEncoder().encode(response)
            json.append(0x0A)
            try FileHandle.standardOutput.write(contentsOf: json)
            return exitCode(response)
        } catch {
            return 3
        }
    }

    static func exitCode(_ response: Wire.Response) -> Int32 {
        if let error = response.error { return error == "invalid_request" ? 2 : 3 }
        return response.status == "ok" ? 0 : 1
    }

    private static func exchange(_ request: Wire.Request, params: Wire.SocketParameters) async -> Wire.Response {
        let session = InteractiveMCPClientSession(sessionToken: UUID().uuidString, clientName: Wire.clientName)
        let response: Wire.Response
        do {
            try await session.connect(fetchInitialTools: false, deadline: ContinuousClock.now.advanced(by: .seconds(5)))
            let reply = try await session.sendOperatorPresence(params, request: request)
            guard reply.error == nil, reply.results.map(\.index) == Array(request.targets.indices),
                  reply == Wire.Response(requestID: request.requestID, results: reply.results)
            else { throw AgentsMapDirectSendCLI.CallFailure.outcomeUnknown }
            response = reply
        } catch {
            response = .init(requestID: request.requestID, error: "unavailable")
        }
        await session.disconnect()
        return response
    }
}
