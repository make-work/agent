import Foundation

/// Ephemeral controller-owned receipt, never persisted or inferred from a Void update.
/// The lifetime prevents reset generation counters from reviving an old process's receipt.
package struct NativeAgentRuntimeConfigurationProof: Equatable {
    package let lifetime: UUID
    package let intentGeneration: UInt64
    package let requestGeneration: UInt64

    package init(lifetime: UUID, intentGeneration: UInt64, requestGeneration: UInt64) {
        self.lifetime = lifetime
        self.intentGeneration = intentGeneration
        self.requestGeneration = requestGeneration
    }
}

/// Marks an error raised while applying a configuration that is still the current one.
package struct NativeAgentRuntimeConfigurationFailure: Error, LocalizedError {
    package let underlyingError: any Error

    package init(underlyingError: any Error) {
        self.underlyingError = underlyingError
    }

    package var errorDescription: String? {
        underlyingError.localizedDescription
    }
}

package enum NativeAgentRuntimeConfigurationApplication: Equatable {
    case applied(NativeAgentRuntimeConfigurationProof)
    case appliedButSuperseded
    case superseded
    case notReady
}
