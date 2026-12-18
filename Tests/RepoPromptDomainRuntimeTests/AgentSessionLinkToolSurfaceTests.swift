import Foundation
import MCP
@testable import RepoPromptDomainRuntime
import XCTest

final class AgentSessionLinkToolSurfaceTests: XCTestCase {
    func testExactLinkRolesAndLegacyDefaultPreserveFullDefinitionBytes() throws {
        let full = try XCTUnwrap(MCPDomainCanonicalToolDefinitions.definition(named: MCPWindowToolName.agentSessionLink))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        for (anyLink, outbound, expected) in [
            (false, false, AgentSessionLinkToolSurface.full),
            (true, false, .overseenOnly),
            (true, true, .full)
        ] {
            let surface = AgentSessionLinkToolSurface(hasAnyActiveLink: anyLink, hasActiveOutboundLink: outbound)
            XCTAssertEqual(surface, expected)
            if expected == .full {
                XCTAssertEqual(try encoder.encode(surface.project(full)), try encoder.encode(full))
            }
        }
    }

    func testReducedDefinitionRetainsCreationFieldsTypesAndOnlyOfferedTags() throws {
        let full = try XCTUnwrap(MCPDomainCanonicalToolDefinitions.definition(named: MCPWindowToolName.agentSessionLink))
        let reduced = AgentSessionLinkToolSurface.overseenOnly.project(full)
        XCTAssertEqual(reduced.description, "Declare a dependency, create a lane, or contact a linked overseer: request_attention for a textless ping; message_overseer for substantive updates or requests. Avoid duplicate pings and acknowledgement loops. Neither grants authority.")
        XCTAssertEqual(reduced.annotations, full.annotations)
        XCTAssertEqual(reduced.isEnabledByDefault, full.isEnabledByDefault)
        let properties = try XCTUnwrap(reduced.inputSchema.objectValue?["properties"]?.objectValue)
        let fullProperties = try XCTUnwrap(full.inputSchema.objectValue?["properties"]?.objectValue)
        let offered: Set = ["set_waiting_on", "request_attention", "message_overseer", "create_lane"]
        XCTAssertEqual(Set(properties["op"]?.objectValue?["enum"]?.arrayValue?.compactMap(\.stringValue) ?? []), offered)
        XCTAssertEqual(Set(properties.keys), [
            "op", "summary", "clear", "observer_session_id", "idempotency_key", "role", "model_id",
            "session_name", "workspace", "message", "workflow_id", "workflow_name"
        ])
        let canonicalOfferedFields = Set(fullProperties.compactMap { name, field -> String? in
            guard let description = field.objectValue?["description"]?.stringValue,
                  description.hasPrefix("["), let end = description.firstIndex(of: "]")
            else { return nil }
            let tags = description.dropFirst().prefix(upTo: end).split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) }
            return Set(tags).isDisjoint(with: offered) ? nil : name
        }).union(["op", "model_id"])
        XCTAssertEqual(Set(properties.keys), canonicalOfferedFields, "new canonical fields for offered ops must not silently disappear")
        for (name, field) in properties {
            var projected = try XCTUnwrap(field.objectValue)
            var canonical = try XCTUnwrap(fullProperties[name]?.objectValue)
            let description = projected.removeValue(forKey: "description")?.stringValue
            canonical.removeValue(forKey: "description")
            if name == "op" {
                projected.removeValue(forKey: "enum")
                canonical.removeValue(forKey: "enum")
            }
            XCTAssertEqual(projected, canonical, "\(name): all non-prose field attributes must derive from full")
            if let description, description.hasPrefix("["), let end = description.firstIndex(of: "]") {
                let tags = description.dropFirst().prefix(upTo: end).split(separator: ",")
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                XCTAssertFalse(tags.isEmpty, name)
                XCTAssertTrue(Set(tags).isSubset(of: offered), "\(name): \(description)")
            }
        }
        XCTAssertEqual(reduced.inputSchema.objectValue?["required"], full.inputSchema.objectValue?["required"])
        XCTAssertFalse(properties["clear"]?.objectValue?["description"]?.stringValue?.contains("snooze") == true)
        XCTAssertEqual(AgentSessionLinkToolSurface.overseenOnly.project(reduced), reduced, "projection is idempotent")
    }

    func testHostProjectionDoesNotChangeGrantRoleOrDisableAdmission() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("surface-policy-\(UUID().uuidString)")
        let runtime = MCPDomainRuntime(configuration: .init(
            mode: .standalone, profileIdentifier: "surface-policy-test", storageDirectory: directory,
            eventDirectory: directory, temporaryDirectory: directory, externalReloadInterval: nil
        ))
        try await runtime.start()
        let name = MCPWindowToolName.agentSessionLink
        let full = try XCTUnwrap(MCPDomainCanonicalToolDefinitions.definition(named: name))
        _ = try await runtime.toolRegistry.register(
            registrationID: MCPDomainToolRegistrationID(), scope: .window(id: 1),
            bindings: [MCPDomainToolBinding(definition: full, operation: { _ in .null })]
        )
        // External/headless/static additional grants retain the full default. No new eligibility
        // decision is made here; the Agent transport alone supplies a reduced exact-link surface.
        let legacy = MCPDomainClientPolicySnapshot(
            restrictedToolNames: [], additionalToolNames: [name], role: .direct,
            allowsAgentExternalControlTools: false
        )
        let legacyCatalog = await runtime.domainHost.advertisedCatalog(.init(
            isGloballyEnabled: true, disabledToolNames: [], policy: legacy
        ))
        XCTAssertEqual(legacyCatalog.definitions, [full])
        let inbound = MCPDomainClientPolicySnapshot(
            restrictedToolNames: [name], additionalToolNames: [], role: .explore,
            allowsAgentExternalControlTools: false, hasExactAgentSessionLinkGrant: true
        )
        let catalog = await runtime.domainHost.advertisedCatalog(.init(
            isGloballyEnabled: true, disabledToolNames: [], policy: inbound, agentSessionLinkSurface: .overseenOnly
        ))
        XCTAssertEqual(catalog.definitions, [AgentSessionLinkToolSurface.overseenOnly.project(full)])
        try await runtime.domainHost.evaluateEarlyCallPolicy(toolName: name, policy: inbound)
        let admission = try await runtime.domainHost.evaluatePreAdmissionCallPolicy(toolName: name, policy: inbound)
        XCTAssertEqual(admission.admissionClass, .control)
        let disabled = await runtime.domainHost.advertisedCatalog(.init(
            isGloballyEnabled: true, disabledToolNames: [name], policy: inbound, agentSessionLinkSurface: .overseenOnly
        ))
        XCTAssertTrue(disabled.definitions.isEmpty)
        let globallyDisabled = await runtime.domainHost.advertisedCatalog(.init(
            isGloballyEnabled: false, disabledToolNames: [], policy: inbound, agentSessionLinkSurface: .overseenOnly
        ))
        XCTAssertTrue(globallyDisabled.definitions.isEmpty)
        let unlinkedExplore = MCPDomainClientPolicySnapshot(
            restrictedToolNames: [], additionalToolNames: [name], role: .explore, allowsAgentExternalControlTools: false
        )
        let hidden = await runtime.domainHost.advertisedCatalog(.init(
            isGloballyEnabled: true, disabledToolNames: [], policy: unlinkedExplore, agentSessionLinkSurface: .overseenOnly
        ))
        XCTAssertTrue(hidden.definitions.isEmpty, "projection cannot grant visibility")
        do {
            _ = try await runtime.domainHost.evaluatePreAdmissionCallPolicy(toolName: name, policy: unlinkedExplore)
            XCTFail("projection cannot grant execution")
        } catch let denial as MCPDomainCallPolicyDenial {
            XCTAssertEqual(denial, .roleUnavailable(toolName: name))
        }
    }

    func testRouteUnionSurfacesMatchPeerOnlyPureObserveAndInboundVariants() throws {
        let full = try XCTUnwrap(MCPDomainCanonicalToolDefinitions.definition(named: MCPWindowToolName.agentSessionLink))

        func opsAndFields(_ surface: AgentSessionLinkToolSurface) throws -> (ops: Set<String>, fields: Set<String>, viewDesc: String?, schemaDesc: String) {
            let projected = surface.project(full)
            XCTAssertEqual(surface.project(projected), projected, "projection must be idempotent")
            let schema = try XCTUnwrap(projected.inputSchema.objectValue)
            let properties = try XCTUnwrap(schema["properties"]?.objectValue)
            let ops = Set(properties["op"]?.objectValue?["enum"]?.arrayValue?.compactMap(\.stringValue) ?? [])
            return try (
                ops: ops,
                fields: Set(properties.keys),
                viewDesc: properties["view"]?.objectValue?["description"]?.stringValue,
                schemaDesc: XCTUnwrap(schema["description"]?.stringValue)
            )
        }

        // 1. Peer alone: message + list with required view="peers".
        let peerOnly = try opsAndFields(.peerOnly)
        XCTAssertEqual(peerOnly.ops, ["list", "message"])
        XCTAssertEqual(peerOnly.fields, ["op", "view", "cursor", "max_items", "session_id", "message"])
        XCTAssertTrue(peerOnly.viewDesc?.contains("Required") == true)
        XCTAssertTrue(peerOnly.schemaDesc.contains("view:\"peers\" (required)"))

        // 2. Pure Observe holder: outbound discovery/read/poll/wait/snooze + self declaration + peer ops (no manage, no create_lane).
        let pureObserve = try opsAndFields(.init(routes: [.outboundObserve, .peerCommunication]))
        XCTAssertEqual(pureObserve.ops, ["list", "poll", "wait", "read", "snooze_auto_wake", "set_waiting_on", "message"])
        XCTAssertFalse(pureObserve.ops.contains("create_lane"))
        XCTAssertFalse(pureObserve.ops.contains("send"))
        XCTAssertFalse(pureObserve.ops.contains("steer"))
        XCTAssertFalse(pureObserve.viewDesc?.contains("Required") == true)

        // 3. Inbound-only Observe: peer ops + inverse contact + set_waiting_on, NO create_lane.
        let inboundObserve = try opsAndFields(.init(routes: [.inboundObservation, .peerCommunication]))
        XCTAssertEqual(inboundObserve.ops, ["list", "message", "set_waiting_on", "request_attention", "message_overseer"])
        XCTAssertFalse(inboundObserve.ops.contains("create_lane"))
        XCTAssertTrue(inboundObserve.viewDesc?.contains("Required") == true)

        // 4. Inbound-only Manage: existing 4 overseen ops + peer ops.
        let inboundManage = try opsAndFields(.init(routes: [.inboundObservation, .laneCreation, .peerCommunication]))
        XCTAssertEqual(inboundManage.ops, ["list", "message", "set_waiting_on", "request_attention", "message_overseer", "create_lane"])
        XCTAssertTrue(inboundManage.viewDesc?.contains("Required") == true)

        // 5. Restricted legacy inbound (no peer communication): exact 4 legacy ops, no view/message.
        let legacyInbound = try opsAndFields(.overseenOnly)
        XCTAssertEqual(legacyInbound.ops, ["set_waiting_on", "request_attention", "message_overseer", "create_lane"])
        XCTAssertFalse(legacyInbound.fields.contains("view"))

        // 6. Restricted legacy outbound (.version1 / poll-only): retains legacy outbound ops WITHOUT message or view="peers".
        let restrictedOutbound = try opsAndFields(.init(routes: [.outboundRestricted]))
        XCTAssertFalse(restrictedOutbound.ops.contains("message"))
        XCTAssertFalse(restrictedOutbound.fields.contains("view"))
        XCTAssertTrue(restrictedOutbound.ops.contains("list"))
        XCTAssertTrue(restrictedOutbound.ops.contains("send"))
        XCTAssertFalse(restrictedOutbound.schemaDesc.contains("view"))

        // 7. Restricted legacy outbound + separate standard peer communication: gains message + optional view="peers".
        let restrictedPlusPeer = try opsAndFields(.init(routes: [.outboundRestricted, .peerCommunication]))
        XCTAssertTrue(restrictedPlusPeer.ops.contains("message"))
        XCTAssertTrue(restrictedPlusPeer.fields.contains("view"))
        XCTAssertFalse(restrictedPlusPeer.viewDesc?.contains("Required") == true)
    }
}
