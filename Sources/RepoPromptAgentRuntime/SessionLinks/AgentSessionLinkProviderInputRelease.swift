import Foundation
import RepoPromptDomainRuntime

package enum OperatorPresenceState: String, Codable {
    case here, away

    package func prefixing(_ text: String) -> String {
        #"<operator_presence state="\#(rawValue)" />"# + "\n" + text
    }
}

/// One immutable announcement. Its ID is also the ID of the transcript row that records it.
package struct OperatorPresenceAnnouncement: Codable, Equatable {
    package enum Origin: Codable, Equatable {
        case window
        case global
        case inactivity(minutes: Int)
    }

    package static let inactivityMinutes = [5, 10, 15, 25, 45, 60]
    package static let receiptText = "Operator presence was announced."

    package let id: UUID
    package let state: OperatorPresenceState
    package let origin: Origin

    package init(id: UUID = UUID(), state: OperatorPresenceState, origin: Origin) {
        self.id = id
        self.state = state
        self.origin = origin
    }

    /// Nil when persisted metadata does not describe an announcement this app can make.
    package var receiptLabel: String? {
        guard case let .inactivity(minutes) = origin else { return state == .here ? "Here · Announced" : "Away · Announced" }
        guard state == .away, Self.inactivityMinutes.contains(minutes) else { return nil }
        return "Away · Inactive for \(minutes) min"
    }

    fileprivate var tag: String {
        let detail = switch origin {
        case .window: #"scope="window""#
        case .global: #"scope="global""#
        case let .inactivity(minutes): #"reason="inactivity" idle_minutes="\#(minutes)""#
        }
        return #"<operator_presence state="\#(state.rawValue)" announced="true" \#(detail) />"#
    }
}

/// Proof is not release: callers must complete their existing stop/route fences after the await,
/// then synchronously obtain this typed handoff and invoke the provider without an app-owned hop.
@MainActor
package enum AgentSessionLinkProviderInputRelease {
    package struct QuietOffer {
        package let wakeID: UUID
        package let owner: AgentRunOwnership
        package let producer: AgentSessionLinkPromptDispatchID?
        package let runID: UUID
        package let connectionID: UUID
        package let provider: AgentSessionLinkPromptProviderContext
        package let endpoint: DomainAgentSessionLinkEndpointIdentity
        package let catalogIsCurrent: AgentDispatchCondition

        package init(
            wakeID: UUID, owner: AgentRunOwnership, producer: AgentSessionLinkPromptDispatchID?, runID: UUID, connectionID: UUID,
            provider: AgentSessionLinkPromptProviderContext, endpoint: DomainAgentSessionLinkEndpointIdentity,
            catalogIsCurrent: @escaping AgentDispatchCondition
        ) {
            self.wakeID = wakeID
            self.owner = owner
            self.producer = producer
            self.runID = runID
            self.connectionID = connectionID
            self.provider = provider
            self.endpoint = endpoint
            self.catalogIsCurrent = catalogIsCurrent
        }
    }

    package struct Proof {
        package var quietOffer: QuietOffer?
        package let claim: AgentSessionLinkOutboundPromptClaim?
        /// Legacy Bool fallback only for unit tests that supply a Bool `readProof` closure.
        fileprivate let legacyReadAuthorized: Bool
        fileprivate let enforcesMembershipProof: Bool
        fileprivate let readAuthorizations: [DomainAgentSessionLinkCommitAuthorization]?
        fileprivate let managedAuthorizations: [DomainAgentSessionManagedObservationRequirement: DomainAgentSessionLinkCommitAuthorization]?
        fileprivate let messageProof: DomainAgentSessionLinkMessageProof?
        fileprivate let membershipProof: DomainAgentSessionLinkMembershipProof?

        package var routineQuietMode: AgentQuietCheckInMode? {
            quietOffer?.producer != nil ? quietOffer?.provider.quietMode : claim?.routineQuietMode
        }

        package func replacingClaim(_ replacement: AgentSessionLinkOutboundPromptClaim?) -> Proof {
            let sameLocalInput = replacement?.localInput == claim?.localInput
            let sameMembership = replacement?.membership == claim?.membership
            return Proof(
                quietOffer: replacement == claim ? quietOffer : nil,
                claim: replacement,
                legacyReadAuthorized: legacyReadAuthorized && sameLocalInput,
                enforcesMembershipProof: enforcesMembershipProof,
                readAuthorizations: sameLocalInput ? readAuthorizations : nil,
                managedAuthorizations: managedAuthorizations,
                messageProof: replacement?.overseerMessage == claim?.overseerMessage ? messageProof : nil,
                membershipProof: sameMembership ? membershipProof : nil
            )
        }

        fileprivate func resolvedManagedAuthorizations(
            for candidate: AgentSessionLinkOutboundPromptClaim
        ) -> [DomainAgentSessionLinkCommitAuthorization]? {
            guard !candidate.managedMetadataRequirements.isEmpty else { return [] }
            guard !Task.isCancelled, let managedAuthorizations else { return nil }
            var result: [DomainAgentSessionLinkCommitAuthorization] = []
            result.reserveCapacity(candidate.managedMetadataRequirements.count)
            for requirement in candidate.managedMetadataRequirements {
                guard let authorization = managedAuthorizations[requirement] else { return nil }
                let lease = authorization.lease
                guard lease.observer == candidate.observerEndpoint,
                      lease.target == requirement.target,
                      lease.linkID == requirement.reference.linkID,
                      lease.linkGeneration == requirement.reference.generation,
                      lease.capability == .manage else { return nil }
                result.append(authorization)
            }
            return result
        }

        fileprivate func resolvedMembershipProof(
            for candidate: AgentSessionLinkOutboundPromptClaim,
            stillAuthorized: (AgentSessionLinkOutboundPromptClaim.MembershipComponent) -> Bool
        ) -> (required: Bool, proof: DomainAgentSessionLinkMembershipProof?) {
            guard let membership = candidate.membership, membership.kind == .inventory else {
                return (false, nil)
            }
            guard !Task.isCancelled, stillAuthorized(membership) else {
                return (true, nil)
            }
            let mustProve = enforcesMembershipProof || membership.hasConnections || membershipProof != nil
            guard mustProve else {
                return (false, nil)
            }
            guard let membershipProof,
                  let observerEndpoint = candidate.observerEndpoint,
                  membershipProof.endpoint == observerEndpoint,
                  membershipProof.communicationRevision == membership.communicationRevision,
                  membershipProof.outboundLinkSetRevision == membership.linkSetRevision,
                  membershipProof.requiresConnections == membership.hasConnections,
                  membershipProof.requiresOutbound == membership.hasOutboundLinks,
                  Set(membership.renderedPeerSessionIDs).isSubset(of: Set(membershipProof.renderedPeerSessionIDs)),
                  Set(membership.renderedOutboundReferences).isSubset(of: Set(membershipProof.renderedOutboundReferences))
            else {
                return (true, nil)
            }
            return (true, membershipProof)
        }

        fileprivate func resolvedMessageProof(
            for candidate: AgentSessionLinkOutboundPromptClaim,
            allowed: Bool,
            stillAuthorized: (AgentSessionLinkOutboundPromptClaim.OverseerMessageComponent) -> Bool
        ) -> (required: Bool, proof: DomainAgentSessionLinkMessageProof?) {
            guard let message = candidate.overseerMessage else { return (false, nil) }
            guard !Task.isCancelled,
                  allowed,
                  let messageProof,
                  claim?.overseerMessage == message,
                  candidate.observerEndpoint == message.observerEndpoint,
                  messageProof.matches(
                      reference: message.reference,
                      recipient: message.observerEndpoint,
                      source: message.sourceEndpoint,
                      direction: message.proofDirection,
                      membershipGeneration: message.membershipGeneration
                  ),
                  stillAuthorized(message),
                  !Task.isCancelled
            else {
                return (true, nil)
            }
            return (true, messageProof)
        }

        fileprivate func resolvedReadAuthorizations(
            for candidate: AgentSessionLinkOutboundPromptClaim
        ) -> (permitted: Bool, authorizations: [DomainAgentSessionLinkCommitAuthorization]) {
            guard let decoration = candidate.localInput else { return (true, []) }
            guard !Task.isCancelled, candidate == claim else { return (false, []) }
            if let readAuthorizations {
                guard let observer = candidate.observerEndpoint else { return (false, []) }
                let expected = Set(decoration.requirements.map {
                    DomainAgentSessionReadDisclosureRequirement(
                        observer: observer,
                        target: $0.offer.range.target,
                        reference: $0.offer.range.reference
                    )
                })
                let provided = Set(readAuthorizations.map {
                    DomainAgentSessionReadDisclosureRequirement(
                        observer: $0.lease.observer,
                        target: $0.lease.target,
                        reference: .init(linkID: $0.lease.linkID, generation: $0.lease.linkGeneration)
                    )
                })
                guard expected.isSubset(of: provided),
                      readAuthorizations.allSatisfy({ $0.lease.capability == .read })
                else { return (false, []) }
                return (true, readAuthorizations)
            }
            return (legacyReadAuthorized, [])
        }

        fileprivate func permitsManagedMetadata(
            _ candidate: AgentSessionLinkOutboundPromptClaim
        ) -> Bool {
            guard !candidate.managedMetadataRequirements.isEmpty else { return true }
            guard let managed = resolvedManagedAuthorizations(for: candidate) else { return false }
            return (try? DomainAgentSessionLinkHandoffProof.withValidatedProofs(
                message: nil,
                membership: nil,
                commitAuthorizations: managed
            ) { true }) == true
        }

        /// Synchronously revalidates the entire proof set together under deduplicated, stably ordered
        /// nonrecursive locks, running `body` while all required fences/consents/elevations are held.
        fileprivate func withValidatedClaim<T>(
            _ candidate: AgentSessionLinkOutboundPromptClaim,
            includeMessage: Bool,
            includeRead: Bool,
            allowsOverseerMessages: Bool,
            isOverseerMessageStillAuthorized: (AgentSessionLinkOutboundPromptClaim.OverseerMessageComponent) -> Bool,
            isMembershipStillAuthorized: (AgentSessionLinkOutboundPromptClaim.MembershipComponent) -> Bool,
            _ body: () -> T?
        ) -> T? {
            guard !Task.isCancelled else { return nil }
            guard let managed = resolvedManagedAuthorizations(for: candidate) else { return nil }
            let membershipResolution = resolvedMembershipProof(
                for: candidate,
                stillAuthorized: isMembershipStillAuthorized
            )
            if membershipResolution.required, membershipResolution.proof == nil {
                return nil
            }
            var messageToValidate: DomainAgentSessionLinkMessageProof?
            if includeMessage {
                let messageResolution = resolvedMessageProof(
                    for: candidate,
                    allowed: allowsOverseerMessages,
                    stillAuthorized: isOverseerMessageStillAuthorized
                )
                if messageResolution.required, messageResolution.proof == nil {
                    return nil
                }
                messageToValidate = messageResolution.proof
            }
            var allCommitAuthorizations = managed
            if includeRead {
                let readResolution = resolvedReadAuthorizations(for: candidate)
                guard readResolution.permitted else { return nil }
                allCommitAuthorizations.append(contentsOf: readResolution.authorizations)
            }
            if messageToValidate == nil, membershipResolution.proof == nil, allCommitAuthorizations.isEmpty {
                return body()
            }
            return (try? DomainAgentSessionLinkHandoffProof.withValidatedProofs(
                message: messageToValidate,
                membership: membershipResolution.proof,
                commitAuthorizations: allCommitAuthorizations
            ) {
                body()
            }) ?? nil
        }
    }

    /// The caller verifies the live placeholder and tool offer before rendering this cue.
    package static func defaultTabNamingCue(forTitle title: String) -> String {
        let placeholder = title.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return "Give tab “\(placeholder)” a short task title with `set_status(session_name)`."
    }

    package struct ReleasedDispatchContext {
        package let claim: AgentSessionLinkOutboundPromptClaim?
        package let fragment: String?
        package let mustAbortDispatch: Bool
        package let disclosedLocalInputs: Bool

        package let routineQuietMode: AgentQuietCheckInMode?
        private let periodicQuietInstruction: String?

        fileprivate init(
            claim: AgentSessionLinkOutboundPromptClaim?,
            fragment: String?,
            mustAbortDispatch: Bool,
            disclosedLocalInputs: Bool, routineQuietMode: AgentQuietCheckInMode? = nil, periodicQuietInstruction: String? = nil
        ) {
            self.claim = claim
            self.fragment = fragment
            self.mustAbortDispatch = mustAbortDispatch
            self.disclosedLocalInputs = disclosedLocalInputs
            self.routineQuietMode = routineQuietMode
            self.periodicQuietInstruction = periodicQuietInstruction
        }

        package func appendingPeriodicQuietInstruction(for provider: AgentSessionLinkPromptProviderContext) -> Self? {
            guard !mustAbortDispatch, routineQuietMode == nil, claim?.routineQuietMode == nil, claim?.overseerMessage == nil,
                  claim?.passive?.receipt.deliveredAttentionOccurrences.isEmpty != false,
                  let suffix = AgentSessionLinkPrompts.periodicQuietSuffix(for: provider, after: fragment)
            else { return nil }
            return Self(
                claim: claim, fragment: fragment, mustAbortDispatch: false, disclosedLocalInputs: disclosedLocalInputs,
                routineQuietMode: provider.quietMode, periodicQuietInstruction: suffix
            )
        }

        private var operatorPresence: OperatorPresenceState?
        private var announcement: OperatorPresenceAnnouncement?
        private var tabNamingCue: String?

        package func withTabNamingCue(_ cue: String?) -> Self {
            var copy = self
            // A retry can outlive the live wake reservation. The released input still owns its quiet contract.
            copy.tabNamingCue = routineQuietMode == nil && claim?.dispatchID.isAutoWakeFamily != true ? cue : nil
            return copy
        }

        package func withOperatorPresence(_ state: OperatorPresenceState?) -> Self {
            var copy = self
            copy.operatorPresence = state
            return copy
        }

        package static func operatorAnnouncement(_ event: OperatorPresenceAnnouncement) -> Self {
            var result = Self(claim: nil, fragment: nil, mustAbortDispatch: false, disclosedLocalInputs: false)
            result.announcement = event
            return result
        }

        package func text(_ undecorated: String) -> String {
            if let announcement { return announcement.tag }
            return text(undecorated, fragment: fragment, operatorPresence: operatorPresence)
        }

        /// Keep the released quiet instruction, but resample presence and the live tab title.
        package func retryText(
            _ undecorated: String, baseline: AgentSessionLinkOutboundPromptClaim?, operatorPresence: OperatorPresenceState?,
            tabNamingCue: String? = nil
        ) -> String {
            withTabNamingCue(tabNamingCue).text(undecorated, fragment: baseline?.fragment, operatorPresence: operatorPresence)
        }

        private func text(_ undecorated: String, fragment: String?, operatorPresence: OperatorPresenceState?) -> String {
            let composed = fragment.map { AgentSessionLinkPromptComposer.decorated(undecorated, fragment: $0) } ?? undecorated
            let naming = tabNamingCue.map { $0 + "\n" } ?? ""
            let text = naming + composed + (periodicQuietInstruction ?? "")
            return operatorPresence?.prefixing(text) ?? text
        }

        package func message(_ undecorated: AgentMessage) -> AgentMessage {
            var result = undecorated
            result.userMessage = text(result.userMessage)
            return result
        }
    }

    /// Production proof gatherer returning lock-backed proofs for every required component,
    /// including dual-revision and zero-row inventory membership proofs.
    package static func prove(
        _ claim: AgentSessionLinkOutboundPromptClaim?,
        managedProof: (DomainAgentSessionLinkEndpointIdentity, [DomainAgentSessionManagedObservationRequirement]) async -> [DomainAgentSessionLinkCommitAuthorization]? = { _, _ in nil },
        messageProof: (AgentSessionLinkOutboundPromptClaim.OverseerMessageComponent) async -> DomainAgentSessionLinkMessageProof? = { _ in nil },
        membershipProof: (DomainAgentSessionLinkEndpointIdentity, AgentSessionLinkOutboundPromptClaim.MembershipComponent) async -> DomainAgentSessionLinkMembershipProof? = { _, _ in nil },
        enforcesMembershipProof: Bool = true,
        readAuthorizations: (AgentSessionLinkLocalInputDecoration) async -> [DomainAgentSessionLinkCommitAuthorization]?
    ) async -> Proof {
        var managedAuthorizations: [DomainAgentSessionManagedObservationRequirement: DomainAgentSessionLinkCommitAuthorization]?
        if let claim, !claim.managedMetadataRequirements.isEmpty, let observer = claim.observerEndpoint,
           let issued = await managedProof(observer, claim.managedMetadataRequirements)
        {
            managedAuthorizations = Dictionary(issued.map {
                (.init(reference: .init(linkID: $0.lease.linkID, generation: $0.lease.linkGeneration), target: $0.lease.target), $0)
            }, uniquingKeysWith: { first, _ in first })
        }
        let capturedMessageProof: DomainAgentSessionLinkMessageProof? = if let message = claim?.overseerMessage {
            await messageProof(message)
        } else {
            nil
        }
        let capturedMembershipProof: DomainAgentSessionLinkMembershipProof? =
            if let membership = claim?.membership, membership.kind == .inventory,
            let observer = claim?.observerEndpoint,
            enforcesMembershipProof || membership.hasConnections {
                await membershipProof(observer, membership)
            } else {
                nil
            }
        let capturedReadAuthorizations: [DomainAgentSessionLinkCommitAuthorization]? = if let decoration = claim?.localInput {
            await readAuthorizations(decoration)
        } else {
            nil
        }
        return Proof(
            claim: claim,
            legacyReadAuthorized: false,
            enforcesMembershipProof: enforcesMembershipProof,
            readAuthorizations: Task.isCancelled ? nil : capturedReadAuthorizations,
            managedAuthorizations: Task.isCancelled ? nil : managedAuthorizations,
            messageProof: Task.isCancelled ? nil : capturedMessageProof,
            membershipProof: Task.isCancelled ? nil : capturedMembershipProof
        )
    }

    /// Compatibility overload for existing unit tests using Bool read proof and withdrawal closure.
    package static func prove(
        _ claim: AgentSessionLinkOutboundPromptClaim?,
        managedProof: (DomainAgentSessionLinkEndpointIdentity, [DomainAgentSessionManagedObservationRequirement]) async -> [DomainAgentSessionLinkCommitAuthorization]? = { _, _ in nil },
        overseerMessageProof: (AgentSessionLinkOutboundPromptClaim.OverseerMessageComponent) async -> DomainOverseerMessageWithdrawal? = { _ in nil },
        membershipProof: ((DomainAgentSessionLinkEndpointIdentity, AgentSessionLinkOutboundPromptClaim.MembershipComponent) async -> DomainAgentSessionLinkMembershipProof?)? = nil,
        readProof: (AgentSessionLinkLocalInputDecoration) async -> Bool
    ) async -> Proof {
        var managedAuthorizations: [DomainAgentSessionManagedObservationRequirement: DomainAgentSessionLinkCommitAuthorization]?
        if let claim, !claim.managedMetadataRequirements.isEmpty, let observer = claim.observerEndpoint,
           let issued = await managedProof(observer, claim.managedMetadataRequirements)
        {
            managedAuthorizations = Dictionary(issued.map {
                (.init(reference: .init(linkID: $0.lease.linkID, generation: $0.lease.linkGeneration), target: $0.lease.target), $0)
            }, uniquingKeysWith: { first, _ in first })
        }
        let withdrawal: DomainOverseerMessageWithdrawal? = if let message = claim?.overseerMessage {
            await overseerMessageProof(message)
        } else {
            nil
        }
        let capturedMembershipProof: DomainAgentSessionLinkMembershipProof? =
            if let membershipProof, let membership = claim?.membership, membership.kind == .inventory,
            let observer = claim?.observerEndpoint {
                await membershipProof(observer, membership)
            } else {
                nil
            }
        let authorized: Bool = if let decoration = claim?.localInput {
            await readProof(decoration)
        } else {
            false
        }
        return Proof(
            claim: claim,
            legacyReadAuthorized: authorized && !Task.isCancelled,
            enforcesMembershipProof: membershipProof != nil,
            readAuthorizations: nil,
            managedAuthorizations: Task.isCancelled ? nil : managedAuthorizations,
            messageProof: Task.isCancelled ? nil : withdrawal.map { .overseer($0) },
            membershipProof: Task.isCancelled ? nil : capturedMembershipProof
        )
    }

    /// Recovery reuses already accepted bytes, not whatever content remains owed. Revalidates the
    /// whole proof set synchronously together under deduplicated fences; strips a revoked message
    /// and revalidates any reduced claim at the same boundary.
    package static func handoffAcceptedReplay(
        _ claim: AgentSessionLinkOutboundPromptClaim?, proof: Proof?, isCurrent: Bool,
        requiresLaneBatch: Bool,
        allowsOverseerMessages: Bool = false,
        isOverseerMessageStillAuthorized: (AgentSessionLinkOutboundPromptClaim.OverseerMessageComponent) -> Bool = { _ in false },
        isMembershipStillAuthorized: (AgentSessionLinkOutboundPromptClaim.MembershipComponent) -> Bool = { _ in true },
        wakeClaimSupportsAdmission: (AgentSessionLinkOutboundPromptClaim) -> Bool = { _ in false }
    ) -> ReleasedDispatchContext {
        guard let claim, isCurrent, claim.localInput == nil else {
            return ReleasedDispatchContext(claim: nil, fragment: nil, mustAbortDispatch: requiresLaneBatch, disclosedLocalInputs: false)
        }
        let effectiveProof = proof ?? Proof(
            claim: nil, legacyReadAuthorized: false, enforcesMembershipProof: false, readAuthorizations: nil,
            managedAuthorizations: nil, messageProof: nil, membershipProof: nil
        )
        if let validated = effectiveProof.withValidatedClaim(
            claim,
            includeMessage: true,
            includeRead: false,
            allowsOverseerMessages: allowsOverseerMessages,
            isOverseerMessageStillAuthorized: isOverseerMessageStillAuthorized,
            isMembershipStillAuthorized: isMembershipStillAuthorized,
            { () -> ReleasedDispatchContext? in
                if requiresLaneBatch, !wakeClaimSupportsAdmission(claim) {
                    return ReleasedDispatchContext(claim: nil, fragment: nil, mustAbortDispatch: true, disclosedLocalInputs: false)
                }
                return ReleasedDispatchContext(claim: claim, fragment: claim.fragment, mustAbortDispatch: false, disclosedLocalInputs: false)
            }
        ) {
            return validated
        }
        if claim.overseerMessage != nil, let stripped = claim.strippingOverseerMessage {
            if let validatedStripped = effectiveProof.withValidatedClaim(
                stripped,
                includeMessage: false,
                includeRead: false,
                allowsOverseerMessages: allowsOverseerMessages,
                isOverseerMessageStillAuthorized: isOverseerMessageStillAuthorized,
                isMembershipStillAuthorized: isMembershipStillAuthorized,
                { () -> ReleasedDispatchContext? in
                    if requiresLaneBatch {
                        guard stripped.passive != nil, wakeClaimSupportsAdmission(stripped) else {
                            return ReleasedDispatchContext(claim: nil, fragment: nil, mustAbortDispatch: true, disclosedLocalInputs: false)
                        }
                    }
                    return ReleasedDispatchContext(claim: stripped, fragment: stripped.fragment, mustAbortDispatch: false, disclosedLocalInputs: false)
                }
            ) {
                return validatedStripped
            }
        }
        return ReleasedDispatchContext(claim: nil, fragment: nil, mustAbortDispatch: requiresLaneBatch, disclosedLocalInputs: false)
    }

    /// All synchronous checks and consumption happen inside one unified proof boundary in this same
    /// MainActor turn. Failed optional authorization degrades to a revalidated safe subset or omits
    /// the supplement on an independent turn; auto-wakes abort if their cause disappeared.
    package static func handoff(
        original: AgentSessionLinkOutboundPromptClaim?,
        proof: Proof,
        allowsOverseerMessages: Bool = false,
        isOverseerMessageStillAuthorized: (AgentSessionLinkOutboundPromptClaim.OverseerMessageComponent) -> Bool = { _ in false },
        isMembershipStillAuthorized: (AgentSessionLinkOutboundPromptClaim.MembershipComponent) -> Bool = { _ in true },
        wakeClaimSupportsAdmission: (AgentSessionLinkOutboundPromptClaim) -> Bool = { _ in false },
        current: () -> AgentSessionLinkPromptClaimOutcome,
        isPending: (AgentSessionLinkOutboundPromptClaim) -> Bool,
        consume: (AgentSessionLinkLocalInputDecoration) -> Bool
    ) -> ReleasedDispatchContext {
        guard let original else {
            return ReleasedDispatchContext(claim: nil, fragment: nil, mustAbortDispatch: false, disclosedLocalInputs: false)
        }
        guard proof.permitsManagedMetadata(original) else {
            return ReleasedDispatchContext(
                claim: nil,
                fragment: nil,
                mustAbortDispatch: original.dispatchID.isAutoWakeFamily,
                disclosedLocalInputs: false
            )
        }
        if original.managedMetadataRequirements.isEmpty,
           original.localInput == nil,
           original.routineQuietMode == nil,
           original.overseerMessage == nil,
           !proof.enforcesMembershipProof && original.membership?.hasConnections != true,
           !original.dispatchID.isAutoWakeFamily || isPending(original)
        {
            return ReleasedDispatchContext(claim: original, fragment: original.fragment, mustAbortDispatch: false, disclosedLocalInputs: false)
        }
        let outcome = current()
        guard !outcome.mustAbortDispatch else {
            return ReleasedDispatchContext(claim: nil, fragment: nil, mustAbortDispatch: true, disclosedLocalInputs: false)
        }
        guard let candidate = outcome.claim else {
            return ReleasedDispatchContext(claim: nil, fragment: nil, mustAbortDispatch: original.dispatchID.isAutoWakeFamily, disclosedLocalInputs: false)
        }
        let isAutoWake = original.dispatchID.isAutoWakeFamily
        let requiresWakeAdmissionCheck = isAutoWake && (original.overseerMessage != nil || candidate.overseerMessage != nil)

        // 1. If optional Read decoration is present on the unchanged original claim, attempt full
        // synchronous handoff (message + membership + managed + Read) together under one lock set.
        if let decoration = original.localInput, candidate == original {
            if let upgraded = proof.withValidatedClaim(
                original,
                includeMessage: true,
                includeRead: true,
                allowsOverseerMessages: allowsOverseerMessages,
                isOverseerMessageStillAuthorized: isOverseerMessageStillAuthorized,
                isMembershipStillAuthorized: isMembershipStillAuthorized,
                { () -> ReleasedDispatchContext? in
                    if requiresWakeAdmissionCheck, !wakeClaimSupportsAdmission(original) {
                        return nil
                    }
                    guard isPending(original), consume(decoration) else { return nil }
                    return ReleasedDispatchContext(
                        claim: original,
                        fragment: decoration.fragment,
                        mustAbortDispatch: false,
                        disclosedLocalInputs: true,
                        routineQuietMode: original.routineQuietMode
                    )
                }
            ) {
                return upgraded
            }
        }

        // 2. Attempt full baseline handoff (message + membership + managed) synchronously together.
        if let baseline = proof.withValidatedClaim(
            candidate,
            includeMessage: true,
            includeRead: false,
            allowsOverseerMessages: allowsOverseerMessages,
            isOverseerMessageStillAuthorized: isOverseerMessageStillAuthorized,
            isMembershipStillAuthorized: isMembershipStillAuthorized,
            { () -> ReleasedDispatchContext? in
                if requiresWakeAdmissionCheck, !wakeClaimSupportsAdmission(candidate) {
                    return ReleasedDispatchContext(claim: nil, fragment: nil, mustAbortDispatch: true, disclosedLocalInputs: false)
                }
                return ReleasedDispatchContext(
                    claim: candidate,
                    fragment: candidate.fragment,
                    mustAbortDispatch: false,
                    disclosedLocalInputs: false,
                    routineQuietMode: candidate.routineQuietMode
                )
            }
        ) {
            return baseline
        }

        // 3. If the candidate carried a message whose proof was revoked, strip the message and
        // revalidate the reduced claim (membership + managed) synchronously at the same boundary.
        if candidate.overseerMessage != nil, let stripped = candidate.strippingOverseerMessage {
            if let reduced = proof.withValidatedClaim(
                stripped,
                includeMessage: false,
                includeRead: false,
                allowsOverseerMessages: allowsOverseerMessages,
                isOverseerMessageStillAuthorized: isOverseerMessageStillAuthorized,
                isMembershipStillAuthorized: isMembershipStillAuthorized,
                { () -> ReleasedDispatchContext? in
                    if isAutoWake {
                        guard stripped.passive != nil, wakeClaimSupportsAdmission(stripped) else {
                            return ReleasedDispatchContext(claim: nil, fragment: nil, mustAbortDispatch: true, disclosedLocalInputs: false)
                        }
                    }
                    return ReleasedDispatchContext(
                        claim: stripped,
                        fragment: stripped.fragment,
                        mustAbortDispatch: false,
                        disclosedLocalInputs: false,
                        routineQuietMode: stripped.routineQuietMode
                    )
                }
            ) {
                return reduced
            }
        }

        // 4. No safe subset could be proved (e.g., revoked managed metadata, stale peer row in
        // membership, or sole message lost). Omit the entire supplement on an independent turn;
        // abort an auto-wake turn that depended on the lost cause.
        return ReleasedDispatchContext(claim: nil, fragment: nil, mustAbortDispatch: isAutoWake, disclosedLocalInputs: false)
    }
}
