import Foundation
import MCP
@testable import RepoPromptMCPCore
import RepoPromptShared
import XCTest

enum AgentsMapControlV2Fixtures {
    static let controlsRequest = #"{"version":2,"op":"controls_v2","bearer_token":"fixture","target":{"window_id":1,"workspace_id":"00000000-0000-4000-8000-000000000001","tab_id":"00000000-0000-4000-8000-000000000002","session_id":"00000000-0000-4000-8000-000000000003","app_epoch":"00000000-0000-4000-8000-000000000004","persistent_binding_generation":"00000000-0000-4000-8000-000000000005","binding_transition_generation":"1"}}"#
    static let controlsResponse = #"{"version":2,"status":"controls","target":{"window_id":1,"workspace_id":"00000000-0000-4000-8000-000000000001","tab_id":"00000000-0000-4000-8000-000000000002","session_id":"00000000-0000-4000-8000-000000000003","app_epoch":"00000000-0000-4000-8000-000000000004","persistent_binding_generation":"00000000-0000-4000-8000-000000000005","binding_transition_generation":"1"},"controls":{"revision":"v2.r1","model_id":"codexExec:alpha-low","model_ids":[],"can_set_model":false,"computer_use_enabled":false,"can_set_computer_use":false,"turn_id":"00000000-0000-4000-8000-000000000006","can_set_next_model":true,"next_model_ids":["codexExec:alpha-low","codexExec:alpha-high"],"model_change_confirmation":"required"}}"#
    static let setNextModelRequest = #"{"version":2,"op":"set_next_model","request_id":"00000000-0000-4000-8000-000000000007","bearer_token":"fixture","target":{"window_id":1,"workspace_id":"00000000-0000-4000-8000-000000000001","tab_id":"00000000-0000-4000-8000-000000000002","session_id":"00000000-0000-4000-8000-000000000003","app_epoch":"00000000-0000-4000-8000-000000000004","persistent_binding_generation":"00000000-0000-4000-8000-000000000005","binding_transition_generation":"1"},"expected_revision":"v2.r1","turn_id":"00000000-0000-4000-8000-000000000006","model_id":"codexExec:alpha-high"}"#
    static let acceptedReceipt = #"{"version":1,"status":"accepted","request_id":"00000000-0000-4000-8000-000000000007","accepted":true,"persisted":false,"dispatched":false,"transcript_item_id":null,"target":{"window_id":1,"workspace_id":"00000000-0000-4000-8000-000000000001","tab_id":"00000000-0000-4000-8000-000000000002","session_id":"00000000-0000-4000-8000-000000000003","app_epoch":"00000000-0000-4000-8000-000000000004","persistent_binding_generation":"00000000-0000-4000-8000-000000000005","binding_transition_generation":"1"},"reason":null}"#
    static let legacyUnsupportedVersion = #"{"version":1,"status":"error","request_id":null,"accepted":false,"persisted":false,"dispatched":false,"transcript_item_id":null,"target":null,"reason":{"code":"unsupported_version","acceptance_unknown":false}}"#

    static let idleControlsResponse = #"{"version":2,"status":"controls","target":{"window_id":1,"workspace_id":"00000000-0000-4000-8000-000000000001","tab_id":"00000000-0000-4000-8000-000000000002","session_id":"00000000-0000-4000-8000-000000000003","app_epoch":"00000000-0000-4000-8000-000000000004","persistent_binding_generation":"00000000-0000-4000-8000-000000000005","binding_transition_generation":"1"},"controls":{"revision":"v2.r3","model_id":"codexExec:alpha-low","model_ids":["codexExec:alpha-low","codexExec:alpha-high"],"can_set_model":true,"computer_use_enabled":false,"can_set_computer_use":true,"can_set_next_model":false,"next_model_ids":[],"model_change_confirmation":"routine_allowed"}}"#
    static let setModelRequest = #"{"version":1,"op":"set_model","request_id":"00000000-0000-4000-8000-000000000008","bearer_token":"fixture","target":{"window_id":1,"workspace_id":"00000000-0000-4000-8000-000000000001","tab_id":"00000000-0000-4000-8000-000000000002","session_id":"00000000-0000-4000-8000-000000000003","app_epoch":"00000000-0000-4000-8000-000000000004","persistent_binding_generation":"00000000-0000-4000-8000-000000000005","binding_transition_generation":"1"},"expected_revision":"v2.r3","model_id":"codexExec:alpha-high"}"#
    static let setModelReceipt = #"{"version":1,"status":"accepted","request_id":"00000000-0000-4000-8000-000000000008","accepted":true,"persisted":false,"dispatched":false,"transcript_item_id":null,"target":{"window_id":1,"workspace_id":"00000000-0000-4000-8000-000000000001","tab_id":"00000000-0000-4000-8000-000000000002","session_id":"00000000-0000-4000-8000-000000000003","app_epoch":"00000000-0000-4000-8000-000000000004","persistent_binding_generation":"00000000-0000-4000-8000-000000000005","binding_transition_generation":"1"},"reason":null}"#
    static let setComputerUseRequest = #"{"version":1,"op":"set_computer_use","request_id":"00000000-0000-4000-8000-000000000009","bearer_token":"fixture","target":{"window_id":1,"workspace_id":"00000000-0000-4000-8000-000000000001","tab_id":"00000000-0000-4000-8000-000000000002","session_id":"00000000-0000-4000-8000-000000000003","app_epoch":"00000000-0000-4000-8000-000000000004","persistent_binding_generation":"00000000-0000-4000-8000-000000000005","binding_transition_generation":"1"},"expected_revision":"r3","enabled":true}"#
    static let setComputerUseReceipt = #"{"version":1,"status":"accepted","request_id":"00000000-0000-4000-8000-000000000009","accepted":true,"persisted":false,"dispatched":false,"transcript_item_id":null,"target":{"window_id":1,"workspace_id":"00000000-0000-4000-8000-000000000001","tab_id":"00000000-0000-4000-8000-000000000002","session_id":"00000000-0000-4000-8000-000000000003","app_epoch":"00000000-0000-4000-8000-000000000004","persistent_binding_generation":"00000000-0000-4000-8000-000000000005","binding_transition_generation":"1"},"reason":null}"#
}

final class AgentsMapDirectSendWireTests: XCTestCase {
    private typealias Fixtures = AgentsMapControlV2Fixtures
    private let id = "01234567-89ab-cdef-0123-456789abcdef"

    func testExternalCreationRejectsAmbiguityAndCorrelatesResponse() async throws {
        let key = try XCTUnwrap(UUID(uuidString: id))
        let base = #"{"version":1,"op":"create_session","idempotency_key":"\#(id)","folder":"/project""#
        for suffix in [
            #", "workspace_id":"\#(id)""#,
            #", "message":" ""#,
            #", "open_workspace":null"#,
            #", "parent_session_id":"\#(id)""#,
            #", "retry":"true""#,
            #", "bearer_token":"fixture""#
        ] {
            let reply = await AgentsMapDirectSendCLI.exchange(Data((base + suffix + "}").utf8), externalClient: true) { _ in
                XCTFail("Invalid creation reached the socket")
                throw AgentsMapDirectSendCLI.CallFailure.notSent
            }
            guard case let .creation(result) = reply else { return XCTFail("Wrong shape") }
            XCTAssertEqual(result.reason?.code, .invalidRequest)
        }
        let valid = Data((base + #", "open_workspace":true, "message":"Start", "retry":true}"#).utf8)
        let reply = await AgentsMapDirectSendCLI.exchange(valid, externalClient: true) { outbound in
            guard case let .creation(request) = outbound else { throw AgentsMapDirectSendCLI.CallFailure.notSent }
            XCTAssertTrue(request.retry && request.openWorkspace)
            XCTAssertEqual(request.message, "Start")
            return .creation(.init(key: UUID(), status: .refused, reason: .init(.declined)))
        }
        guard case let .creation(result) = reply else { return XCTFail("Wrong shape") }
        XCTAssertEqual(result.key, key)
        XCTAssertEqual(result.reason, .init(.outcomeUnknown, acceptanceUnknown: true))
        XCTAssertEqual(try JSONDecoder().decode(AgentsMapDirectSend.Response.self, from: JSONEncoder().encode(reply)), reply)
    }

    func testMapControlV1LiteralFixtures() async throws {
        let target = #"{"window_id":3,"workspace_id":"00000000-0000-0000-0000-000000000001","tab_id":"00000000-0000-0000-0000-000000000002","session_id":"00000000-0000-0000-0000-000000000003","app_epoch":"00000000-0000-0000-0000-000000000004","persistent_binding_generation":"00000000-0000-0000-0000-000000000005","binding_transition_generation":"12"}"#
        let mutation = #""request_id":"00000000-0000-0000-0000-000000000006","expected_revision":"r:1""#
        let accepted = #"{"version":1,"status":"accepted","request_id":"00000000-0000-0000-0000-000000000006","accepted":true,"dispatched":false,"persisted":false,"target":\#(target),"transcript_item_id":null,"reason":null}"#
        let fixtures = [
            (#"{"version":1,"op":"presence","bearer_token":"fake"}"#, #"{"version":1,"status":"presence"}"#),
            (#"{"version":1,"op":"presence","bearer_token":"fake"}"#, #"{"version":1,"status":"presence","presence":"away"}"#),
            (
                #"{"version":1,"op":"controls","target":\#(target),"bearer_token":"fake"}"#,
                #"{"version":1,"status":"controls","target":\#(target),"controls":{"revision":"r:1","model_id":"codexExec:example-low","model_ids":["codexExec:example-high"],"can_set_model":true,"computer_use_enabled":false,"can_set_computer_use":true,"presence":"here"},"reason":null}"#
            ),
            (#"{"version":1,"op":"set_model","target":\#(target),\#(mutation),"model_id":"codexExec:example-high","bearer_token":"fake"}"#, accepted),
            (#"{"version":1,"op":"set_computer_use","target":\#(target),\#(mutation),"enabled":true,"bearer_token":"fake"}"#, accepted),
            (#"{"version":1,"op":"receipt","app_epoch":"00000000-0000-0000-0000-000000000004","request_id":"00000000-0000-0000-0000-000000000006","bearer_token":"fake"}"#, accepted)
        ]
        try await assertMapFixtures(fixtures)
    }

    func testMapControlV2LiteralFixtures() async throws {
        typealias Wire = AgentsMapDirectSend
        let read = try Wire.Document.decodeDocument(Data(Fixtures.controlsRequest.utf8))
        let write = try Wire.Document.decodeDocument(Data(Fixtures.setNextModelRequest.utf8))
        let reply = try JSONDecoder().decode(Wire.Response.self, from: Data(Fixtures.controlsResponse.utf8))
        guard case let .request(.controlsV2(target), token) = read, token == "fixture",
              case let .controlsV2(.controls, replyTarget, controls?, nil) = reply
        else { return XCTFail("Expected v2 controls") }
        XCTAssertEqual(replyTarget, target)
        XCTAssertEqual(controls.base.modelID, "codexExec:alpha-low")
        XCTAssertEqual(controls.modelChangeConfirmation, .required)
        XCTAssertEqual(controls.turnID, UUID(uuidString: "00000000-0000-4000-8000-000000000006"))
        let requestID = try XCTUnwrap(UUID(uuidString: "00000000-0000-4000-8000-000000000007"))
        let change = try Wire.ControlChange.nextModel(turnID: XCTUnwrap(controls.turnID), modelID: "codexExec:alpha-high")
        XCTAssertEqual(controls.base.revision, "v2.r1")
        XCTAssertEqual(write, .request(.setControl(id: requestID, target: target, expectedRevision: controls.base.revision, change: change), bearerToken: "fixture"))
        XCTAssertEqual(read.replySeconds, 35)
        XCTAssertEqual(write.replySeconds, 150)
        try await assertMapFixtures([
            (Fixtures.controlsRequest, Fixtures.controlsResponse),
            (Fixtures.setNextModelRequest, Fixtures.acceptedReceipt),
            (Fixtures.controlsRequest, Fixtures.idleControlsResponse),
            (Fixtures.setModelRequest, Fixtures.setModelReceipt),
            (Fixtures.setComputerUseRequest, Fixtures.setComputerUseReceipt),
            (Fixtures.controlsRequest, #"{"version":2,"status":"error","reason":{"code":"unauthorized","acceptance_unknown":false}}"#)
        ])
    }

    func testArmedModelChoicesRoundTripWithoutAdditionalWireKeys() async throws {
        let fixtures = [Fixtures.idleControlsResponse, Fixtures.controlsResponse].map {
            (Fixtures.controlsRequest, $0.replacingOccurrences(of: #""computer_use_enabled":false"#, with: #""computer_use_enabled":true"#))
        }
        try await assertMapFixtures(fixtures)
        for (_, response) in fixtures {
            let decoded = try JSONDecoder().decode(AgentsMapDirectSend.Response.self, from: Data(response.utf8))
            guard case let .controlsV2(.controls, _, controls?, nil) = decoded else { return XCTFail() }
            XCTAssertTrue(controls.base.computerUseEnabled)
            XCTAssertEqual(controls.turnID == nil ? controls.base.modelIDs : controls.nextModelIDs, ["codexExec:alpha-low", "codexExec:alpha-high"])
        }
    }

    private func assertMapFixtures(_ fixtures: [(String, String)]) async throws {
        typealias Wire = AgentsMapDirectSend
        for (request, response) in fixtures {
            let input = Data(request.utf8)
            let output = Data(response.utf8)
            let expected = try JSONDecoder().decode(Wire.Response.self, from: output)
            let reply = await AgentsMapDirectSendCLI.exchange(input, externalClient: false) { outbound in
                guard case let .agentsMap(document) = outbound else { throw AgentsMapDirectSendCLI.CallFailure.notSent }
                XCTAssertEqual(
                    try JSONSerialization.jsonObject(with: JSONEncoder().encode(document)) as? NSDictionary,
                    try JSONSerialization.jsonObject(with: input) as? NSDictionary
                )
                return expected
            }
            XCTAssertEqual(
                try JSONSerialization.jsonObject(with: JSONEncoder().encode(reply)) as? NSDictionary,
                try JSONSerialization.jsonObject(with: output) as? NSDictionary
            )
        }
    }

    func testMapControlV2RejectsMalformedRequestsAndVersionMixing() async throws {
        typealias Wire = AgentsMapDirectSend
        for fixture in [Fixtures.controlsRequest, Fixtures.setNextModelRequest] {
            let input = Data(fixture.utf8)
            XCTAssertThrowsError(try ExternalClientSend.Request.decodeDocument(input))
            let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: input) as? [String: Any])
            for key in fields.keys {
                var missing = fields
                missing[key] = nil
                XCTAssertThrowsError(try Wire.Document.decodeDocument(JSONSerialization.data(withJSONObject: missing)), key)
            }
            for extra: [String: Any] in [
                ["version": 1], ["version": 3], ["bearer_token": NSNull()], ["enabled": true], ["extra": true],
                ["target": ["session_id": id]], ["request_id": "bad"], ["turn_id": NSNull()], ["turn_id": "bad"],
                ["model_id": "pair"], ["expected_revision": " "]
            ] {
                let bad = fields.merging(extra) { _, value in value }
                XCTAssertThrowsError(try Wire.Document.decodeDocument(JSONSerialization.data(withJSONObject: bad)))
            }
        }
        let legacy = Fixtures.setNextModelRequest.replacingOccurrences(of: "set_next_model", with: "set_model")
        XCTAssertThrowsError(try Wire.Document.decodeDocument(Data(legacy.replacingOccurrences(of: "\"version\":2", with: "\"version\":1").utf8)))
        for raw in [
            Fixtures.controlsRequest.replacingOccurrences(of: "controls_v2", with: "controls"),
            legacy.replacingOccurrences(of: #""turn_id":"00000000-0000-4000-8000-000000000006","#, with: ""),
            #"{"version":2,"op":"presence","bearer_token":"fixture"}"#
        ] {
            XCTAssertThrowsError(try Wire.Document.decodeDocument(Data(raw.utf8))) { error in
                guard case Wire.ValidationError.unsupportedVersion = error else { return XCTFail("Expected unsupported version") }
            }
        }
        let malformed = Data(#"{"version":2,"op":"controls_v2"}"#.utf8)
        let failure = await AgentsMapDirectSendCLI.exchange(malformed, externalClient: false) { _ in
            XCTFail("Malformed read reached transport")
            throw AgentsMapDirectSendCLI.CallFailure.notSent
        }
        XCTAssertEqual(failure, .controlsV2(status: .error, target: nil, controls: nil, reason: .init(.invalidRequest)))
    }

    func testMapControlV2StrictResponseShapes() throws {
        typealias Wire = AgentsMapDirectSend
        let snapshot = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(Fixtures.controlsResponse.utf8)) as? [String: Any])
        let controls = try XCTUnwrap(snapshot["controls"] as? [String: Any])
        let decoder = JSONDecoder()
        for extra: [String: Any] in [
            ["presence": NSNull()], ["turn_id": NSNull()], ["next_model_id": NSNull()], ["next_model_id": "pair"],
            ["next_model_ids": ["agent-selection:pair"]], ["can_set_next_model": 1], ["model_change_confirmation": "never"],
            ["can_set_model": true], ["model_ids": ["codexExec:alpha-low"]],
            ["base": controls], ["extra": true], ["revision": " "]
        ] {
            let bad = controls.merging(extra) { _, value in value }
            XCTAssertThrowsError(try decoder.decode(Wire.ControlsV2.self, from: JSONSerialization.data(withJSONObject: bad)))
        }
        for key in ["turn_id", "next_model_ids", "can_set_next_model", "model_change_confirmation"] {
            var missing = controls
            missing[key] = nil
            XCTAssertThrowsError(try decoder.decode(Wire.ControlsV2.self, from: JSONSerialization.data(withJSONObject: missing)), key)
        }
        var queued = controls
        queued["next_model_id"] = "codexExec:alpha-high"
        queued["presence"] = "here"
        let pending = try decoder.decode(Wire.ControlsV2.self, from: JSONSerialization.data(withJSONObject: queued))
        XCTAssertEqual(pending.nextModelID, "codexExec:alpha-high")
        XCTAssertEqual(pending.base.presence, .here)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: JSONEncoder().encode(pending)) as? NSDictionary, queued as NSDictionary)

        var idle = controls
        idle["turn_id"] = nil
        idle["can_set_next_model"] = false
        idle["next_model_ids"] = [String]()
        idle["model_change_confirmation"] = "routine_allowed"
        let value = try decoder.decode(Wire.ControlsV2.self, from: JSONSerialization.data(withJSONObject: idle))
        XCTAssertEqual(value.modelChangeConfirmation, .routineAllowed)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? NSDictionary, idle as NSDictionary)
        var missingModel = idle
        missingModel["model_id"] = nil
        XCTAssertThrowsError(try decoder.decode(Wire.ControlsV2.self, from: JSONSerialization.data(withJSONObject: missingModel)))
        for extra: [String: Any] in [
            ["next_model_id": "codexExec:alpha-high"], ["next_model_ids": ["codexExec:alpha-high"]], ["can_set_next_model": true]
        ] {
            let bad = idle.merging(extra) { _, value in value }
            XCTAssertThrowsError(try decoder.decode(Wire.ControlsV2.self, from: JSONSerialization.data(withJSONObject: bad)))
        }

        for extra: [String: Any] in [["version": 1, "reason": NSNull()], ["reason": NSNull()], ["target": NSNull()], ["status": "busy"], ["grant": true]] {
            let bad = snapshot.merging(extra) { _, value in value }
            XCTAssertThrowsError(try decoder.decode(Wire.Response.self, from: JSONSerialization.data(withJSONObject: bad)))
        }
        for raw in [
            Fixtures.acceptedReceipt.replacingOccurrences(of: "\"version\":1", with: "\"version\":2"),
            #"{"version":2,"status":"error","reason":null}"#,
            #"{"version":2,"status":"error","target":null,"controls":null,"reason":{"code":"unauthorized","acceptance_unknown":false}}"#,
            #"{"version":2,"status":"sent","reason":{"code":"unauthorized","acceptance_unknown":false}}"#
        ] {
            XCTAssertThrowsError(try decoder.decode(Wire.Response.self, from: Data(raw.utf8)))
        }
    }

    func testMapControlV2CLIRejectsMismatchesWithoutFallback() async throws {
        typealias Wire = AgentsMapDirectSend
        let decoder = JSONDecoder()
        let read = Data(Fixtures.controlsRequest.utf8)
        let write = Data(Fixtures.setNextModelRequest.utf8)
        let success = try decoder.decode(Wire.Response.self, from: Data(Fixtures.controlsResponse.utf8))
        let accepted = try decoder.decode(Wire.Response.self, from: Data(Fixtures.acceptedReceipt.utf8))
        let legacyError = try decoder.decode(Wire.Response.self, from: Data(Fixtures.legacyUnsupportedVersion.utf8))
        guard case let .controlsV2(_, target?, controls?, _) = success,
              case let .receipt(requestID?, _, _, _, _, _, _, _) = accepted else { return XCTFail() }
        let other = try Wire.Target(
            windowID: 2, workspaceID: target.workspaceID, tabID: target.tabID, sessionID: target.sessionID,
            appEpoch: target.appEpoch, persistentBindingGeneration: target.persistentBindingGeneration, bindingTransitionGeneration: 1
        )
        for wrong: Wire.Response in [
            .controlsV2(status: .controls, target: other, controls: controls, reason: nil),
            .controlsV2(status: .ready, target: target, controls: controls, reason: nil),
            .controls(status: .controls, target: target, controls: controls.base, reason: nil), legacyError, accepted
        ] {
            let reply = await AgentsMapDirectSendCLI.exchange(read, externalClient: false) { outbound in
                guard case .agentsMap(.request(.controlsV2, _)) = outbound else {
                    XCTFail("Unexpected fallback")
                    throw AgentsMapDirectSendCLI.CallFailure.notSent
                }
                return wrong
            }
            XCTAssertEqual(reply, .controlsV2(status: .error, target: nil, controls: nil, reason: .init(.outcomeUnknown)))
        }
        for wrong: Wire.Response in [
            .receipt(id: requestID, status: .accepted, accepted: true, persisted: false, dispatched: false, transcriptItemID: nil, target: other, reason: nil),
            .receipt(id: UUID(), status: .accepted, accepted: true, persisted: false, dispatched: false, transcriptItemID: nil, target: target, reason: nil),
            success, legacyError
        ] {
            let reply = await AgentsMapDirectSendCLI.exchange(write, externalClient: false) { outbound in
                guard case .agentsMap(.request(.setControl(_, _, _, .nextModel), _)) = outbound else {
                    XCTFail("Unexpected fallback")
                    throw AgentsMapDirectSendCLI.CallFailure.notSent
                }
                return wrong
            }
            guard case let .receipt(id, .error, false, false, false, nil, nil, reason) = reply else { return XCTFail() }
            XCTAssertEqual(id, requestID)
            XCTAssertEqual(reason, .init(.outcomeUnknown, acceptanceUnknown: true))
        }
    }

    func testMapControlV2CLIUncertainOutcomes() async {
        typealias CLI = AgentsMapDirectSendCLI
        let read = await CLI.exchange(Data(Fixtures.controlsRequest.utf8), externalClient: false) { _ in
            throw CLI.CallFailure.outcomeUnknown
        }
        XCTAssertEqual(read, .controlsV2(status: .error, target: nil, controls: nil, reason: .init(.outcomeUnknown)))
        for failure in [CLI.CallFailure.notSent, .outcomeUnknown] {
            let reply = await CLI.exchange(Data(Fixtures.setNextModelRequest.utf8), externalClient: false) { _ in throw failure }
            guard case let .receipt(id, .error, false, false, false, nil, nil, reason) = reply else { return XCTFail() }
            XCTAssertEqual(id, UUID(uuidString: "00000000-0000-4000-8000-000000000007"))
            XCTAssertEqual(reason, failure == .notSent ? .init(.transportNotSent) : .init(.outcomeUnknown, acceptanceUnknown: true))
        }
    }

    func testConnectedControlsV1ExactShapesAndCLIReplyBinding() async throws {
        typealias Wire = AgentsMapDirectSend
        let requestID = UUID()
        let target = try Wire.Target(
            windowID: 1, workspaceID: UUID(), tabID: UUID(), sessionID: UUID(), appEpoch: UUID(),
            persistentBindingGeneration: UUID(), bindingTransitionGeneration: .max
        )
        let model = "codexExec:example-high"
        let controls = try Wire.Controls(
            revision: "rev:01", modelID: model, modelIDs: [model], canSetModel: true,
            computerUseEnabled: false, canSetComputerUse: true, presence: nil
        )
        let snapshot = Wire.Response.controls(status: .controls, target: target, controls: controls, reason: nil)
        let encoded = try JSONEncoder().encode(snapshot)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(fields["status"] as? String, "controls")
        let values = try XCTUnwrap(fields["controls"] as? [String: Any])
        XCTAssertEqual(values as NSDictionary, [
            "revision": "rev:01", "model_id": model, "model_ids": [model], "can_set_model": true,
            "computer_use_enabled": false, "can_set_computer_use": true
        ] as NSDictionary)
        for extra: [String: Any] in [["presence": NSNull()], ["presence": "hidden"], ["grant": true], ["model_ids": ["pair"]]] {
            var bad = fields
            bad["controls"] = values.merging(extra) { _, new in new }
            XCTAssertThrowsError(try JSONDecoder().decode(Wire.Response.self, from: JSONSerialization.data(withJSONObject: bad)))
        }
        let accepted = Wire.Response.receipt(
            id: requestID, status: .accepted, accepted: true, persisted: false, dispatched: false,
            transcriptItemID: nil, target: target, reason: nil
        )
        let other = try Wire.Target(
            windowID: 2, workspaceID: target.workspaceID, tabID: target.tabID, sessionID: target.sessionID,
            appEpoch: target.appEpoch, persistentBindingGeneration: target.persistentBindingGeneration, bindingTransitionGeneration: .max
        )
        let base: [String: Any] = try [
            "version": 1, "bearer_token": "test", "target": JSONSerialization.jsonObject(with: JSONEncoder().encode(target))
        ]
        let mutation = base.merging(["request_id": requestID.uuidString, "expected_revision": "rev:01"]) { _, new in new }
        let cases: [(String, [String: Any], Wire.ControlChange?)] = [
            ("controls", base, nil),
            ("set_model", mutation.merging(["model_id": model]) { _, new in new }, .model(model)),
            ("set_computer_use", mutation.merging(["enabled": true]) { _, new in new }, .computerUse(true)),
            ("set_computer_use", mutation.merging(["enabled": false]) { _, new in new }, .computerUse(false))
        ]
        for (op, input, change) in cases {
            var object = input
            object["op"] = op
            let bytes = try JSONSerialization.data(withJSONObject: object)
            let request = change.map { Wire.Request.setControl(id: requestID, target: target, expectedRevision: "rev:01", change: $0) } ?? .controls(target)
            let document = try Wire.Document.decodeDocument(bytes)
            XCTAssertEqual(document, .request(request, bearerToken: "test"))
            XCTAssertEqual(document.replySeconds, change == nil || change == .computerUse(false) ? 35 : 150)
            XCTAssertEqual(try Wire.Document.decodeDocument(JSONEncoder().encode(document)), document)
            XCTAssertThrowsError(try ExternalClientSend.Request.decodeDocument(bytes))
            let reply = change == nil ? snapshot : accepted
            let result = await AgentsMapDirectSendCLI.exchange(bytes, externalClient: false) { outbound in
                guard case let .agentsMap(actual) = outbound, actual == document else { throw AgentsMapDirectSendCLI.CallFailure.notSent }
                return try JSONDecoder().decode(Wire.Response.self, from: JSONEncoder().encode(reply))
            }
            XCTAssertEqual(result, reply)
            let mismatched = await AgentsMapDirectSendCLI.exchange(bytes, externalClient: false) { _ in
                if change == nil {
                    return .controls(status: .controls, target: other, controls: controls, reason: nil)
                }
                return .receipt(
                    id: requestID, status: .accepted, accepted: true, persisted: false, dispatched: false,
                    transcriptItemID: nil, target: other, reason: nil
                )
            }
            if change == nil {
                XCTAssertEqual(mismatched, .controls(status: .error, target: nil, controls: nil, reason: .init(.outcomeUnknown)))
            } else {
                guard case let .receipt(_, .error, false, false, false, nil, nil, reason) = mismatched else { return XCTFail() }
                XCTAssertEqual(reason, .init(.outcomeUnknown, acceptanceUnknown: true))
            }
            var invalid: [[String: Any]] = [["target": ["session_id": id]], ["grant": true], ["bearer_token": NSNull()]]
            if op == "controls" {
                invalid.append(["request_id": id])
            }
            if op == "set_model" {
                invalid += [["model_id": "pair"], ["enabled": true], ["expected_revision": " "]]
            }
            if op == "set_computer_use" {
                invalid += [["enabled": 1], ["enabled": "true"], ["request_id": "invalid"]]
            }
            for extra in invalid {
                let bad = object.merging(extra) { _, new in new }
                XCTAssertThrowsError(try Wire.Document.decodeDocument(JSONSerialization.data(withJSONObject: bad)))
            }
            object["bearer_token"] = nil
            XCTAssertThrowsError(try Wire.Document.decodeDocument(JSONSerialization.data(withJSONObject: object)))
        }
    }

    func testOnlyConnectedMapReceiptCanReturnControlAcceptance() async throws {
        typealias Wire = AgentsMapDirectSend
        let target = try Wire.Target(
            windowID: 1, workspaceID: UUID(), tabID: UUID(), sessionID: UUID(), appEpoch: UUID(),
            persistentBindingGeneration: UUID(), bindingTransitionGeneration: 1
        )
        let requestID = UUID()
        let accepted = Wire.Response.receipt(
            id: requestID, status: .accepted, accepted: true, persisted: false, dispatched: false,
            transcriptItemID: nil, target: target, reason: nil
        )
        let request = Wire.Request.receipt(id: requestID, appEpoch: target.appEpoch)
        for (external, token) in [(true, nil), (false, nil), (false, "test")] as [(Bool, String?)] {
            let bytes = try JSONEncoder().encode(Wire.Document.request(request, bearerToken: token))
            let reply = await AgentsMapDirectSendCLI.exchange(bytes, externalClient: external) { _ in accepted }
            if token != nil {
                XCTAssertEqual(reply, accepted)
            } else {
                guard case let .receipt(_, .error, false, false, false, nil, nil, reason) = reply else { return XCTFail() }
                XCTAssertEqual(reason, .init(.outcomeUnknown, acceptanceUnknown: true))
            }
        }
    }

    func testPresenceIsConnectedReadOnlyAndOmitsUnsharedValue() async throws {
        typealias Wire = AgentsMapDirectSend
        let input = Data(#"{"version":1,"op":"presence","bearer_token":"test"}"#.utf8)
        XCTAssertEqual(try Wire.Document.decodeDocument(input), .request(.presence, bearerToken: "test"))
        XCTAssertThrowsError(try ExternalClientSend.Request.decodeDocument(input))
        for value in [nil, .here, .away] as [Wire.Presence?] {
            let reply = await AgentsMapDirectSendCLI.exchange(input, externalClient: false) { _ in .presence(value) }
            let bytes = try JSONEncoder().encode(reply)
            var expected: [String: Any] = ["version": 1, "status": "presence"]
            expected["presence"] = value?.rawValue
            XCTAssertEqual(try JSONSerialization.jsonObject(with: bytes) as? NSDictionary, expected as NSDictionary)
            XCTAssertEqual(try JSONDecoder().decode(Wire.Response.self, from: bytes), .presence(value))
        }
        for raw in [
            #"{"version":1,"op":"presence"}"#,
            #"{"version":1,"op":"presence","bearer_token":"test","target":{}}"#,
            #"{"version":1,"op":"set_presence","bearer_token":"test","presence":"away"}"#
        ] {
            XCTAssertThrowsError(try Wire.Document.decodeDocument(Data(raw.utf8)))
        }
        XCTAssertThrowsError(try JSONDecoder().decode(Wire.Response.self, from: Data(#"{"version":1,"status":"presence","presence":null}"#.utf8)))
    }

    func testConnectEnvelopeDeadlinesAndFailures() async throws {
        typealias Wire = AgentsMapDirectSend
        let uuid = UUID()
        let request = Wire.Document.connect(id: uuid)
        let bytes = try JSONEncoder().encode(request)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        XCTAssertEqual(fields as NSDictionary, ["op": "connect", "version": 1, "request_id": uuid.uuidString] as NSDictionary)
        XCTAssertEqual(try Wire.Document.decodeDocument(bytes), request)
        XCTAssertEqual(request.replySeconds, 150)
        XCTAssertEqual(Wire.Document.revoke(bearerToken: "sample").replySeconds, 35)
        XCTAssertThrowsError(try ExternalClientSend.Request.decodeDocument(bytes))
        for extra: [String: Any] in [["bearer_token": "sample"], ["bearer_token": NSNull()], ["target": [:] as [String: String]], ["extra": true]] {
            let bad = try JSONSerialization.data(withJSONObject: fields.merging(extra) { _, new in new })
            let failure = await AgentsMapDirectSendCLI.exchange(bad, externalClient: false) { _ in
                XCTFail("Malformed request reached transport")
                throw AgentsMapDirectSendCLI.CallFailure.notSent
            }
            XCTAssertEqual(failure, .connect(id: uuid, connection: nil, reason: .init(.invalidRequest)))
        }
        let wrong = await AgentsMapDirectSendCLI.exchange(bytes, externalClient: false) { _ in
            .connect(id: UUID(), connection: nil, reason: .init(.declined))
        }
        XCTAssertEqual(wrong, .connect(id: uuid, connection: nil, reason: .init(.outcomeUnknown, acceptanceUnknown: true)))
    }

    func testConnectRepliesRequireExplicitNullsAndMatchingStatus() throws {
        typealias Wire = AgentsMapDirectSend
        let uuid = UUID()
        let payload = Wire.ConnectPayload(token: "example-secret", tokenID: "example-id", connectedAt: "2026-12-27T00:00:00Z")
        let cases: [(String, Wire.Reason.Code?)] = [("connected", nil), ("declined", .declined), ("expired", .confirmationExpired), ("busy", .confirmationOpen), ("error", .unauthorized)]
        for (status, code) in cases {
            let reply = Wire.Response.connect(id: uuid, connection: code == nil ? payload : nil, reason: code.map { Wire.Reason($0) })
            let data = try JSONEncoder().encode(reply)
            XCTAssertEqual(try JSONDecoder().decode(Wire.Response.self, from: data), reply)
            var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(Set(fields.keys), ["version", "request_id", "status", "connection", "reason"])
            XCTAssertEqual(fields["status"] as? String, status)
            if let code {
                XCTAssertTrue(fields["connection"] is NSNull)
                XCTAssertEqual(fields["reason"] as? NSDictionary, ["code": code.rawValue, "acceptance_unknown": false] as NSDictionary)
            } else {
                XCTAssertTrue(fields["reason"] is NSNull)
                XCTAssertEqual(fields["connection"] as? NSDictionary, ["version": 1, "token": "example-secret", "token_id": "example-id", "connected_at": "2026-12-27T00:00:00Z"] as NSDictionary)
                XCTAssertFalse(String(reflecting: reply).contains("example-secret"))
            }
            fields["status"] = code == nil ? "error" : "connected"
            XCTAssertThrowsError(try JSONDecoder().decode(Wire.Response.self, from: JSONSerialization.data(withJSONObject: fields)))
        }
    }

    func testDirectChannelsCannotSilentlyDiscardAnInheritedRunTicket() throws {
        for channel in [AgentsMapDirectSend.clientName, ExternalClientSend.clientName] {
            let request = try InteractiveMCPClientSession.interactiveBootstrapRequest(
                sessionToken: id, clientName: channel, environment: [:]
            )
            XCTAssertEqual(request.protocolVersion, MCPBootstrapProtocol.legacyCompatibleVersion)
            XCTAssertEqual(request.clientName, channel)
            XCTAssertNil(request.runBindingTicket)
            for value in ["", UUID().uuidString] {
                XCTAssertThrowsError(try InteractiveMCPClientSession.interactiveBootstrapRequest(
                    sessionToken: id, clientName: channel,
                    environment: [MCPBootstrapProtocol.runBindingTicketEnvironmentKey: value]
                )) { error in
                    guard case InteractiveSessionError.approvalDenied = error else { return XCTFail("Expected direct channel refusal") }
                }
            }
        }
    }

    func testDedicatedArgumentsRejectLegacySideEffectsAndAlternateBackends() {
        let cases: [([String], Bool)] = [
            (["--agents-map-send"], true),
            (["--backend", "app", "--agents-map-send"], true),
            (["--agents-map-send", "--backend", "app"], true),
            (["--launch-app", "--agents-map-send"], false),
            (["--backend", "headless", "--agents-map-send"], false),
            (["--backend", "auto", "--agents-map-send"], false),
            (["--agents-map-send", "--agents-map-send"], false),
            (["-c", "agent_run", "--agents-map-send"], false)
        ]
        for (arguments, expected) in cases {
            guard case let .agentsMapSend(valid) = parseCLIMode(arguments: ["rpce-cli"] + arguments) else {
                return XCTFail("Expected dedicated mode")
            }
            XCTAssertEqual(valid, expected)
        }
    }

    func testResolveOnlyAcceptsSessionAndOptionalAssertions() throws {
        let document = #"{"version":1,"op":"resolve","target":{"session_id":"\#(id)"}}"#
        let decoded = try AgentsMapDirectSend.Document.decodeDocument(Data(document.utf8))
        guard case let .request(.resolve(lookup), nil) = decoded else { return XCTFail("Expected resolve with nil token") }
        XCTAssertEqual(lookup.sessionID, UUID(uuidString: id))
        XCTAssertNil(lookup.workspaceID)
        XCTAssertNil(lookup.tabID)
        let reencoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(decoded)) as? [String: Any]
        XCTAssertNil(reencoded?["bearer_token"])

        for extra in [#","window_id":1"#, #","tab_id":null"#, #","workspace_id":"not-a-uuid""#] {
            let invalid = document.replacingOccurrences(of: "}}", with: extra + "}}")
            XCTAssertThrowsError(try AgentsMapDirectSend.Document.decodeDocument(Data(invalid.utf8)))
        }
    }

    func testSubmitPreservesExactTextAndMaximumGeneration() throws {
        let original = try submitDocument(text: String(repeating: "é", count: 4096))
        let decoded = try AgentsMapDirectSend.Document.decodeDocument(original)
        guard case let .request(.submit(_, target, text, nil), nil) = decoded else { return XCTFail("Expected submit") }
        XCTAssertEqual(target.bindingTransitionGeneration, String(UInt64.max))
        XCTAssertEqual(text.utf8.count, 8192)
        let reencoded = try JSONEncoder().encode(decoded)
        XCTAssertEqual(try AgentsMapDirectSend.Document.decodeDocument(reencoded), decoded)
        let reencodedObject = try XCTUnwrap(JSONSerialization.jsonObject(with: reencoded) as? [String: Any])
        XCTAssertNil(reencodedObject["bearer_token"])
        XCTAssertNil(reencodedObject["when"])

        let spaced = "  preserve these spaces\n"
        guard case let .request(.submit(_, _, text, nil), nil) = try AgentsMapDirectSend.Document.decodeDocument(submitDocument(text: spaced))
        else { return XCTFail("Expected submit") }
        XCTAssertEqual(text, spaced)
    }

    func testRejectsInvalidGenerationWindowAndText() throws {
        for generation in ["01", "-1", "18446744073709551616"] {
            XCTAssertThrowsError(try AgentsMapDirectSend.Document.decodeDocument(submitDocument(generation: generation)))
        }
        for window in [0, -1, 9_007_199_254_740_992] {
            XCTAssertThrowsError(try AgentsMapDirectSend.Document.decodeDocument(submitDocument(window: window)))
        }
        for text in [" \n\t", String(repeating: "é", count: 4097)] {
            XCTAssertThrowsError(try AgentsMapDirectSend.Document.decodeDocument(submitDocument(text: text)))
        }
    }

    func testRejectsWrongVersionOversizeAndInvalidUTF8() throws {
        let raw = #"{"version":2,"op":"receipt","request_id":"\#(id)","app_epoch":"\#(id)"}"#
        XCTAssertThrowsError(try AgentsMapDirectSend.Document.decodeDocument(Data(raw.utf8))) { error in
            guard case AgentsMapDirectSend.ValidationError.unsupportedVersion = error else {
                return XCTFail("Expected unsupported version")
            }
        }
        XCTAssertThrowsError(try AgentsMapDirectSend.Document.decodeDocument(Data(repeating: 0x20, count: 16385)))
        XCTAssertThrowsError(try AgentsMapDirectSend.Document.decodeDocument(Data([0xFF])))
    }

    func testReceiptIncludesExplicitNullsAndRejectsUnexpectedReasonFields() throws {
        let receipt = AgentsMapDirectSend.Response.receipt(
            id: UUID(uuidString: id), status: .error, accepted: false, persisted: false, dispatched: false,
            transcriptItemID: nil, target: nil, reason: .init(.receiptUnavailable, acceptanceUnknown: true)
        )
        let data = try JSONEncoder().encode(receipt)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertTrue(object["target"] is NSNull)
        XCTAssertTrue(object["transcript_item_id"] is NSNull)
        XCTAssertEqual(try JSONDecoder().decode(AgentsMapDirectSend.Response.self, from: data), receipt)

        var invalid = object
        invalid["reason"] = ["code": "receipt_unavailable", "acceptance_unknown": true, "text": "unexpected"]
        let invalidData = try JSONSerialization.data(withJSONObject: invalid)
        XCTAssertThrowsError(try JSONDecoder().decode(AgentsMapDirectSend.Response.self, from: invalidData))

        var revokedReceipt = object
        revokedReceipt["status"] = "revoked"
        XCTAssertThrowsError(try JSONDecoder().decode(
            AgentsMapDirectSend.Response.self,
            from: JSONSerialization.data(withJSONObject: revokedReceipt)
        ))
    }

    func testBearerTokenRoundTripsOnAllOperationsAndPreservesEmptyOrWhitespace() throws {
        let token = String(repeating: "a", count: 64)
        let resolveDoc = Data(#"{"version":1,"op":"resolve","target":{"session_id":"\#(id)"},"bearer_token":"\#(token)"}"#.utf8)
        let receiptDoc = Data(#"{"version":1,"op":"receipt","request_id":"\#(id)","app_epoch":"\#(id)","bearer_token":"\#(token)"}"#.utf8)
        let revokeDoc = Data(#"{"version":1,"op":"revoke","bearer_token":"\#(token)"}"#.utf8)
        let submitDoc = try submitDocument(bearerToken: token)

        for raw in [resolveDoc, submitDoc, receiptDoc, revokeDoc] {
            let decoded = try AgentsMapDirectSend.Document.decodeDocument(raw)
            let encoded = try JSONEncoder().encode(decoded)
            XCTAssertEqual(try AgentsMapDirectSend.Document.decodeDocument(encoded), decoded)
            let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
            XCTAssertEqual(obj["bearer_token"] as? String, token)
        }

        // Empty and whitespace strings decode as supplied (never nil) and survive re-encode.
        for supplied in ["", " "] {
            let doc = try AgentsMapDirectSend.Document.decodeDocument(submitDocument(bearerToken: supplied))
            guard case let .request(.submit, decodedToken) = doc else { return XCTFail("Expected submit") }
            XCTAssertEqual(decodedToken, supplied)
            let encoded = try JSONEncoder().encode(doc)
            let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
            XCTAssertEqual(obj["bearer_token"] as? String, supplied)
        }

        // Non-string values (null, number, object) are rejected as invalid_request.
        for badValue in [NSNull(), 42, ["nested": "token"]] as [Any] {
            var obj = try XCTUnwrap(JSONSerialization.jsonObject(with: submitDocument()) as? [String: Any])
            obj["bearer_token"] = badValue
            XCTAssertThrowsError(try AgentsMapDirectSend.Document.decodeDocument(JSONSerialization.data(withJSONObject: obj)))
        }
    }

    func testEmptyObjectProbeAndMalformedRevokeReplies() async throws {
        XCTAssertThrowsError(try AgentsMapDirectSend.Document.decodeDocument(Data("{}".utf8)))
        let probeReply = await AgentsMapDirectSendCLI.exchange(Data("{}".utf8), externalClient: false)
        let probeJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(probeReply)) as? [String: Any])
        XCTAssertEqual(probeJSON["version"] as? Int, 1)
        XCTAssertEqual(probeJSON["status"] as? String, "error")
        XCTAssertTrue(probeJSON["request_id"] is NSNull)
        XCTAssertEqual(probeJSON["accepted"] as? Bool, false)
        XCTAssertEqual(probeJSON["persisted"] as? Bool, false)
        XCTAssertEqual(probeJSON["dispatched"] as? Bool, false)
        XCTAssertTrue(probeJSON["transcript_item_id"] is NSNull)
        XCTAssertTrue(probeJSON["target"] is NSNull)
        let probeReason = try XCTUnwrap(probeJSON["reason"] as? [String: Any])
        XCTAssertEqual(probeReason["code"] as? String, "invalid_request")
        XCTAssertEqual(probeReason["acceptance_unknown"] as? Bool, false)

        // Revoke without bearer_token or with extra keys fails in lookup shape.
        for invalidRevoke in [
            #"{"version":1,"op":"revoke"}"#,
            #"{"version":1,"op":"revoke","bearer_token":"abc","extra":1}"#
        ] {
            XCTAssertThrowsError(try AgentsMapDirectSend.Document.decodeDocument(Data(invalidRevoke.utf8)))
            let reply = await AgentsMapDirectSendCLI.exchange(Data(invalidRevoke.utf8), externalClient: false)
            guard case let .resolve(.error, nil, reason?) = reply else {
                return XCTFail("Expected lookup-shaped invalid_request for \(invalidRevoke), got \(reply)")
            }
            XCTAssertEqual(reason, .init(.invalidRequest, acceptanceUnknown: false))
        }
    }

    func testCLIReplyMismatchAndRevokeFailureAcceptanceUnknown() async throws {
        let token = String(repeating: "b", count: 64)
        let revokeDoc = Data(#"{"version":1,"op":"revoke","bearer_token":"\#(token)"}"#.utf8)
        let resolveDoc = Data(#"{"version":1,"op":"resolve","target":{"session_id":"\#(id)"}}"#.utf8)
        let fakeTarget = try AgentsMapDirectSend.Target(
            windowID: 1, workspaceID: UUID(), tabID: UUID(), sessionID: UUID(),
            appEpoch: UUID(), persistentBindingGeneration: UUID(), bindingTransitionGeneration: 1
        )

        // Ready in reply to revoke -> outcome_unknown (acceptance_unknown: true).
        let readyForRevoke = await AgentsMapDirectSendCLI.exchange(revokeDoc, externalClient: false) { _ in
            .resolve(status: .ready, target: fakeTarget, reason: nil)
        }
        guard case let .resolve(.error, nil, revokeMismatch?) = readyForRevoke else {
            return XCTFail("Expected lookup-shaped outcome_unknown, got \(readyForRevoke)")
        }
        XCTAssertEqual(revokeMismatch, .init(.outcomeUnknown, acceptanceUnknown: true))

        // Revoked in reply to resolve -> outcome_unknown (acceptance_unknown: false).
        let revokedForResolve = await AgentsMapDirectSendCLI.exchange(resolveDoc, externalClient: false) { _ in
            .resolve(status: .revoked, target: nil, reason: nil)
        }
        guard case let .resolve(.error, nil, resolveMismatch?) = revokedForResolve else {
            return XCTFail("Expected lookup-shaped outcome_unknown, got \(revokedForResolve)")
        }
        XCTAssertEqual(resolveMismatch, .init(.outcomeUnknown, acceptanceUnknown: false))

        // Revoke that fails before sending -> acceptance_unknown: false.
        let beforeSend = await AgentsMapDirectSendCLI.exchange(revokeDoc, externalClient: false) { _ in
            throw AgentsMapDirectSendCLI.CallFailure.notSent
        }
        guard case let .resolve(.error, nil, notSentReason?) = beforeSend else {
            return XCTFail("Expected lookup-shaped transport_not_sent, got \(beforeSend)")
        }
        XCTAssertEqual(notSentReason, .init(.transportNotSent, acceptanceUnknown: false))

        // Revoke that loses its reply -> acceptance_unknown: true.
        let lostReply = await AgentsMapDirectSendCLI.exchange(revokeDoc, externalClient: false) { _ in
            throw AgentsMapDirectSendCLI.CallFailure.outcomeUnknown
        }
        guard case let .resolve(.error, nil, lostReason?) = lostReply else {
            return XCTFail("Expected lookup-shaped outcome_unknown, got \(lostReply)")
        }
        XCTAssertEqual(lostReason, .init(.outcomeUnknown, acceptanceUnknown: true))
    }

    func testGenericArgumentsAreAppOnlyAndDoNotMixChannels() {
        for (flags, expected) in [
            (["--external-client-send"], true),
            (["--backend", "app", "--external-client-send"], true),
            (["--external-client-send", "--backend", "app"], true),
            (["--external-client-send", "--agents-map-send"], false),
            (["--backend", "headless", "--external-client-send"], false),
            (["--launch-app", "--external-client-send"], false)
        ] {
            guard case let .externalClientSend(valid) = parseCLIMode(arguments: ["rpce-cli"] + flags) else {
                return XCTFail("Expected generic mode")
            }
            XCTAssertEqual(valid, expected)
        }
    }

    func testGenericFieldsAreStrictAndLegacyKeysStayFrozen() async throws {
        let legacy = try submitDocument()
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: legacy) as? [String: Any])
        object["message"] = object.removeValue(forKey: "text")
        object["client_label"] = String(repeating: "é", count: 64)
        object["context"] = String(repeating: "é", count: 1024)
        let data = try JSONSerialization.data(withJSONObject: object)
        let request = try ExternalClientSend.Request.decodeDocument(data)
        guard case let .submit(_, _, message, label, context) = request else { return XCTFail("Expected submit") }
        XCTAssertEqual(message, "hello")
        XCTAssertEqual(label?.utf8.count, 128)
        XCTAssertEqual(context?.utf8.count, 2048)
        XCTAssertEqual(try ExternalClientSend.Request.decodeDocument(JSONEncoder().encode(request)), request)
        XCTAssertThrowsError(try AgentsMapDirectSend.Document.decodeDocument(data))
        XCTAssertThrowsError(try ExternalClientSend.Request.decodeDocument(legacy))
        for value in [NSNull(), "", " ", "a\nb", "a\tb", "a\u{0085}b", "a\u{202E}b", String(repeating: "é", count: 65)] as [Any] {
            var invalid = object
            invalid["client_label"] = value
            XCTAssertThrowsError(try ExternalClientSend.Request.decodeDocument(JSONSerialization.data(withJSONObject: invalid)))
        }
        for value in [NSNull(), " ", "a\u{0}b", "a\u{FFFF}b", String(repeating: "é", count: 1025)] as [Any] {
            var invalid = object
            invalid["context"] = value
            XCTAssertThrowsError(try ExternalClientSend.Request.decodeDocument(JSONSerialization.data(withJSONObject: invalid)))
        }
        object["message"] = String(repeating: "é", count: 4096)
        XCTAssertNoThrow(try ExternalClientSend.Request.decodeDocument(JSONSerialization.data(withJSONObject: object)))
        for value in [NSNull(), " \n\t", String(repeating: "é", count: 4097)] as [Any] {
            var invalid = object
            invalid["message"] = value
            XCTAssertThrowsError(try ExternalClientSend.Request.decodeDocument(JSONSerialization.data(withJSONObject: invalid)))
        }
        object["text"] = "unexpected"
        XCTAssertThrowsError(try ExternalClientSend.Request.decodeDocument(JSONSerialization.data(withJSONObject: object)))
        XCTAssertThrowsError(try ExternalClientSend.Request.decodeDocument(Data(repeating: 0x20, count: 16385)))

        // bearer_token and op: "revoke" on the external-client channel fail as invalid_request in receipt shape.
        var withToken = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        withToken["bearer_token"] = String(repeating: "c", count: 64)
        let externalWithToken = try JSONSerialization.data(withJSONObject: withToken)
        XCTAssertThrowsError(try ExternalClientSend.Request.decodeDocument(externalWithToken))
        let externalTokenReply = await AgentsMapDirectSendCLI.exchange(externalWithToken, externalClient: true)
        guard case let .receipt(_, .error, false, false, false, nil, nil, tokenReason?) = externalTokenReply else {
            return XCTFail("Expected receipt-shaped invalid_request, got \(externalTokenReply)")
        }
        XCTAssertEqual(tokenReason, .init(.invalidRequest, acceptanceUnknown: false))

        let externalRevoke = Data(#"{"version":1,"op":"revoke","bearer_token":"\#(String(repeating: "c", count: 64))"}"#.utf8)
        XCTAssertThrowsError(try ExternalClientSend.Request.decodeDocument(externalRevoke))
        let externalRevokeReply = await AgentsMapDirectSendCLI.exchange(externalRevoke, externalClient: true)
        guard case let .receipt(nil, .error, false, false, false, nil, nil, revokeReason?) = externalRevokeReply else {
            return XCTFail("Expected receipt-shaped invalid_request for external revoke, got \(externalRevokeReply)")
        }
        XCTAssertEqual(revokeReason, .init(.invalidRequest, acceptanceUnknown: false))
    }

    func testGenericResolveAndReceiptDisallowExtraFieldsAndWrongVersion() throws {
        let resolve = #"{"version":1,"op":"resolve","target":{"session_id":"\#(id)"}}"#
        let receipt = #"{"version":1,"op":"receipt","request_id":"\#(id)","app_epoch":"\#(id)"}"#
        for document in [resolve, receipt] {
            XCTAssertNoThrow(try ExternalClientSend.Request.decodeDocument(Data(document.utf8)))
            for key in ["client_label", "context", "message", "text", "bearer_token"] {
                let extra = String(document.dropLast()) + ",\"\(key)\":\"unexpected\"}"
                XCTAssertThrowsError(try ExternalClientSend.Request.decodeDocument(Data(extra.utf8)))
            }
            let wrongVersion = document.replacingOccurrences(of: "\"version\":1", with: "\"version\":2")
            XCTAssertThrowsError(try ExternalClientSend.Request.decodeDocument(Data(wrongVersion.utf8))) { error in
                guard case AgentsMapDirectSend.ValidationError.unsupportedVersion = error else { return XCTFail("Expected unsupported version") }
            }
        }
    }

    func testV11OpsDecodeEncodeAndValidateStrictly() async throws {
        let token = String(repeating: "d", count: 64)
        let targetObj: [String: Any] = [
            "window_id": 4, "workspace_id": id, "tab_id": id, "session_id": id,
            "app_epoch": id, "persistent_binding_generation": id, "binding_transition_generation": "7"
        ]

        // submit with when: "after_turn"
        var afterTurnObj = try XCTUnwrap(JSONSerialization.jsonObject(with: submitDocument(bearerToken: token)) as? [String: Any])
        afterTurnObj["when"] = "after_turn"
        let afterTurnData = try JSONSerialization.data(withJSONObject: afterTurnObj)
        let afterTurnDoc = try AgentsMapDirectSend.Document.decodeDocument(afterTurnData)
        guard case let .request(.submit(_, _, _, .afterTurn), decodedToken) = afterTurnDoc else {
            return XCTFail("Expected submit with when=after_turn")
        }
        XCTAssertEqual(decodedToken, token)
        XCTAssertEqual(try AgentsMapDirectSend.Document.decodeDocument(JSONEncoder().encode(afterTurnDoc)), afterTurnDoc)

        for badWhen in [NSNull(), "", "immediate", 1] as [Any] {
            var bad = afterTurnObj
            bad["when"] = badWhen
            XCTAssertThrowsError(try AgentsMapDirectSend.Document.decodeDocument(JSONSerialization.data(withJSONObject: bad)))
        }

        // pending with Lookup and with Target
        let pendingLookup = Data(#"{"version":1,"op":"pending","target":{"session_id":"\#(id)"}}"#.utf8)
        guard case .request(.pending(.lookup), nil) = try AgentsMapDirectSend.Document.decodeDocument(pendingLookup) else {
            return XCTFail("Expected pending lookup")
        }
        let pendingTarget = try JSONSerialization.data(withJSONObject: [
            "version": 1, "op": "pending", "target": targetObj, "bearer_token": token
        ])
        let decodedPendingTarget = try AgentsMapDirectSend.Document.decodeDocument(pendingTarget)
        guard case let .request(.pending(.target(t)), decodedPendingToken) = decodedPendingTarget else {
            return XCTFail("Expected pending target")
        }
        XCTAssertEqual(t.windowID, 4)
        XCTAssertEqual(decodedPendingToken, token)
        XCTAssertEqual(try AgentsMapDirectSend.Document.decodeDocument(JSONEncoder().encode(decodedPendingTarget)), decodedPendingTarget)

        // pending response round-trip (waiting and none) and strict validation
        let interaction = try AgentsMapDirectSend.PendingInteraction(
            id: XCTUnwrap(UUID(uuidString: id)),
            kind: .question,
            text: "Choose strategy",
            freeText: true,
            multiple: false,
            options: [.init(id: "Fast", label: "Fast", description: "Quick path")]
        )
        let waitingResp = AgentsMapDirectSend.Response.pending(status: .waiting, target: t, interaction: interaction, reason: nil)
        let waitingJSON = try JSONEncoder().encode(waitingResp)
        XCTAssertEqual(try JSONDecoder().decode(AgentsMapDirectSend.Response.self, from: waitingJSON), waitingResp)
        let noneResp = AgentsMapDirectSend.Response.pending(status: .none, target: t, interaction: nil, reason: nil)
        XCTAssertEqual(try JSONDecoder().decode(AgentsMapDirectSend.Response.self, from: JSONEncoder().encode(noneResp)), noneResp)

        var badPending = try XCTUnwrap(JSONSerialization.jsonObject(with: waitingJSON) as? [String: Any])
        badPending["interaction"] = NSNull()
        XCTAssertThrowsError(try JSONDecoder().decode(
            AgentsMapDirectSend.Response.self, from: JSONSerialization.data(withJSONObject: badPending)
        ))

        // respond with question answer and with decision
        for answerObj in [
            ["options": ["Fast"], "text": "extra"],
            ["options": ["Fast"]],
            ["text": "custom answer"],
            ["decision": "accept"],
            ["decision": "decline"],
            ["decision": "cancel"]
        ] as [[String: Any]] {
            let data = try JSONSerialization.data(withJSONObject: [
                "version": 1, "op": "respond", "request_id": id, "target": targetObj,
                "interaction_id": id, "answer": answerObj, "bearer_token": token
            ])
            let doc = try AgentsMapDirectSend.Document.decodeDocument(data)
            XCTAssertEqual(try AgentsMapDirectSend.Document.decodeDocument(JSONEncoder().encode(doc)), doc)
        }
        for badAnswer in [
            [:],
            ["options": []],
            ["text": "   "],
            ["decision": "always"],
            ["decision": "accept", "text": "mixed"],
            ["options": ["A"], "extra": true]
        ] as [[String: Any]] {
            let data = try JSONSerialization.data(withJSONObject: [
                "version": 1, "op": "respond", "request_id": id, "target": targetObj,
                "interaction_id": id, "answer": badAnswer, "bearer_token": token
            ])
            XCTAssertThrowsError(try AgentsMapDirectSend.Document.decodeDocument(data))
        }

        // stop and create
        let stopData = try JSONSerialization.data(withJSONObject: [
            "version": 1, "op": "stop", "request_id": id, "target": targetObj, "turn_id": id, "bearer_token": token
        ])
        let stopDoc = try AgentsMapDirectSend.Document.decodeDocument(stopData)
        guard case let .request(.stop(stopID, _, turnID), stopToken) = stopDoc else { return XCTFail("Expected stop") }
        XCTAssertEqual(stopID, UUID(uuidString: id))
        XCTAssertEqual(turnID, UUID(uuidString: id))
        XCTAssertEqual(stopToken, token)
        XCTAssertEqual(try AgentsMapDirectSend.Document.decodeDocument(JSONEncoder().encode(stopDoc)), stopDoc)

        let createData = try JSONSerialization.data(withJSONObject: [
            "version": 1, "op": "create", "request_id": id, "workspace_id": id, "text": "Start task", "bearer_token": token
        ])
        let createDoc = try AgentsMapDirectSend.Document.decodeDocument(createData)
        guard case let .request(.create(createID, workspaceID, createText), createToken) = createDoc else {
            return XCTFail("Expected create")
        }
        XCTAssertEqual(createID, UUID(uuidString: id))
        XCTAssertEqual(workspaceID, UUID(uuidString: id))
        XCTAssertEqual(createText, "Start task")
        XCTAssertEqual(createToken, token)
        XCTAssertEqual(try AgentsMapDirectSend.Document.decodeDocument(JSONEncoder().encode(createDoc)), createDoc)

        // Malformed pending returns pending shape with acceptance_unknown: false; lost pending reply also acceptance_unknown: false.
        let malformedPending = await AgentsMapDirectSendCLI.exchange(Data(#"{"version":1,"op":"pending"}"#.utf8), externalClient: false)
        guard case let .pending(.error, nil, nil, malformedPendingReason?) = malformedPending else {
            return XCTFail("Expected pending-shaped error, got \(malformedPending)")
        }
        XCTAssertEqual(malformedPendingReason, .init(.invalidRequest, acceptanceUnknown: false))

        let lostPending = await AgentsMapDirectSendCLI.exchange(pendingLookup, externalClient: false) { _ in
            throw AgentsMapDirectSendCLI.CallFailure.outcomeUnknown
        }
        guard case let .pending(.error, nil, nil, lostPendingReason?) = lostPending else {
            return XCTFail("Expected pending-shaped outcome_unknown, got \(lostPending)")
        }
        XCTAssertEqual(lostPendingReason, .init(.outcomeUnknown, acceptanceUnknown: false))

        // Lost stop reply -> receipt shape with acceptance_unknown: true; pre-send failure -> acceptance_unknown: false.
        let stopPreSend = await AgentsMapDirectSendCLI.exchange(stopData, externalClient: false) { _ in
            throw AgentsMapDirectSendCLI.CallFailure.notSent
        }
        guard case let .receipt(_, .error, false, false, false, nil, nil, stopNotSent?) = stopPreSend else {
            return XCTFail("Expected receipt-shaped transport_not_sent, got \(stopPreSend)")
        }
        XCTAssertEqual(stopNotSent, .init(.transportNotSent, acceptanceUnknown: false))

        let stopLost = await AgentsMapDirectSendCLI.exchange(stopData, externalClient: false) { _ in
            throw AgentsMapDirectSendCLI.CallFailure.outcomeUnknown
        }
        guard case let .receipt(_, .error, false, false, false, nil, nil, stopUnknown?) = stopLost else {
            return XCTFail("Expected receipt-shaped outcome_unknown, got \(stopLost)")
        }
        XCTAssertEqual(stopUnknown, .init(.outcomeUnknown, acceptanceUnknown: true))

        // External client channel rejects all v1.1 ops.
        for externalInvalid in [pendingLookup, stopData, createData] {
            XCTAssertThrowsError(try ExternalClientSend.Request.decodeDocument(externalInvalid))
        }
    }

    private func submitDocument(
        window: Int = 4, generation: String = String(UInt64.max), text: String = "hello", bearerToken: String? = nil
    ) throws -> Data {
        var object: [String: Any] = [
            "version": 1, "op": "submit", "request_id": id, "text": text,
            "target": [
                "window_id": window, "workspace_id": id, "tab_id": id, "session_id": id,
                "app_epoch": id, "persistent_binding_generation": id, "binding_transition_generation": generation
            ]
        ]
        if let bearerToken {
            object["bearer_token"] = bearerToken
        }
        return try JSONSerialization.data(withJSONObject: object)
    }
}
