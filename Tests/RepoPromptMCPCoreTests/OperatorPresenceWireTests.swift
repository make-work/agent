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

    func testExtendedRequestsStayStrictAndLeaveOriginalDocumentsAlone() throws {
        typealias Request = OperatorPresence.Request
        let session = #"{"session_id":"\#(id)"}"#, all = #"{"presence_aware":true}"#
        func extended(_ front: String, _ targets: String, action: String = "announce") -> String {
            #"{"bring_to_front":\#(front),"# + String(document(targets, action: action).dropFirst())
        }
        for (json, isGlobal, front) in [
            (document(all), true, nil), (document(all, action: "announce_away"), true, nil), (extended("true", all), true, true),
            (document(session, action: "announce_away"), false, nil), (extended("false", session + #",{"window_id":1}"#), false, false)
        ] as [(String, Bool, Bool?)] {
            let request = try Request.decodeDocument(Data(json.utf8))
            XCTAssertTrue(request.isExtended, json)
            XCTAssertEqual(request.isGlobal, isGlobal, json)
            XCTAssertEqual(request.bringToFront, front, json)
            XCTAssertEqual(try Request.decodeDocument(JSONEncoder().encode(request)), request)
        }
        for action in ["here", "away", "announce"] {
            let request = try Request.decodeDocument(Data(document(session, action: action).utf8))
            XCTAssertFalse(request.isExtended)
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? [String: Any])
            XCTAssertEqual(Set(object.keys), ["version", "request_id", "action", "targets"])
            XCTAssertEqual((object["targets"] as? [[String: Any]])?.map { Set($0.keys) }, [["session_id"]])
        }
        for invalid in [
            document(#"{"presence_aware":false}"#), document(#"{"presence_aware":null}"#), document(#"{"presence_aware":1}"#),
            document(all + "," + session), document(all + "," + all), document(#"{"presence_aware":true,"window_id":1}"#),
            document(#"{"presence_aware":true,"presence_\u0061ware":true}"#), extended("null", all), extended("1", all),
            extended("false", session, action: "away"), extended("false", session, action: "here"),
            extended("true", all, action: "announce_away"), extended("false", all, action: "announce_away"),
            #"{"bring_to_\u0066ront":true,"# + String(extended("true", all).dropFirst())
        ] {
            XCTAssertThrowsError(try Request.decodeDocument(Data(invalid.utf8)), invalid)
        }
    }

    func testExtendedRepliesSummarizeWithoutNamingChats() throws {
        typealias Item = OperatorPresence.Item
        func reply(_ wakes: [String], fronted: Bool? = nil) -> OperatorPresence.Response {
            .init(requestID: UUID(), results: [.init(index: 0, state: "here", counts: .init(wakes: wakes), fronted: fronted)])
        }
        let many = Array(repeating: "requested", count: 90) + ["busy", "none"]
        for (response, wake, status) in [
            (reply(many, fronted: true), "requested", "ok"), (reply(["busy", "busy"]), "busy", "ok"), (reply(["none"]), "none", "ok"),
            (reply(["requested", "unavailable"]), "requested", "partial"), (reply(["unavailable"]), "unavailable", "partial"),
            (reply(["busy"], fronted: false), "busy", "partial")
        ] {
            XCTAssertEqual(response.results[0].wake, wake)
            XCTAssertEqual(response.status, status)
            let decoded = try JSONDecoder().decode(OperatorPresence.Response.self, from: JSONEncoder().encode(response))
            XCTAssertEqual(decoded, response)
            XCTAssertEqual(OperatorPresence.Response(requestID: decoded.requestID, results: decoded.results), response, "The CLI recomputes this")
        }
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(reply(many, fronted: true).results[0])) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["index", "state", "wake", "front", "counts"])
        XCTAssertEqual(object["counts"] as? [String: Int], ["applied": 92, "requested": 90, "busy": 1, "none": 1, "unavailable": 0])
        XCTAssertEqual(
            OperatorPresence.Response(requestID: UUID(), results: [.init(index: 0, state: "here", wake: "unavailable")]).status, "ok",
            "An original reply keeps its status"
        )
        func item(_ counts: String, wake: String = "busy", front: String = "requested") -> Data {
            Data(#"{"index":0,"state":"here","wake":"\#(wake)","front":"\#(front)","counts":\#(counts)}"#.utf8)
        }
        let one = #"{"applied":1,"requested":0,"busy":1,"none":0,"unavailable":0}"#
        XCTAssertNoThrow(try JSONDecoder().decode(Item.self, from: item(one)))
        let max = String(Int.max)
        for invalid in [
            item(one, wake: "requested"), item(one, front: "shown"), item("null"),
            item(one.replacingOccurrences(of: #""applied":1"#, with: #""applied":2"#)),
            item(one.replacingOccurrences(of: ":1,", with: ":0,")),
            item(#"{"applied":1,"requested":2,"busy":-1,"none":0,"unavailable":0}"#, wake: "requested"),
            item(#"{"applied":\#(max),"requested":\#(max),"busy":\#(max),"none":2,"unavailable":0}"#, wake: "requested")
        ] {
            XCTAssertThrowsError(try JSONDecoder().decode(Item.self, from: invalid), String(decoding: invalid, as: UTF8.self))
        }
    }

    func testEveryReplyShapeSurvivesTheDecoderTheCLIUses() throws {
        typealias Item = OperatorPresence.Item
        let id = UUID()
        func here(_ index: Int, _ wakes: [String], fronted: Bool? = nil) -> Item {
            .init(index: index, state: "here", counts: .init(wakes: wakes), fronted: fronted)
        }
        for (label, results, status) in [
            ("original successes", [.init(index: 0, state: "here", wake: "started"), .init(index: 1, state: "away", wake: "none")], "ok"),
            ("original error", [.init(index: 0, error: "not_displayed")], "error"),
            ("original mix", [.init(index: 0, state: "here", wake: "busy"), .init(index: 1, error: "minimized")], "partial"),
            ("no chat shares presence", [.init(index: 0, error: "unavailable")], "error"),
            ("extended mix", [here(0, ["requested"], fronted: true), .init(index: 1, error: "ambiguous")], "partial"),
            ("aggregate", [here(0, ["requested", "busy", "none"], fronted: true)], "ok")
        ] as [(String, [Item], String)] {
            let response = OperatorPresence.Response(requestID: id, results: results)
            XCTAssertEqual(response.status, status, label)
            do {
                let decoded = try JSONDecoder().decode(OperatorPresence.Response.self, from: JSONEncoder().encode(response))
                XCTAssertEqual(decoded, response, label)
                XCTAssertEqual(decoded, .init(requestID: id, results: decoded.results), "\(label): the CLI recomputes this")
            } catch {
                XCTFail("\(label): \(error)")
            }
        }
        let counts = #""counts":{"applied":1,"requested":0,"busy":1,"none":0,"unavailable":0}"#
        for invalid in [
            #"{"index":0,"state":"here","wake":"busy","error":"unavailable",\#(counts)}"#, #"{"index":0,"wake":"busy",\#(counts)}"#,
            #"{"index":0,"state":"here",\#(counts)}"#, #"{"index":0,"state":"here","wake":"busy","front":"requested"}"#
        ] {
            XCTAssertThrowsError(try JSONDecoder().decode(Item.self, from: Data(invalid.utf8)), invalid)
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
