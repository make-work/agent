import Foundation
import RepoPromptAgentRuntime
import XCTest

/// Cross-session attribution is additive metadata on a user row, and the badge is only as good as
/// the weakest carrier it survives.
///
/// Several layers rebuild an `AgentChatItem` field-by-field rather than retaining the original —
/// the persisted DTO, the transcript activity carrier, and the request anchor that archived,
/// condensed, and summarized turns reconstruct their user row from. A field added to
/// `AgentChatItem` alone would silently vanish the moment a turn left the full-retention tier, so
/// every reconstruction path is asserted here rather than only the model.
final class AgentSessionLinkAttributionPersistenceTests: XCTestCase {
    private let attribution = AgentCrossSessionAttribution(
        sourceSessionID: UUID(uuidString: "04CFAAAA-BBBB-CCCC-DDDD-EEEEFFFF771A")!,
        sourceName: "Planning",
        linkID: UUID(uuidString: "8B91AAAA-BBBB-CCCC-DDDD-EEEEFFFFE572")!
    )

    private func attributedUserItem() -> AgentChatItem {
        AgentChatItem.user(
            "Please rerun the failing test.",
            sequenceIndex: 7,
            crossSessionAttribution: attribution
        )
    }

    // MARK: - Model Codable

    func testAgentChatItemRoundTripsAttribution() throws {
        let item = attributedUserItem()
        let decoded = try JSONDecoder().decode(
            AgentChatItem.self,
            from: JSONEncoder().encode(item)
        )
        XCTAssertEqual(decoded.crossSessionAttribution, attribution)
        XCTAssertEqual(decoded.text, item.text)
    }

    /// Sessions written before oversight existed must keep loading. Rollback safety is the same
    /// property viewed from the other side: a build without the key ignores it.
    func testItemWrittenBeforeMonitoringDecodesWithNilAttribution() throws {
        let legacy = """
        {"id":"\(UUID().uuidString)","timestamp":0,"kind":"user","text":"hello","sequenceIndex":1}
        """
        let decoded = try JSONDecoder().decode(AgentChatItem.self, from: Data(legacy.utf8))
        XCTAssertNil(decoded.crossSessionAttribution)
        XCTAssertEqual(decoded.text, "hello")
    }

    func testReplacingIDPreservesAttribution() {
        let replaced = attributedUserItem().replacingID(UUID())
        XCTAssertEqual(replaced.crossSessionAttribution, attribution)
    }

    // MARK: - Persisted DTO

    func testPersistedItemRoundTripsAttributionThroughCodableAndBack() throws {
        let persisted = AgentChatItemPersist(from: attributedUserItem())
        XCTAssertEqual(persisted.crossSessionAttribution, attribution)

        let decoded = try JSONDecoder().decode(
            AgentChatItemPersist.self,
            from: JSONEncoder().encode(persisted)
        )
        XCTAssertEqual(decoded.crossSessionAttribution, attribution)
        XCTAssertEqual(decoded.toItem().crossSessionAttribution, attribution)
    }

    func testPersistedItemWrittenBeforeMonitoringDecodesWithNilAttribution() throws {
        let legacy = """
        {"id":"\(UUID().uuidString)","timestamp":0,"kind":"user","text":"hello","sequenceIndex":1}
        """
        let decoded = try JSONDecoder().decode(AgentChatItemPersist.self, from: Data(legacy.utf8))
        XCTAssertNil(decoded.crossSessionAttribution)
        XCTAssertNil(decoded.toItem().crossSessionAttribution)
    }

    // MARK: - Transcript carriers

    func testTranscriptActivityCarrierPreservesAttribution() throws {
        let activity = AgentTranscriptActivity(from: attributedUserItem())
        XCTAssertEqual(activity.crossSessionAttribution, attribution)
        XCTAssertEqual(activity.toItem().crossSessionAttribution, attribution)

        let decoded = try JSONDecoder().decode(
            AgentTranscriptActivity.self,
            from: JSONEncoder().encode(activity)
        )
        XCTAssertEqual(decoded.crossSessionAttribution, attribution)
    }

    func testRequestAnchorPreservesAttribution() throws {
        let anchor = AgentTranscriptRequestAnchor(from: attributedUserItem())
        XCTAssertEqual(anchor.crossSessionAttribution, attribution)
        XCTAssertEqual(anchor.toItem().crossSessionAttribution, attribution)

        let decoded = try JSONDecoder().decode(
            AgentTranscriptRequestAnchor.self,
            from: JSONEncoder().encode(anchor)
        )
        XCTAssertEqual(decoded.crossSessionAttribution, attribution)
    }

    func testExternalInputSurvivesCanonicalAndLegacyCarriers() throws {
        let metadata = AgentExternalInputMetadata(origin: .externalClient, clientLabel: "Raycast", context: "note <x>")
        let item = AgentChatItem.user("body", sequenceIndex: 7, externalInputMetadata: metadata, dispatchedProviderText: "prepared")
        let transcript = AgentTranscriptIO.buildTranscript(from: [item, .assistant("done", sequenceIndex: 8)])
        let decoded = try JSONDecoder().decode(AgentTranscript.self, from: JSONEncoder().encode(transcript))
        let rows = try [
            item.replacingID(UUID()),
            JSONDecoder().decode(AgentChatItem.self, from: JSONEncoder().encode(item)),
            JSONDecoder().decode(AgentChatItemPersist.self, from: JSONEncoder().encode(AgentChatItemPersist(from: item))).toItem(),
            JSONDecoder().decode(AgentTranscriptActivity.self, from: JSONEncoder().encode(AgentTranscriptActivity(from: item))).toItem(),
            XCTUnwrap(AgentTranscriptIO.flattenFullTranscript(decoded).first { $0.kind == .user })
        ]
        for row in rows {
            XCTAssertEqual(row.externalInputMetadata, metadata)
            XCTAssertTrue(row.hasNonLocalProvenance)
            XCTAssertNil(row.userInputOrigin)
            XCTAssertEqual(row.text, "body")
        }
        XCTAssertEqual(rows[0].dispatchedProviderText, "prepared")
        XCTAssertEqual(rows[1].dispatchedProviderText, "prepared")
        XCTAssertEqual(rows[2].dispatchedProviderText, "prepared")
        // Canonical carriers keep provenance, not a duplicate augmented provider prompt.
        // Cold interrupted replay must drop these rows rather than replay their display text.
        XCTAssertNil(rows[3].dispatchedProviderText)
        XCTAssertNil(rows[4].dispatchedProviderText)
        for tier in [AgentTranscriptRetentionTier.condensed, .summary, .archived] {
            var retained = decoded
            retained.turns[0].retentionTier = tier
            let compacted = AgentTranscriptCompactor.compact(retained)
            let roundTrip = try JSONDecoder().decode(AgentTranscript.self, from: JSONEncoder().encode(compacted))
            let projection = AgentTranscriptProjectionBuilder.build(from: roundTrip)
            let restored = try XCTUnwrap((projection.workingRows + projection.archivedRows).first { $0.kind == .user })
            XCTAssertEqual(restored.externalInputMetadata, metadata)
            XCTAssertTrue(restored.hasNonLocalProvenance)
        }
    }

    func testExternalReadProvenanceSurvivesCanonicalRetentionAndReload() throws {
        let cases: [(AgentExternalInputMetadata, AgentSessionLinkTranscriptExternalSource, Bool, String?)] = [
            (.init(origin: .externalClient, clientLabel: "Unverified label", context: "password=fixture ~/note"), .localClient, false, "password=[redacted] ~/note"),
            (.init(origin: .externalClient), .localClient, false, nil),
            (.init(origin: .agentsMap, clientLabel: "Agents Map"), .localClient, false, nil),
            (.init(origin: .connectedAgentsMap, clientLabel: "Agents Map"), .agentsMap, true, nil),
            (.init(origin: .mcpResident, clientLabel: "MCP client"), .mcpClient, false, nil),
            (.init(origin: .unknownExternal), .externalClient, false, nil)
        ]
        for (metadata, source, verified, context) in cases {
            let user = AgentChatItem.user("body", sequenceIndex: 0, externalInputMetadata: metadata)
            let transcript = AgentTranscriptIO.buildTranscript(from: [user, .assistant("done", sequenceIndex: 1)])
            var rows = [user]
            for tier in [AgentTranscriptRetentionTier.full, .condensed, .summary, .archived] {
                var retained = transcript
                retained.turns[0].retentionTier = tier
                let compacted = AgentTranscriptCompactor.compact(retained)
                let restored = try JSONDecoder().decode(AgentTranscript.self, from: JSONEncoder().encode(compacted))
                let flattened = AgentTranscriptIO.flattenFullTranscript(restored)
                try rows.append(XCTUnwrap(flattened.first { $0.kind == .user }))
            }
            for row in rows {
                let item = try XCTUnwrap(AgentSessionLinkTranscriptSanitizer.sanitize(row: row))
                XCTAssertEqual(item.role, .user)
                XCTAssertEqual(item.text, "body")
                XCTAssertEqual(item.externalSource, source)
                XCTAssertEqual(item.externalSource?.isVerified, verified)
                XCTAssertEqual(item.externalContext, context)
                XCTAssertNil(item.crossSessionOrigin)
            }
        }
    }

    func testMalformedExternalMetadataNeverFallsBackToLocalInput() throws {
        let json = """
        {"id":"\(UUID().uuidString)","timestamp":0,"kind":"user","text":"hello","sequenceIndex":1,"externalInputMetadata":{"origin":77,"clientLabel":"bad\\nlabel","context":"valid <ref>"}}
        """
        let row = try JSONDecoder().decode(AgentChatItem.self, from: Data(json.utf8))
        XCTAssertEqual(row.externalInputMetadata, .init(origin: .unknownExternal, context: "valid <ref>"))
        XCTAssertNil(row.externalInputMetadata?.requestId)
        XCTAssertTrue(row.hasNonLocalProvenance)
        XCTAssertNil(row.userInputOrigin)
    }

    func testExternalMetadataRequestIdRoundTripsAndDecodesBackwardsCompatibly() throws {
        let requestID = UUID()
        let withRequestID = AgentExternalInputMetadata(
            origin: .connectedAgentsMap, clientLabel: "Agents Map", requestId: requestID
        )
        let user = AgentChatItem.user("tracked send", sequenceIndex: 0, externalInputMetadata: withRequestID)
        let transcript = AgentTranscriptIO.buildTranscript(from: [user, .assistant("done", sequenceIndex: 1)])
        let encoded = try JSONEncoder().encode(transcript)
        let decoded = try JSONDecoder().decode(AgentTranscript.self, from: encoded)
        XCTAssertEqual(decoded.turns.first?.request?.id, user.id)
        XCTAssertEqual(decoded.turns.first?.request?.externalInputMetadata?.origin, .connectedAgentsMap)
        XCTAssertEqual(decoded.turns.first?.request?.externalInputMetadata?.requestId, requestID)

        for tier in [AgentTranscriptRetentionTier.condensed, .summary, .archived] {
            var retained = decoded
            retained.turns[0].retentionTier = tier
            let compacted = AgentTranscriptCompactor.compact(retained)
            let roundTrip = try JSONDecoder().decode(AgentTranscript.self, from: JSONEncoder().encode(compacted))
            XCTAssertEqual(roundTrip.turns.first?.request?.externalInputMetadata?.requestId, requestID)
        }

        // Legacy payload without requestId decodes cleanly with nil requestId, and malformed requestId does not erase provenance.
        let legacyJSON = Data(#"{"origin":"agentsMap","clientLabel":"Agents Map"}"#.utf8)
        let legacyDecoded = try JSONDecoder().decode(AgentExternalInputMetadata.self, from: legacyJSON)
        XCTAssertEqual(legacyDecoded, .init(origin: .agentsMap, clientLabel: "Agents Map"))
        XCTAssertNil(legacyDecoded.requestId)
        let legacyReencoded = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(legacyDecoded)) as? [String: Any])
        XCTAssertNil(legacyReencoded["requestId"])

        let badRequestIDJSON = Data(#"{"origin":"agentsMap","clientLabel":"Agents Map","requestId":"not-a-uuid"}"#.utf8)
        let badDecoded = try JSONDecoder().decode(AgentExternalInputMetadata.self, from: badRequestIDJSON)
        XCTAssertEqual(badDecoded.origin, .agentsMap)
        XCTAssertNil(badDecoded.requestId)
    }

    // MARK: - Whole-transcript reconstruction

    /// The end-to-end path that matters: items → canonical transcript → flattened rows. The user row
    /// is rebuilt from its request anchor here, which is precisely where an anchor-only field gap
    /// would drop the badge.
    func testAttributionSurvivesCanonicalTranscriptReconstruction() {
        let items = [
            attributedUserItem(),
            AgentChatItem.assistant("Rerunning now.", sequenceIndex: 8)
        ]
        let transcript = AgentTranscriptIO.buildTranscript(from: items)
        let rows = AgentTranscriptIO.flattenFullTranscript(transcript)
        let userRow = rows.first { $0.kind == .user }
        XCTAssertEqual(userRow?.crossSessionAttribution, attribution)
    }

    /// The monitor projection an observer reads is built from the same canonical rows, so a
    /// previously delivered cross-session row must still be classifiable by its reader.
    func testCanonicalMonitorProjectionRetainsAttributionForOriginClassification() throws {
        let items = [
            attributedUserItem(),
            AgentChatItem.assistant("Rerunning now.", sequenceIndex: 8)
        ]
        let transcript = AgentTranscriptIO.buildTranscript(from: items)
        let canonical = AgentSessionLinkCanonicalTranscript.make(
            from: transcript,
            sourceItemsRevision: 1
        )
        let candidateRow = canonical.rows.first { $0.kind == .user }
        let userRow = try XCTUnwrap(candidateRow, "expected a canonical user row")
        XCTAssertEqual(userRow.crossSessionAttribution, attribution)
        XCTAssertEqual(
            AgentSessionLinkTranscriptSanitizer.crossSessionOrigin(
                for: userRow,
                readerSessionID: attribution.sourceSessionID
            ),
            .thisSession
        )
        XCTAssertEqual(
            AgentSessionLinkTranscriptSanitizer.crossSessionOrigin(
                for: userRow,
                readerSessionID: UUID()
            ),
            .otherSession
        )
    }
}
