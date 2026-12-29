import Darwin
import Foundation

/// Opens or creates the state directory of a Minibrain profile. Only the app creates one. Other
/// processes join a profile the app has already set up.
public enum MinibrainProfileAdmission {
    public enum Failure: Error, Equatable, LocalizedError {
        case unavailable(String, code: Int32)
        case appearedDuringSetup(String)

        public var errorDescription: String? {
            switch self {
            case let .unavailable(path, code): "\(path) could not be prepared: \(String(cString: strerror(code)))."
            case let .appearedDuringSetup(path): "\(path) was created by something else during setup. Nothing in it was opened or changed."
            }
        }
    }

    /// Returns shared admission over a ready profile, to be held for as long as any store is open.
    /// `willCreate` runs under exclusive admission before a new profile is published.
    public static func open(
        _ locations: AppProfileLocations,
        willCreate: () throws -> Void = {}
    ) throws -> DebugProfileAccessLease {
        if let lease = try openReady(locations) { return lease }
        let lease = try DebugProfileAccessLease.acquire(locations: locations, exclusive: true)
        // Another process may have finished setup while this one waited for exclusive admission.
        if try MinibrainProfileReceipt.load(from: locations.applicationSupportRoot, domain: locations.preferencesDomain) == nil {
            try willCreate()
            try publishFresh(locations)
        }
        try lease.allowWriters()
        // Changing the lock mode can briefly release it, so what was checked before must hold again.
        try locations.validateWritableRoot(locations.applicationSupportRoot)
        _ = try MinibrainProfileReceipt.requireReady(in: locations.applicationSupportRoot, domain: locations.preferencesDomain)
        return lease
    }

    /// Shared admission for a process that must not set up a profile itself.
    public static func joinReady(_ locations: AppProfileLocations) throws -> DebugProfileAccessLease {
        guard let lease = try openReady(locations) else { throw MinibrainProfileReceipt.Failure.missing(locations.applicationSupportRoot.path) }
        return lease
    }

    /// Moves the state directory aside and saves the preferences beside it, so the next `open`
    /// starts empty. Returns nil when there was no state to archive.
    @discardableResult
    public static func archive(_ locations: AppProfileLocations, preferences: [String: Any]) throws -> URL? {
        let lease = try DebugProfileAccessLease.acquire(locations: locations, exclusive: true)
        defer { withExtendedLifetime(lease) {} }
        let state = locations.applicationSupportRoot
        guard FileManager.default.fileExists(atPath: state.path) else { return nil }
        let transaction = try makeTransactionDirectory(locations, id: UUID())
        let bytes = try PropertyListSerialization.data(fromPropertyList: preferences, format: .binary, options: 0)
        try bytes.write(to: transaction.appendingPathComponent("preferences.plist"), options: .withoutOverwriting)
        try publish(state, to: transaction.appendingPathComponent("state", isDirectory: true))
        return transaction
    }

    private static func openReady(_ locations: AppProfileLocations) throws -> DebugProfileAccessLease? {
        let lease = try DebugProfileAccessLease.acquire(locations: locations, exclusive: false)
        guard let receipt = try MinibrainProfileReceipt.load(from: locations.applicationSupportRoot, domain: locations.preferencesDomain) else {
            return nil
        }
        guard receipt.phase == .ready else { throw MinibrainProfileReceipt.Failure.pending }
        return lease
    }

    /// Builds the directory out of sight and renames it into place, so a crash leaves either no
    /// profile or a complete one. An abandoned stage is never read as a profile.
    private static func publishFresh(_ locations: AppProfileLocations) throws {
        let receipt = MinibrainProfileReceipt(
            kind: .fresh, domain: locations.preferencesDomain, phase: .ready,
            requiresOverseerOptIn: true, setupPending: true
        )
        let transaction = try makeTransactionDirectory(locations, id: receipt.transactionID)
        let payload = transaction.appendingPathComponent("payload", isDirectory: true)
        try makePrivateDirectory(payload)
        try receipt.create(in: payload)
        try synchronize(payload)
        try publish(payload, to: locations.applicationSupportRoot)
        // Both removals succeed only when nothing else is kept there.
        rmdir(transaction.path)
        rmdir(transaction.deletingLastPathComponent().path)
    }

    package static func makeTransactionDirectory(_ locations: AppProfileLocations, id: UUID) throws -> URL {
        let recovery = locations.recoveryRoot
        try locations.validateWritableRoot(recovery)
        if !FileManager.default.fileExists(atPath: recovery.path) { try makePrivateDirectory(recovery) }
        let transaction = recovery.appendingPathComponent(id.uuidString, isDirectory: true)
        try makePrivateDirectory(transaction)
        return transaction
    }

    package static func makePrivateDirectory(_ url: URL) throws {
        guard mkdir(url.path, 0o700) == 0 else { throw Failure.unavailable(url.path, code: errno) }
    }

    /// An exclusive rename: whatever already exists at `destination` is kept and the caller fails.
    package static func publish(_ source: URL, to destination: URL) throws {
        guard renamex_np(source.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            throw errno == EEXIST ? Failure.appearedDuringSetup(destination.path) : Failure.unavailable(destination.path, code: errno)
        }
        try synchronize(destination.deletingLastPathComponent())
    }

    package static func synchronize(_ directory: URL) throws {
        let descriptor = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 0 else { throw Failure.unavailable(directory.path, code: errno) }
        defer { close(descriptor) }
        guard fsync(descriptor) == 0 else { throw Failure.unavailable(directory.path, code: errno) }
    }
}
