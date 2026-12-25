import Foundation
import MCP
@testable import RepoPromptMCPCore
import RepoPromptShared
import XCTest

final class AgentsMapDirectSendWireTests: XCTestCase {
    private let id = "01234567-89ab-cdef-0123-456789abcdef"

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
        guard case let .request(.submit(_, target, text), nil) = decoded else { return XCTFail("Expected submit") }
        XCTAssertEqual(target.bindingTransitionGeneration, String(UInt64.max))
        XCTAssertEqual(text.utf8.count, 8192)
        let reencoded = try JSONEncoder().encode(decoded)
        XCTAssertEqual(try AgentsMapDirectSend.Document.decodeDocument(reencoded), decoded)
        let reencodedObject = try XCTUnwrap(JSONSerialization.jsonObject(with: reencoded) as? [String: Any])
        XCTAssertNil(reencodedObject["bearer_token"])

        let spaced = "  preserve these spaces\n"
        guard case let .request(.submit(_, _, text), nil) = try AgentsMapDirectSend.Document.decodeDocument(submitDocument(text: spaced))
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
