import CryptoKit
import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptShared

protocol AgentsMapDirectSendBackend: Sendable {
    func resolveCreation(_ lookup: AgentsMapDirectSend.Lookup, epoch: UUID) async -> AgentsMapDirectSend.Response
    func resolve(_ lookup: AgentsMapDirectSend.Lookup, epoch: UUID) async -> AgentsMapDirectSend.Response
    func pending(_ target: AgentsMapDirectSend.PendingTarget, epoch: UUID) async -> AgentsMapDirectSend.Response
    func submit(
        id: UUID,
        target: AgentsMapDirectSend.Target,
        text: String,
        when: AgentsMapDirectSend.SubmitWhen?,
        metadata: AgentExternalInputMetadata
    ) async -> AgentsMapDirectSend.Response
    func respond(
        id: UUID,
        target: AgentsMapDirectSend.Target,
        interactionID: UUID,
        answer: AgentsMapDirectSend.RespondAnswer
    ) async -> AgentsMapDirectSend.Response
    func stop(id: UUID, target: AgentsMapDirectSend.Target, turnID: UUID) async -> AgentsMapDirectSend.Response
    func create(
        id: UUID,
        workspaceID: UUID,
        text: String,
        metadata: AgentExternalInputMetadata,
        epoch: UUID
    ) async -> AgentsMapDirectSend.Response
}

extension AgentsMapDirectSendBackend {
    func resolveCreation(_ lookup: AgentsMapDirectSend.Lookup, epoch: UUID) async -> AgentsMapDirectSend.Response {
        await resolve(lookup, epoch: epoch)
    }
}

struct AgentsMapControlFailure: Error {
    let status: AgentsMapDirectSend.Status
    let code: AgentsMapDirectSend.Reason.Code
}

/// The prompt and writer capture the same request-local decision, even across a long review.
struct AgentsMapPreparedControl {
    typealias Reauthorize = @Sendable () async -> AgentsMapDirectSend.Reason.Code?
    var routineModel = false
    let confirm: @Sendable () async -> AgentsMapDirectSendService.Confirmation
    /// Reauthorize after suspensions, then synchronously recheck the exact target and gates.
    let commit: @Sendable (@escaping Reauthorize) async -> AgentsMapControlFailure?
}

protocol AgentsMapControlBackend: Sendable {
    typealias Wire = AgentsMapDirectSend
    var controlsEnabled: Bool { get }
    func sharedPresence() async -> Wire.Presence?
    typealias Authorization = AgentsMapConnection.ControlAuthorization
    func controls(for target: Wire.Target, v2: Bool, authorization: Authorization) async -> Result<Wire.ControlsV2, AgentsMapControlFailure>
    func prepare(
        _ change: Wire.ControlChange, target: Wire.Target, current: Wire.Controls, authorization: Authorization
    ) async -> Result<AgentsMapPreparedControl, AgentsMapControlFailure>
}

actor AgentsMapDirectSendService {
    typealias Wire = AgentsMapDirectSend
    typealias ResolveHandler = @Sendable (Wire.Lookup, UUID) async -> Wire.Response
    typealias LegacySubmitHandler = @Sendable (UUID, Wire.Target, String, AgentExternalInputMetadata) async -> Wire.Response

    private struct LegacyBackend: AgentsMapDirectSendBackend {
        let resolveHandler: ResolveHandler
        let submitHandler: LegacySubmitHandler

        func resolve(_ lookup: Wire.Lookup, epoch: UUID) async -> Wire.Response {
            await resolveHandler(lookup, epoch)
        }

        func pending(_ target: Wire.PendingTarget, epoch: UUID) async -> Wire.Response {
            await AgentsMapDirectSendRouting.pending(target, epoch: epoch)
        }

        func submit(
            id: UUID, target: Wire.Target, text: String, when _: Wire.SubmitWhen?, metadata: AgentExternalInputMetadata
        ) async -> Wire.Response {
            await submitHandler(id, target, text, metadata)
        }

        func respond(
            id: UUID, target: Wire.Target, interactionID: UUID, answer: Wire.RespondAnswer
        ) async -> Wire.Response {
            await AgentsMapDirectSendRouting.respond(id: id, expected: target, interactionID: interactionID, answer: answer)
        }

        func stop(id: UUID, target: Wire.Target, turnID: UUID) async -> Wire.Response {
            await AgentsMapDirectSendRouting.stop(id: id, expected: target, turnID: turnID)
        }

        func create(
            id: UUID, workspaceID: UUID, text: String, metadata: AgentExternalInputMetadata, epoch: UUID
        ) async -> Wire.Response {
            await AgentsMapDirectSendRouting.create(id: id, workspaceID: workspaceID, text: text, metadata: metadata, epoch: epoch)
        }
    }

    private static let capacity = 512
    private static let ttl: Duration = .seconds(15 * 60)

    private enum Channel: String { case agentsMap, mapControls, externalClient, externalCreation }

    struct ControlPeer {
        let isCurrent: @Sendable () async -> Bool
        let whileConnected: @Sendable (@escaping @Sendable () async -> Confirmation) async -> Confirmation
    }

    private struct ControlAccess {
        let peer: ControlPeer
        let backend: any AgentsMapControlBackend
        let authorization: AgentsMapConnection.ControlAuthorization
        let reauthorize: AgentsMapPreparedControl.Reauthorize
    }

    private struct Entry {
        let channel: Channel
        let connectionID: UUID?
        let target: Wire.Target?
        let digest: SHA256.Digest
        let reservation: UUID
        var settlement: Settlement
        var waiter: CheckedContinuation<Wire.Response, Never>?
    }

    private enum Settlement {
        case inFlight(Task<Void, Never>)
        case terminal(Wire.Response, expires: ContinuousClock.Instant)
    }

    nonisolated let epoch: UUID
    private let now: @Sendable () -> ContinuousClock.Instant
    private let connection: AgentsMapConnection
    private let backend: any AgentsMapDirectSendBackend
    private let controlBackend: (any AgentsMapControlBackend)?
    private var entries: [UUID: Entry] = [:]

    init(
        epoch: UUID = UUID(),
        now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
        connection: AgentsMapConnection,
        backend: any AgentsMapDirectSendBackend = AgentsMapDirectSendRoutingBackend(),
        controlBackend: (any AgentsMapControlBackend)? = nil
    ) {
        self.epoch = epoch
        self.now = now
        self.connection = connection
        self.backend = backend
        self.controlBackend = controlBackend
    }

    init(
        epoch: UUID = UUID(),
        now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
        connection: AgentsMapConnection,
        resolve: @escaping ResolveHandler,
        submit: @escaping LegacySubmitHandler
    ) {
        self.init(
            epoch: epoch,
            now: now,
            connection: connection,
            backend: LegacyBackend(resolveHandler: resolve, submitHandler: submit)
        )
    }

    enum Confirmation { case approved, refused(Wire.Reason.Code) }
    private var confirming = false
    private var mutatingSessions: Set<UUID> = []

    func handle(
        _ document: Wire.Document, controlPeer: ControlPeer? = nil,
        confirm: (@Sendable (Bool) async -> Confirmation)? = nil
    ) async -> Wire.Response {
        switch document {
        case let .connect(id):
            // Never put a bearer in the receipt ledger, even for a repeated request ID.
            guard let confirm else { return Self.refusal(document, status: .error, code: .unauthorized) }
            guard !confirming else { return Self.refusal(document, status: .busy, code: .confirmationOpen) }
            confirming = true
            defer { confirming = false }
            let expected = await connection.snapshot()
            guard expected.state != .unreadable else { return Self.refusal(document, status: .error, code: .persistenceFailed) }
            if case let .refused(refusal) = await confirm(expected.state != .notConnected) {
                return Self.refusal(document, status: .error, code: refusal)
            }
            do {
                let bytes = try await connection.connect(ifUnchanged: expected)
                let payload = try JSONDecoder().decode(Wire.ConnectPayload.self, from: bytes)
                await AgentsMapLiveStateProjection.flushConnectionChange()
                return .connect(id: id, connection: payload, reason: nil)
            } catch is CancellationError, AgentsMapConnection.ConnectionError.connectionChanged {
                return Self.refusal(document, status: .error, code: .connectionDenied)
            } catch {
                return Self.refusal(document, status: .error, code: .persistenceFailed)
            }
        case let .request(request, nil):
            if request.requiresBearerToken {
                return Self.refusal(request, status: .error, code: .invalidBearerToken)
            }
            return await handle(request)
        case let .request(request, token?):
            let needsControlAccess: Bool = switch request {
            case .presence, .controls, .controlsV2, .setControl: true
            case let .receipt(id, _): retainedEntry(id)?.channel == .mapControls
            default: false
            }
            let access: ControlAccess?
            if needsControlAccess, let controlBackend, let controlPeer {
                guard !Task.isCancelled, await controlPeer.isCurrent() else {
                    return Self.refusal(request, status: .error, code: .unauthorized, unknown: request.isReceipt)
                }
                guard let authorization = await connection.controlAuthorization(token) else {
                    return Self.refusal(request, status: .error, code: .invalidBearerToken, unknown: request.isReceipt)
                }
                guard !Task.isCancelled, controlBackend.controlsEnabled, authorization.isCurrent else {
                    return Self.refusal(request, status: .error, code: .unauthorized, unknown: request.isReceipt)
                }
                access = ControlAccess(peer: controlPeer, backend: controlBackend, authorization: authorization) { [connection] in
                    guard !Task.isCancelled, await controlPeer.isCurrent() else { return .unauthorized }
                    guard await connection.accepts(token) else { return .invalidBearerToken }
                    guard !Task.isCancelled, controlBackend.controlsEnabled, authorization.isCurrent else { return .unauthorized }
                    return nil
                }
            } else {
                guard await connection.accepts(token) else {
                    return Self.refusal(request, status: .error, code: .invalidBearerToken, unknown: request.isReceipt)
                }
                access = nil
            }
            let requestID: UUID? = switch request {
            case let .submit(id, _, _, _), let .create(id, _, _): id
            default: nil
            }
            return await handle(
                request,
                channel: .agentsMap,
                metadata: .init(origin: .connectedAgentsMap, clientLabel: Wire.storedClientLabel, requestId: requestID),
                controlAccess: access
            )
        case let .revoke(token):
            do {
                if try await connection.revoke(token) {
                    return .resolve(status: .revoked, target: nil, reason: nil)
                }
                return .resolve(status: .error, target: nil, reason: .init(.invalidBearerToken))
            } catch {
                return .resolve(status: .error, target: nil, reason: .init(.persistenceFailed))
            }
        }
    }

    func handle(_ request: Wire.Request) async -> Wire.Response {
        if request.requiresBearerToken {
            return Self.refusal(request, status: .error, code: .invalidBearerToken)
        }
        let requestID: UUID? = if case let .submit(id, _, _, _) = request { id } else { nil }
        return await handle(
            request,
            channel: .agentsMap,
            metadata: .init(origin: .agentsMap, clientLabel: Wire.storedClientLabel, requestId: requestID)
        )
    }

    func handleExternalClient(_ request: ExternalClientSend.Request) async -> Wire.Response {
        let metadata: AgentExternalInputMetadata = if case let .submit(_, _, _, label, context) = request {
            .init(origin: .externalClient, clientLabel: label, context: context)
        } else {
            .init(origin: .externalClient)
        }
        return await handle(request.legacyIdentity, channel: .externalClient, metadata: metadata)
    }

    private func handle(
        _ request: Wire.Request, channel: Channel, metadata: AgentExternalInputMetadata, controlAccess: ControlAccess? = nil
    ) async -> Wire.Response {
        switch request {
        case .presence, .controls, .controlsV2, .setControl:
            guard channel == .agentsMap, let controlAccess else {
                return Self.refusal(request, status: .error, code: .unauthorized)
            }
            return await handleControl(request, access: controlAccess, metadata: metadata)
        case let .resolve(lookup):
            return await backend.resolve(lookup, epoch: epoch)
        case let .pending(target):
            if case let .target(resolved) = target, resolved.appEpoch != epoch {
                return Self.refusal(request, status: .closedOrMissing, code: .epochMismatch)
            }
            return await backend.pending(target, epoch: epoch)
        case let .receipt(id, appEpoch):
            guard appEpoch == epoch else {
                return Self.refusal(request, status: .error, code: .epochMismatch, unknown: true)
            }
            if channel == .agentsMap, let entry = retainedEntry(id), entry.channel == .mapControls {
                guard let controlAccess else {
                    let code: Wire.Reason.Code = metadata.origin == .connectedAgentsMap ? .unauthorized : .invalidBearerToken
                    return Self.refusal(request, status: .error, code: code, unknown: true)
                }
                if let connectionID = entry.connectionID, controlAccess.authorization.connectionID != connectionID {
                    return Self.refusal(request, status: .error, code: .receiptUnavailable, unknown: true)
                }
                return replay(entry, request: request)
            }
            guard let entry = retainedEntry(id), entry.channel == channel else {
                return Self.refusal(request, status: .error, code: .receiptUnavailable, unknown: true)
            }
            return replay(entry, request: request)
        case let .submit(id, target, text, when):
            guard target.appEpoch == epoch else {
                return Self.refusal(request, status: .closedOrMissing, code: .epochMismatch)
            }
            let digest = Self.digest(
                channel: channel,
                operation: "submit",
                target: target,
                fields: [text, when?.rawValue],
                metadata: metadata
            )
            return await executeIdempotent(id: id, channel: channel, target: target, digest: digest, request: request) { [backend] in
                await backend.submit(id: id, target: target, text: text, when: when, metadata: metadata)
            }
        case let .respond(id, target, interactionID, answer):
            guard target.appEpoch == epoch else {
                return Self.refusal(request, status: .closedOrMissing, code: .epochMismatch)
            }
            let digest = Self.digest(
                channel: channel,
                operation: "respond",
                target: target,
                fields: [interactionID.uuidString] + Self.answerDigestFields(answer),
                metadata: metadata
            )
            return await executeIdempotent(id: id, channel: channel, target: target, digest: digest, request: request) { [backend] in
                await backend.respond(id: id, target: target, interactionID: interactionID, answer: answer)
            }
        case let .stop(id, target, turnID):
            guard target.appEpoch == epoch else {
                return Self.refusal(request, status: .closedOrMissing, code: .epochMismatch)
            }
            let digest = Self.digest(
                channel: channel,
                operation: "stop",
                target: target,
                fields: [turnID.uuidString],
                metadata: metadata
            )
            return await executeIdempotent(id: id, channel: channel, target: target, digest: digest, request: request) { [backend] in
                await backend.stop(id: id, target: target, turnID: turnID)
            }
        case let .create(id, workspaceID, text):
            let digest = Self.digest(
                channel: channel,
                operation: "create",
                target: nil,
                fields: [workspaceID.uuidString, text],
                metadata: metadata
            )
            return await executeIdempotent(id: id, channel: channel, target: nil, digest: digest, request: request) { [backend, epoch] in
                await backend.create(id: id, workspaceID: workspaceID, text: text, metadata: metadata, epoch: epoch)
            }
        }
    }

    private func handleControl(
        _ request: Wire.Request, access: ControlAccess, metadata: AgentExternalInputMetadata
    ) async -> Wire.Response {
        switch request {
        case .presence:
            let value = await access.backend.sharedPresence()
            if let code = await access.reauthorize() {
                return Self.refusal(request, status: .error, code: code)
            }
            return .presence(value)
        case let .controls(target), let .controlsV2(target):
            let v2 = request == .controlsV2(target)
            guard target.appEpoch == epoch else {
                return Self.refusal(request, status: .closedOrMissing, code: .epochMismatch)
            }
            let result = await access.backend.controls(for: target, v2: v2, authorization: access.authorization)
            if let code = await access.reauthorize() {
                return Self.refusal(request, status: .error, code: code)
            }
            switch result {
            case let .success(controls):
                if v2 { return .controlsV2(status: .controls, target: target, controls: controls, reason: nil) }
                return .controls(status: .controls, target: target, controls: controls.base, reason: nil)
            case let .failure(error):
                return Self.refusal(request, status: error.status, code: error.code)
            }
        case let .setControl(id, target, revision, change):
            guard target.appEpoch == epoch else {
                return Self.refusal(request, status: .closedOrMissing, code: .epochMismatch)
            }
            let (operation, fields) = switch change {
            case let .model(model): ("set_model", [revision, model])
            case let .nextModel(turn, model): ("set_next_model", [revision, turn.uuidString, model])
            case let .computerUse(enabled): ("set_computer_use", [revision, String(enabled)])
            }
            let digest = Self.digest(
                channel: .mapControls, operation: operation, target: target, fields: fields, metadata: metadata
            )
            // Legacy controls retain their original app-wide replay namespace across reconnects.
            let bound = if case .nextModel = change { true } else { revision.hasPrefix("v2.") }
            return await executeIdempotent(
                id: id, channel: .mapControls, connectionID: bound ? access.authorization.connectionID : nil,
                target: target, digest: digest, request: request
            ) {
                await self.mutateControl(request, access: access)
            }
        default:
            return Self.refusal(request, status: .error, code: .invalidRequest)
        }
    }

    private func mutateControl(_ request: Wire.Request, access: ControlAccess) async -> Wire.Response {
        guard case let .setControl(id, target, revision, change) = request else {
            return Self.refusal(request, status: .error, code: .invalidRequest)
        }
        // Computer Use requires a legacy controls revision, even for a no-op.
        let v2 = revision.hasPrefix("v2.")
        if v2, case .computerUse = change {
            return Self.refusal(request, status: .closedOrMissing, code: .targetChanged)
        }
        guard mutatingSessions.insert(target.sessionID).inserted else {
            return Self.refusal(request, status: .busy, code: .notSendable)
        }
        defer { mutatingSessions.remove(target.sessionID) }
        let result = await access.backend.controls(for: target, v2: v2, authorization: access.authorization)
        if let code = await access.reauthorize() {
            return Self.refusal(request, status: .error, code: code)
        }
        let snapshot: Wire.ControlsV2
        switch result {
        case let .failure(error): return Self.refusal(request, status: error.status, code: error.code)
        case let .success(value): snapshot = value
        }
        if case let .nextModel(turn, _) = change, v2, snapshot.turnID != turn {
            return Self.refusal(request, status: .closedOrMissing, code: .turnChanged)
        }
        let current = snapshot.base
        guard current.revision.utf8.elementsEqual(revision.utf8) else {
            return Self.refusal(request, status: .closedOrMissing, code: .targetChanged)
        }
        let accepted = Wire.Response.receipt(
            id: id, status: .accepted, accepted: true, persisted: false, dispatched: false,
            transcriptItemID: nil, target: target, reason: nil
        )
        switch change {
        case let .model(id):
            guard current.canSetModel, current.modelIDs.contains(where: { $0.utf8.elementsEqual(id.utf8) }) else {
                return Self.refusal(request, status: .error, code: .notSendable)
            }
        case let .nextModel(_, id):
            guard v2, snapshot.canSetNextModel, snapshot.nextModelIDs.contains(where: { $0.utf8.elementsEqual(id.utf8) }) else {
                return Self.refusal(request, status: .error, code: .notSendable)
            }
        case let .computerUse(enabled):
            guard current.canSetComputerUse else { return Self.refusal(request, status: .error, code: .notSendable) }
            if current.computerUseEnabled == enabled {
                return accepted
            }
        }
        let prepared: AgentsMapPreparedControl
        switch await access.backend.prepare(change, target: target, current: current, authorization: access.authorization) {
        case let .failure(error): return Self.refusal(request, status: error.status, code: error.code)
        case let .success(value): prepared = value
        }
        let routine = v2 && access.authorization.routineAllowed && prepared.routineModel
        let needsConfirmation = switch change {
        case let .computerUse(enabled): enabled && !access.authorization.computerUse.allowed
        case .model, .nextModel: !routine
        }
        if needsConfirmation {
            guard !confirming else { return Self.refusal(request, status: .busy, code: .confirmationOpen) }
            confirming = true
            defer { confirming = false }
            if let code = await access.reauthorize() {
                return Self.refusal(request, status: .error, code: code)
            }
            let decision = await access.peer.whileConnected(prepared.confirm)
            if case let .refused(code) = decision {
                return Self.refusal(request, status: .error, code: code)
            }
            if let code = await access.reauthorize() {
                return Self.refusal(request, status: .error, code: code)
            }
        }
        let reauthorize: AgentsMapPreparedControl.Reauthorize = {
            if let code = await access.reauthorize() { return code }
            if change == .computerUse(true), !access.authorization.computerUseIsCurrent { return .unauthorized }
            return nil
        }
        if let failure = await prepared.commit(reauthorize) {
            return Self.refusal(request, status: failure.status, code: failure.code)
        }
        return accepted
    }

    /// Only the admitted creation route supplies the mutation. Retry never runs it on a cache miss.
    func createExternalSession(
        _ input: ExternalSessionCreation.Request,
        perform: @escaping @Sendable () async -> ExternalSessionCreation.Result
    ) async -> Wire.Response {
        let digest = Self.digest(
            channel: .externalCreation, operation: "create_session", target: nil,
            fields: [input.workspaceID?.uuidString, input.folder, String(input.openWorkspace), input.name, input.modelID, input.effort, input.message],
            metadata: .init(origin: .externalClient)
        )
        let replaying = retainedEntry(input.key) != nil
        let reply = await executeIdempotent(
            id: input.key, channel: .externalCreation, target: nil, digest: digest,
            request: .receipt(id: input.key, appEpoch: epoch), replayOnly: input.retry
        ) {
            await .creation(perform())
        }
        if case let .receipt(_, _, _, _, _, _, _, reason?) = reply {
            return .creation(.init(key: input.key, status: .refused, reason: reason))
        }
        // The creation identity is stable. A window or binding may have changed since delivery.
        guard replaying, case let .creation(saved) = reply, let sessionID = saved.sessionID else { return reply }
        let lookup = Wire.Lookup(sessionID: sessionID, workspaceID: saved.workspaceID, tabID: saved.target?.tabID)
        let resolution = await backend.resolveCreation(lookup, epoch: epoch)
        var readiness = Wire.Status.error
        var target: Wire.Target?
        var reason = saved.reason
        if case let .resolve(status, current, failure) = resolution {
            if ExternalSessionCreation.Result.isResident(status), let current {
                readiness = status
                target = current
            } else {
                if status == .closedOrMissing { readiness = status }
                reason = reason ?? failure ?? .init(.targetUnavailable)
            }
        } else {
            reason = reason ?? .init(.targetUnavailable)
        }
        return .creation(.init(
            key: input.key, status: reason == nil ? .created : .partial, workspaceID: saved.workspaceID,
            sessionID: sessionID, deepLink: saved.deepLink, readiness: readiness, target: target,
            delivery: saved.delivery, reason: reason
        ))
    }

    private func executeIdempotent(
        id: UUID,
        channel: Channel,
        connectionID: UUID? = nil,
        target: Wire.Target?,
        digest: SHA256.Digest,
        request: Wire.Request,
        replayOnly: Bool = false,
        operation: @escaping @Sendable () async -> Wire.Response
    ) async -> Wire.Response {
        if let entry = retainedEntry(id) {
            guard entry.channel == channel, entry.connectionID == connectionID, entry.target == target, entry.digest == digest else {
                return Self.refusal(request, status: .error, code: .keyConflict)
            }
            return replay(entry, request: request)
        }
        guard !replayOnly else {
            return Self.refusal(request, status: .error, code: .outcomeUnknown, unknown: true)
        }
        let instant = now()
        entries = entries.filter { _, entry in
            if case let .terminal(_, expiry) = entry.settlement {
                return instant < expiry
            }
            return true
        }
        guard entries.count < Self.capacity else {
            return Self.refusal(request, status: .busy, code: .ledgerFull)
        }

        // The app owns this task, not the connection awaiting a reply. No suspension
        // occurs between reserving the key and installing the sole submission task.
        let reservation = UUID()
        let task = Task {
            let reply = await operation()
            await self.finishReservation(id: id, reservation: reservation, reply: reply)
        }
        entries[id] = Entry(
            channel: channel, connectionID: connectionID, target: target, digest: digest,
            reservation: reservation, settlement: .inFlight(task)
        )
        let pending = Self.refusal(request, status: .error, code: .inProgress, unknown: true)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: pending)
                } else if case let .terminal(reply, _) = entries[id]?.settlement {
                    continuation.resume(returning: reply)
                } else {
                    entries[id]?.waiter = continuation
                }
            }
        } onCancel: {
            Task {
                await self.cancelWaiter(id: id, reservation: reservation, pending: pending)
            }
        }
    }

    private func finishReservation(id: UUID, reservation: UUID, reply: Wire.Response) {
        guard entries[id]?.reservation == reservation else { return }
        let waiter = entries[id]?.waiter
        entries[id]?.waiter = nil
        entries[id]?.settlement = .terminal(reply, expires: now().advanced(by: Self.ttl))
        waiter?.resume(returning: reply)
    }

    private func cancelWaiter(id: UUID, reservation: UUID, pending: Wire.Response) {
        guard entries[id]?.reservation == reservation else { return }
        let waiter = entries[id]?.waiter
        entries[id]?.waiter = nil
        waiter?.resume(returning: pending)
    }

    private static func answerDigestFields(_ answer: Wire.RespondAnswer) -> [String?] {
        switch answer {
        case let .decision(decision):
            ["decision", decision.rawValue]
        case let .question(options, text):
            ["question", String(options.count)] + options.map(Optional.some) + [text]
        }
    }

    private static func digest(
        channel: Channel,
        operation: String,
        target: Wire.Target?,
        fields: [String?],
        metadata: AgentExternalInputMetadata
    ) -> SHA256.Digest {
        var hasher = SHA256()
        let targetFields: [String?] = if let target {
            [
                String(target.windowID),
                target.workspaceID.uuidString,
                target.tabID.uuidString,
                target.sessionID.uuidString,
                target.appEpoch.uuidString,
                target.persistentBindingGeneration.uuidString,
                target.bindingTransitionGeneration
            ]
        } else {
            [nil, nil, nil, nil, nil, nil, nil]
        }
        let allFields: [String?] = [channel.rawValue, "1", operation]
            + targetFields
            + fields
            + [metadata.origin.rawValue, metadata.clientLabel, metadata.context]
        // Length-prefix exact UTF-8 values; distinguish absent optional fields from present values.
        for field in allFields {
            if let field {
                hasher.update(data: Data("\(field.utf8.count):".utf8))
                hasher.update(data: Data(field.utf8))
            } else {
                hasher.update(data: Data("-:".utf8))
            }
        }
        return hasher.finalize()
    }

    private func retainedEntry(_ id: UUID) -> Entry? {
        guard let entry = entries[id] else { return nil }
        if case let .terminal(_, expiry) = entry.settlement, now() >= expiry {
            return nil
        }
        return entry
    }

    private func replay(_ entry: Entry, request: Wire.Request) -> Wire.Response {
        switch entry.settlement {
        case .inFlight: Self.refusal(request, status: .error, code: .inProgress, unknown: true)
        case let .terminal(reply, _): reply
        }
    }

    nonisolated static func refusal(
        _ document: Wire.Document, status: Wire.Status, code: Wire.Reason.Code, unknown: Bool = false
    ) -> Wire.Response {
        switch document {
        case let .request(request, _):
            refusal(request, status: status, code: code, unknown: unknown)
        case let .connect(id):
            .connect(id: id, connection: nil, reason: .init(code, acceptanceUnknown: unknown))
        case .revoke:
            .resolve(status: status, target: nil, reason: .init(code, acceptanceUnknown: unknown))
        }
    }

    nonisolated static func refusal(
        _ request: Wire.Request, status: Wire.Status, code: Wire.Reason.Code, unknown: Bool = false
    ) -> Wire.Response {
        let id: UUID
        switch request {
        case .resolve, .presence:
            return .resolve(status: status, target: nil, reason: .init(code, acceptanceUnknown: unknown))
        case .controlsV2:
            return .controlsV2(status: status, target: nil, controls: nil, reason: .init(code, acceptanceUnknown: unknown))
        case .controls:
            return .controls(status: status, target: nil, controls: nil, reason: .init(code, acceptanceUnknown: unknown))
        case .pending:
            return .pending(status: status, target: nil, interaction: nil, reason: .init(code, acceptanceUnknown: unknown))
        case let .receipt(requestID, _), let .submit(requestID, _, _, _), let .setControl(requestID, _, _, _),
             let .respond(requestID, _, _, _), let .stop(requestID, _, _), let .create(requestID, _, _):
            id = requestID
        }
        return .receipt(
            id: id, status: status, accepted: false, persisted: false, dispatched: false,
            transcriptItemID: nil, target: nil, reason: .init(code, acceptanceUnknown: unknown)
        )
    }
}
