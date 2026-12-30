import Foundation

/// Independent of connected Map control. Retry is a lookup, never permission to execute again.
public enum ExternalSessionCreation {
    package static let method = "repoprompt/external-client/create-session"
    typealias Wire = AgentsMapDirectSend

    // swiftformat:disable:next redundantSendable
    package struct Request: Codable, Hashable, Sendable {
        let version: Int
        let op: String
        package let key: UUID
        package let workspaceID: UUID?
        package let folder: String?
        package let openWorkspace: Bool
        package let name: String?
        package let modelID: String?
        package let effort: String?
        package let message: String?
        package let retry: Bool

        enum CodingKeys: String, CodingKey, CaseIterable {
            case version, op, folder, message, retry
            case key = "idempotency_key"
            case workspaceID = "workspace_id"
            case openWorkspace = "open_workspace"
            case name = "session_name"
            case modelID = "model_id"
            case effort = "reasoning_effort"
        }

        package init(from decoder: any Decoder) throws {
            let box = try decoder.strictContainer(CodingKeys.self)
            version = try box.decode(Int.self, forKey: .version)
            guard version == 1 else { throw Wire.ValidationError.unsupportedVersion }
            op = try box.decode(String.self, forKey: .op)
            guard op == "create_session", box.contains(.workspaceID) != box.contains(.folder) else {
                throw Wire.ValidationError.invalidRequest
            }
            func string(_ field: CodingKeys) throws -> String? {
                guard box.contains(field) else { return nil }
                let value = try box.decode(String.self, forKey: field)
                guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      !value.utf8.contains(0) else { throw Wire.ValidationError.invalidRequest }
                return value
            }
            key = try box.decode(UUID.self, forKey: .key)
            workspaceID = try box.contains(.workspaceID) ? box.decode(UUID.self, forKey: .workspaceID) : nil
            folder = try string(.folder)
            name = try string(.name)
            modelID = try string(.modelID)
            effort = try string(.effort)
            message = try string(.message)
            openWorkspace = try box.contains(.openWorkspace) && box.decode(Bool.self, forKey: .openWorkspace)
            retry = try box.contains(.retry) && box.decode(Bool.self, forKey: .retry)
            guard folder?.hasPrefix("/") != false, (message?.utf8.count ?? 0) <= Wire.maximumTextBytes,
                  try (JSONEncoder().encode(self)).count <= Wire.maximumRequestBytes
            else {
                throw Wire.ValidationError.invalidRequest
            }
        }
    }

    public struct Result: Codable, Hashable, Sendable {
        // swiftformat:disable:next redundantSendable
        package enum Status: String, Codable, Sendable { case created, partial, refused, unknown }
        // swiftformat:disable:next redundantSendable
        package enum Delivery: String, Codable, Sendable {
            case sent, queued
            case notSent = "not_sent"
            case unknown = "outcome_unknown"
        }

        package let version: Int
        let op: String
        package let key: UUID?
        package let status: Status
        package let workspaceID: UUID?
        package let sessionID: UUID?
        package let deepLink: URL?
        package let readiness: AgentsMapDirectSend.Status?
        package let target: AgentsMapDirectSend.Target?
        package let delivery: Delivery?
        package let reason: AgentsMapDirectSend.Reason?

        enum CodingKeys: String, CodingKey, CaseIterable {
            case version, op, status, readiness, target, delivery, reason
            case key = "idempotency_key"
            case workspaceID = "workspace_id"
            case sessionID = "session_id"
            case deepLink = "deep_link"
        }

        package init(
            key: UUID?, status: Status, workspaceID: UUID? = nil, sessionID: UUID? = nil, deepLink: URL? = nil,
            readiness: AgentsMapDirectSend.Status? = nil, target: AgentsMapDirectSend.Target? = nil,
            delivery: Delivery? = nil, reason: AgentsMapDirectSend.Reason? = nil
        ) {
            version = 1
            op = "create_session"
            self.key = key
            self.status = status == .refused && reason?.acceptanceUnknown == true ? .unknown : status
            self.workspaceID = workspaceID
            self.sessionID = sessionID
            self.deepLink = deepLink
            self.readiness = readiness
            self.target = target
            self.delivery = delivery
            self.reason = reason
        }

        package static func isResident(_ readiness: AgentsMapDirectSend.Status) -> Bool {
            readiness == .ready || readiness == .busy || readiness == .needsApproval
        }

        package func matches(_ request: Request) -> Bool {
            guard version == 1, key == request.key else { return false }
            if status == .refused || status == .unknown {
                return reason?.acceptanceUnknown == (status == .unknown) && sessionID == nil && deepLink == nil && target == nil && delivery == nil && readiness == nil
            }
            guard let workspaceID, let sessionID, let deepLink, let readiness,
                  request.workspaceID.map({ $0 == workspaceID }) != false,
                  (request.message == nil) == (delivery == nil),
                  let link = URLComponents(url: deepLink, resolvingAgainstBaseURL: false),
                  link.scheme == MCPFilesystemIdentity.current.urlScheme, link.host == "agent", link.path == "/session",
                  link.queryItems == [
                      URLQueryItem(name: "workspace_id", value: workspaceID.uuidString),
                      URLQueryItem(name: "session_id", value: sessionID.uuidString)
                  ],
                  link.fragment == nil, link.user == nil, link.password == nil, link.port == nil else { return false }
            if let target, target.workspaceID != workspaceID || target.sessionID != sessionID { return false }
            guard Self.isResident(readiness) else {
                return status == .partial && reason != nil && (readiness == .closedOrMissing || readiness == .error)
            }
            guard target != nil else { return false }
            if status == .partial { return reason != nil }
            return reason == nil && (delivery == .sent || delivery == .queued || delivery == nil)
        }
    }
}
