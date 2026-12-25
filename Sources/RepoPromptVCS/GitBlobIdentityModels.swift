import Foundation

package enum GitBlobIdentityError: LocalizedError, Equatable {
    case invalidObjectFormat(String)
    case malformedGitOutput(String)

    package var errorDescription: String? {
        switch self {
        case let .invalidObjectFormat(value):
            "Unsupported Git object format: \(value)"
        case let .malformedGitOutput(detail):
            "Malformed Git identity output: \(detail)"
        }
    }
}

public enum GitObjectFormat: String, Codable, Hashable, Sendable {
    case sha1
    case sha256

    public var oidHexCount: Int {
        switch self {
        case .sha1: 40
        case .sha256: 64
        }
    }

    public init(gitValue: String) throws {
        guard let value = Self(rawValue: gitValue) else {
            throw GitBlobIdentityError.invalidObjectFormat(gitValue)
        }
        self = value
    }
}

package enum GitPorcelainV2RecordKind: Equatable {
    case ordinary
    case renamedOrCopied(originalPath: String, score: String)
    case unmerged
    case untracked
    case ignored
}

package struct GitPorcelainV2PathRecord: Equatable {
    package let kind: GitPorcelainV2RecordKind
    package let path: String
    package let indexStatus: Character?
    package let workTreeStatus: Character?
    package let submoduleState: String?
    package let headMode: String?
    package let indexMode: String?
    package let workTreeMode: String?
    package let headOID: String?
    package let indexOID: String?
    package let conflictStage1Mode: String?
    package let conflictStage2Mode: String?
    package let conflictStage3Mode: String?
    package let conflictStage1OID: String?
    package let conflictStage2OID: String?
    package let conflictStage3OID: String?

    package var hasIndexChange: Bool {
        guard let indexStatus else { return false }
        return indexStatus != "." && indexStatus != "?"
    }

    package var hasWorkTreeChange: Bool {
        guard let workTreeStatus else { return false }
        return workTreeStatus != "." && workTreeStatus != "?"
    }

    package init(
        kind: GitPorcelainV2RecordKind,
        path: String,
        indexStatus: Character? = nil,
        workTreeStatus: Character? = nil,
        submoduleState: String? = nil,
        headMode: String? = nil,
        indexMode: String? = nil,
        workTreeMode: String? = nil,
        headOID: String? = nil,
        indexOID: String? = nil,
        conflictStage1Mode: String? = nil,
        conflictStage2Mode: String? = nil,
        conflictStage3Mode: String? = nil,
        conflictStage1OID: String? = nil,
        conflictStage2OID: String? = nil,
        conflictStage3OID: String? = nil
    ) {
        self.kind = kind
        self.path = path
        self.indexStatus = indexStatus
        self.workTreeStatus = workTreeStatus
        self.submoduleState = submoduleState
        self.headMode = headMode
        self.indexMode = indexMode
        self.workTreeMode = workTreeMode
        self.headOID = headOID
        self.indexOID = indexOID
        self.conflictStage1Mode = conflictStage1Mode
        self.conflictStage2Mode = conflictStage2Mode
        self.conflictStage3Mode = conflictStage3Mode
        self.conflictStage1OID = conflictStage1OID
        self.conflictStage2OID = conflictStage2OID
        self.conflictStage3OID = conflictStage3OID
    }
}
