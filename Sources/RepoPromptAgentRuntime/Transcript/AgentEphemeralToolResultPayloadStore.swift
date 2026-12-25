import Foundation

package struct AgentEphemeralToolResultPayloadStore: Equatable {
    package var payloadByItemID: [UUID: String] = [:]
    package var revisionByItemID: [UUID: Int] = [:]
    package var nextRevision: Int = 1
    /// Tool results that changed since the last read. A check reads the whole output, and one event
    /// can change the same result twice, so only the newest is checked, when its payload is needed.
    private var unchecked: [UUID: AgentChatItem] = [:]

    package init(
        payloadByItemID: [UUID: String] = [:],
        revisionByItemID: [UUID: Int] = [:],
        nextRevision: Int = 1
    ) {
        self.payloadByItemID = payloadByItemID
        self.revisionByItemID = revisionByItemID
        self.nextRevision = nextRevision
    }

    package mutating func replaceMap(_ payloadByItemID: [UUID: String], liveItemIDs: Set<UUID>) {
        unchecked = [:]
        let filteredPayloadByItemID = payloadByItemID.filter { itemID, payload in
            liveItemIDs.contains(itemID) && !payload.isEmpty
        }
        let previousPayloadByItemID = self.payloadByItemID
        self.payloadByItemID = filteredPayloadByItemID
        for itemID in Set(previousPayloadByItemID.keys).union(filteredPayloadByItemID.keys) {
            guard previousPayloadByItemID[itemID] != filteredPayloadByItemID[itemID] else { continue }
            if filteredPayloadByItemID[itemID] != nil {
                revisionByItemID[itemID] = consumeNextRevision()
            } else {
                revisionByItemID.removeValue(forKey: itemID)
            }
        }
        pruneRevisions(liveItemIDs: liveItemIDs)
    }

    package mutating func setPayload(_ payload: String?, for itemID: UUID) {
        unchecked[itemID] = nil
        let retainedPayload = payload.flatMap { $0.isEmpty ? nil : $0 }
        let previousPayload = payloadByItemID[itemID]
        guard previousPayload != retainedPayload else { return }
        if let retainedPayload {
            payloadByItemID[itemID] = retainedPayload
            revisionByItemID[itemID] = consumeNextRevision()
        } else {
            payloadByItemID.removeValue(forKey: itemID)
            revisionByItemID.removeValue(forKey: itemID)
        }
    }

    package mutating func refresh(for item: AgentChatItem) {
        if item.kind == .toolResult {
            unchecked[item.id] = item
        } else {
            setPayload(nil, for: item.id)
        }
    }

    /// Every reader calls this first.
    package mutating func checkChangedResults() {
        guard !unchecked.isEmpty else { return }
        let changed = unchecked
        unchecked = [:]
        for item in changed.values {
            setPayload(AgentToolResultPersistencePolicy.retainedEphemeralRawPayload(for: item), for: item.id)
        }
    }

    package mutating func pruneRevisions(liveItemIDs: Set<UUID>) {
        revisionByItemID = revisionByItemID.filter {
            liveItemIDs.contains($0.key) && payloadByItemID[$0.key] != nil
        }
    }

    private mutating func consumeNextRevision() -> Int {
        let revision = nextRevision
        nextRevision &+= 1
        return revision
    }
}
