import Foundation
import MCP

@MainActor
enum AgentInspectionPresence {
    static func project(
        _ value: Value,
        lookup: @MainActor (UUID) -> String? = { WindowOperatorPresence.lookup(sessionID: $0)?.state }
    ) -> Value {
        @MainActor func row(_ value: Value) -> Value {
            guard var object = value.objectValue,
                  object["is_live"]?.boolValue != false,
                  object["status"]?.stringValue != "expired",
                  let raw = object["session_id"]?.stringValue,
                  let id = UUID(uuidString: raw), let state = lookup(id)
            else { return value }
            object["operator_presence"] = .object(["state": .string(state)])
            return .object(object)
        }

        // Wait-any can carry both a representative snapshot and individual rows.
        let result = row(value)
        guard var object = result.objectValue else { return result }
        for key in ["sessions", "snapshots"] {
            if let rows = object[key]?.arrayValue {
                object[key] = .array(rows.map { row($0) })
            }
        }
        return .object(object)
    }
}
