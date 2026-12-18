import Foundation
@testable import RepoPromptMCPCore
import RepoPromptShared
import XCTest

final class OperatorPresenceWireTests: XCTestCase {
    private let id = "01234567-89ab-cdef-0123-456789abcdef"

    private func document(_ targets: String, action: String = "here") -> String {
        #"{"version":1,"request_id":"\#(id)","action":"\#(action)","targets":[\#(targets)]}"#
    }

    func testStrictWireBoundsAndRoundTrip() throws {
        let targets = (1 ... 64).map { #"{"window_id":\#($0)}"# }.joined(separator: ",")
        let json = document(targets, action: "announce")
        var data = Data(json.utf8)
        data.append(Data(repeating: 32, count: 16384 - data.count))
        let request = try OperatorPresence.Request.decodeDocument(data)
        XCTAssertEqual(request.targets.last?.windowID, 64)
        XCTAssertEqual(request.action, .announce)
        XCTAssertEqual(try OperatorPresence.Request.decodeDocument(JSONEncoder().encode(request)), request)
        data.append(32)
        XCTAssertThrowsError(try OperatorPresence.Request.decodeDocument(data))
        XCTAssertThrowsError(try OperatorPresence.Request.decodeDocument(Data(document(targets + #",{"window_id":65}"#).utf8)))
        let utf16 = try XCTUnwrap(json.data(using: .utf16LittleEndian))
        XCTAssertThrowsError(try OperatorPresence.Request.decodeDocument(utf16))
    }

    func testRejectsAmbiguousTargetsAndExtraPayload() throws {
        let session = #"{"session_id":"\#(id)"}"#
        let good = document(session, action: "away")
        let request = try OperatorPresence.Request.decodeDocument(Data(good.utf8))
        XCTAssertEqual(request.targets.first?.sessionID, UUID(uuidString: id))
        for targets in [
            "", "{}", #"{"window_id":0}"#, #"{"window_id":true}"#, #"{"session_id":"*"}"#,
            session + "," + session.uppercased().replacingOccurrences(of: "SESSION_ID", with: "session_id"),
            #"{"window_id":1,"session_id":null}"#, #"{"window_id":1,"window_id":2}"#,
            #"{"window_id":1,"text":"hello"}"#, #"{"window_id":1},"#
        ] {
            XCTAssertThrowsError(try OperatorPresence.Request.decodeDocument(Data(document(targets).utf8)), targets)
        }
        for invalid in [
            document(session, action: "send"), good.replacingOccurrences(of: ":1,", with: ":2,"),
            #"{"run_binding_ticket":"x","# + String(good.dropFirst()), #"{"\u0061ction":"here","# + String(good.dropFirst()),
            #"{"text":"hello","# + String(good.dropFirst()), good + good
        ] {
            XCTAssertThrowsError(try OperatorPresence.Request.decodeDocument(Data(invalid.utf8)), invalid)
        }
    }

    func testDedicatedModeAndTicketDenial() throws {
        let extras: [[String]] = [
            [], ["--backend", "app"], ["--backend", "headless"], ["--agents-map-send"], ["--launch-app"], ["--operator-presence"]
        ]
        for extra in extras {
            guard case let .operatorPresence(valid) = parseCLIMode(arguments: ["rpce-cli", "--operator-presence"] + extra) else {
                return XCTFail("Expected dedicated mode")
            }
            XCTAssertEqual(valid, extra.isEmpty || extra == ["--backend", "app"])
        }
        for value in ["", id] {
            XCTAssertThrowsError(try InteractiveMCPClientSession.interactiveBootstrapRequest(
                sessionToken: id, clientName: OperatorPresence.clientName,
                environment: [MCPBootstrapProtocol.runBindingTicketEnvironmentKey: value]
            ))
        }
        let legacy = try JSONDecoder().decode(MCPBootstrapResponse.self, from: Data(#"{"type":"accepted"}"#.utf8))
        XCTAssertNil(legacy.operatorPresenceVersion)
        XCTAssertEqual(MCPBootstrapResponse.accepted(operatorPresenceVersion: 1).operatorPresenceVersion, 1)
    }

    func testIndexedResponseAndExitCodes() throws {
        let requestID = UUID()
        let ok = OperatorPresence.Item(index: 0, state: "here", wake: "none")
        let failed = OperatorPresence.Item(index: 1, error: "minimized")
        let partial = OperatorPresence.Response(requestID: requestID, results: [ok, failed])
        XCTAssertEqual(partial.status, "partial")
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(partial)) as? [String: Any])
        let results = try XCTUnwrap(object["results"] as? [[String: Any]])
        XCTAssertEqual(results.map { $0["index"] as? Int }, [0, 1])
        XCTAssertEqual(Set(results[0].keys), ["index", "state", "wake"])
        XCTAssertEqual(Set(results[1].keys), ["index", "error"])
        XCTAssertEqual(OperatorPresenceCLI.exitCode(.init(requestID: requestID, results: [ok])), 0)
        XCTAssertEqual(OperatorPresenceCLI.exitCode(partial), 1)
        XCTAssertEqual(OperatorPresenceCLI.exitCode(.init(requestID: requestID, results: [failed])), 1)
        XCTAssertEqual(OperatorPresenceCLI.exitCode(.init(requestID: nil, error: "invalid_request")), 2)
        XCTAssertEqual(OperatorPresenceCLI.exitCode(.init(requestID: requestID, error: "unavailable")), 3)
    }
}
