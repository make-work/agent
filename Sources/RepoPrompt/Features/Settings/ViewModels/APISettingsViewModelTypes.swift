import Combine
import RepoPromptACPProviders
import RepoPromptAIContracts
import RepoPromptClaudeProvider
import RepoPromptCodexProvider
import RepoPromptHTTPProviders
import RepoPromptProcess
import RepoPromptSecureStorage
import RepoPromptSettingsCore
import SwiftUI

#if DEBUG
    private var apiSettingsViewModelDebugLoggingEnabled = false
    func apiSettingsViewModelDebugLog(_ message: @autoclosure () -> String) {
        guard apiSettingsViewModelDebugLoggingEnabled else { return }
        print("[APISettingsViewModel] \(message())")
    }
#else
    func apiSettingsViewModelDebugLog(_ message: @autoclosure () -> String) {}
#endif

// MARK: - Custom Provider Validation Errors

enum CustomProviderValidationError: Error, LocalizedError {
    case modelTestFailed(model: String, underlyingError: Error? = nil)
    case endpointError(endpoint: String, error: CustomOpenAIProviderError)
    case noModelsAvailable(endpoint: String)
    case networkError(Error)

    var errorDescription: String? {
        switch self {
        case let .modelTestFailed(model, underlying):
            if let error = underlying {
                return "Failed to validate model '\(model)': \(friendlyErrorDescription(error))"
            }
            return "Model '\(model)' did not respond correctly to test prompt"

        case let .endpointError(endpoint, error):
            return "Request to \(endpoint) failed: \(friendlyProviderErrorDescription(error))"

        case let .noModelsAvailable(endpoint):
            return "No models returned from \(endpoint). The endpoint may not support the /models API."

        case let .networkError(error):
            return "Network error: \(friendlyErrorDescription(error))"
        }
    }

    private func friendlyProviderErrorDescription(_ error: CustomOpenAIProviderError) -> String {
        switch error {
        case let .invalidToken(statusCode, message):
            "Authentication failed (HTTP \(statusCode)). Please check your API key. \(message)"
        case let .invalidModel(statusCode, message):
            "Invalid model (HTTP \(statusCode)). \(message)"
        case let .requestFailed(statusCode, message):
            "Request failed (HTTP \(statusCode)). \(message)"
        case let .invalidResponse(statusCode, message):
            "Invalid response (HTTP \(statusCode)). \(message)"
        case let .streamingNotSupported(statusCode, message):
            "Streaming not supported (HTTP \(statusCode)). \(message)"
        case let .rateLimitExceeded(statusCode, message):
            "Rate limit exceeded (HTTP \(statusCode)). \(message)"
        case let .serverError(statusCode, message):
            "Server error (HTTP \(statusCode)). \(message)"
        case let .serviceUnavailable(statusCode, message):
            "Service unavailable (HTTP \(statusCode)). \(message)"
        case let .requestTooLarge(statusCode, message):
            "Request too large (HTTP \(statusCode)). \(message)"
        }
    }

    private func friendlyErrorDescription(_ error: Error) -> String {
        // Try to extract useful information from various error types
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet:
                return "No internet connection"
            case .cannotFindHost:
                return "Cannot find host - check the URL"
            case .timedOut:
                return "Request timed out"
            case .cannotConnectToHost:
                return "Cannot connect to host"
            default:
                return "Network error: \(urlError.localizedDescription)"
            }
        }

        return error.localizedDescription
    }
}

enum CodexConnectionPhase: Equatable {
    case idle
    case resolvingExecutable
    case executableUnavailable(message: String)
    case refreshingAuth
    case authRequired(message: String)
    case testingAppServer
    case loggingIn
    case connected(resolvedExecutable: String?)
    case failed(message: String)
}

enum ClaudeCodeCLIStatus: Equatable {
    case unknown
    case probing
    case binaryMissing(message: String)
    case binaryPresent

    var binaryPresent: Bool {
        switch self {
        case .binaryPresent:
            true
        case .unknown, .probing, .binaryMissing:
            false
        }
    }

    var isKnownMissing: Bool {
        if case .binaryMissing = self { return true }
        return false
    }
}

enum ClaudeCompatibleBackendTestResult: Equatable {
    case success(responseTimeMilliseconds: Int)
    case binaryMissing(message: String)
    case backendAuthRejected(message: String)
    case modelNotFound(message: String)
    case networkError(message: String)
    case failed(message: String)

    var isSuccess: Bool {
        if case .success = self { return true }
        return false
    }

    var displayMessage: String {
        switch self {
        case let .success(responseTimeMilliseconds):
            "Backend reachable — responded in \(responseTimeMilliseconds) ms."
        case let .binaryMissing(message),
             let .backendAuthRejected(message),
             let .modelNotFound(message),
             let .networkError(message),
             let .failed(message):
            message
        }
    }
}

enum ClaudeCodeCLIDiagnostics {
    enum AccountStatus {
        case checked(binary: ClaudeCodeCLIStatus, ready: Bool), unverified
    }

    private static func probe(
        _ arguments: [String], timeout: TimeInterval, tail: Int, collector: CLIProcessLogCollector? = nil
    ) async throws -> CLIProcessRunner.Result {
        var config = CLIProcessConfiguration(
            shellLookupMode: .fallbackOnly,
            captureStdoutTailBytes: tail,
            captureStderrTailBytes: tail
        )
        config.logCollector = collector
        config.ensureAdditionalPaths(CLILaunchProfiles.claudeCodeProviderSpecificPaths)
        let runner = CLIProcessRunner(config: config)
        do {
            let result = try await runner.run(
                args: arguments, stdin: nil, outputMode: .none,
                timeout: timeout, cancelChildOnTaskCancellation: true
            )
            await runner.cancelAll()
            return result
        } catch {
            await runner.cancelAll()
            throw error
        }
    }

    static func binaryStatus() async -> ClaudeCodeCLIStatus {
        await CLIEnvironmentCache.shared.invalidate()
        guard !Task.isCancelled else { return .unknown }
        let collector = CLIProcessLogCollector()
        collector.append("Claude Code binary probe started")
        do {
            let result = try await probe(["--version"], timeout: 10, tail: 16 * 1024, collector: collector)
            collector.append("Claude Code binary probe exited with status \(result.status)")
            return result.status == 0 ? .binaryPresent : .binaryMissing(message: binaryUnavailableMessage(from: result))
        } catch {
            collector.append("Claude Code binary probe failed: \(error.localizedDescription)")
            return .binaryMissing(message: binaryUnavailableMessage(from: error))
        }
    }

    static func accountStatus(binaryStatus: @Sendable () async -> ClaudeCodeCLIStatus?) async -> AccountStatus {
        let unsupported: Bool
        do {
            let result = try await probe(["auth", "status", "--json"], timeout: 10, tail: 8 * 1024)
            if !result.timedOut,
               let payload = try? JSONSerialization.jsonObject(with: result.stdout) as? [String: Any],
               let loggedIn = payload["loggedIn"] as? Bool
            {
                return .checked(binary: .binaryPresent, ready: loggedIn)
            }
            let diagnostic = String(data: result.stderr + result.stdout, encoding: .utf8)?.lowercased() ?? ""
            guard diagnostic.contains("unknown command") || diagnostic.contains("unknown option") else { return .unverified }
            unsupported = true
        } catch {
            unsupported = false
        }
        // Share the fallback process too. Only older CLIs without auth status can verify by version alone.
        guard !Task.isCancelled, let binary = await binaryStatus() else { return .unverified }
        return .checked(binary: binary, ready: unsupported && binary.binaryPresent)
    }

    static func binaryUnavailableMessage(from result: CLIProcessRunner.Result) -> String {
        if result.timedOut {
            return "Claude Code CLI did not respond to `claude --version` before the timeout. Check that the installed `claude` command can run from Terminal."
        }
        let stderr = String(data: result.stderr.prefix(800), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let stdout = String(data: result.stdout.prefix(800), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let detail = stderr.isEmpty ? stdout : stderr
        guard !detail.isEmpty else {
            return "Claude Code CLI exited with status \(result.status) while running `claude --version`. Check that the installed `claude` command is runnable."
        }
        return "Claude Code CLI is installed but could not run `claude --version` (exit \(result.status)): \(detail)"
    }

    static func binaryUnavailableMessage(from error: Error) -> String {
        if let runnerError = error as? CLIProcessRunnerError {
            switch runnerError {
            case .commandNotFound:
                return "Claude Code CLI isn't installed or isn't on PATH."
            case let .spawnFailed(message):
                return "Claude Code CLI couldn't be launched: \(message)"
            case let .waitFailed(message):
                return "Claude Code CLI couldn't be verified: \(message)"
            case .inputEncodingFailed, .inputWriteFailed:
                return "Claude Code CLI couldn't be verified. Check that the installed `claude` command is runnable."
            }
        }
        let message = friendlyErrorMessage(error)
        let lower = message.lowercased()
        if lower.contains("permission denied") {
            return "Permission denied while launching Claude Code CLI. Ensure the `claude` executable is runnable."
        }
        if lower.contains("no such file or directory") || lower.contains("command not found") || lower.contains("not installed") || lower.contains("not in path") {
            return "Claude Code CLI isn't installed or isn't on PATH."
        }
        return "Claude Code CLI couldn't be verified: \(message)"
    }

    static func compatibleBackendTestResult(from error: Error) -> ClaudeCompatibleBackendTestResult {
        let message = friendlyErrorMessage(error)
        let lower = message.lowercased()
        if looksLikeMissingBinary(error) || lower.contains("not installed") || lower.contains("not in path") {
            return .binaryMissing(message: binaryUnavailableMessage(from: error))
        }
        if lower.contains("401") || lower.contains("403") || lower.contains("unauthorized") || lower.contains("forbidden") || lower.contains("invalid api key") || lower.contains("authentication") || lower.contains("auth") {
            return .backendAuthRejected(message: "Backend rejected the API key. Check the key and auth header style.")
        }
        if lower.contains("404") || lower.contains("not found") || lower.contains("model") && lower.contains("missing") || lower.contains("model_not_found") {
            return .modelNotFound(message: "Backend could not find the configured model. Check the slot mapping or backend model settings.")
        }
        if lower.contains("network") || lower.contains("timed out") || lower.contains("timeout") || lower.contains("cannot connect") || lower.contains("cannot find host") || lower.contains("econnreset") || lower.contains("unreachable") {
            return .networkError(message: "Network error while reaching backend: \(message)")
        }
        return .failed(message: message)
    }

    static func looksLikeMissingBinary(_ error: Error) -> Bool {
        if let runnerError = error as? CLIProcessRunnerError,
           case .commandNotFound = runnerError
        {
            return true
        }
        let message = friendlyErrorMessage(error).lowercased()
        return message.contains("command not found")
            || message.contains("no such file or directory")
            || message.contains("not installed")
            || message.contains("not in path")
            || message.contains("permission denied")
            || message.contains("not executable")
            || message.contains("couldn't be launched")
            || message.contains("could not be launched")
    }

    static func friendlyErrorMessage(_ error: Error) -> String {
        if let providerError = error as? AIProviderError {
            switch providerError {
            case let .invalidConfiguration(detail), let .invalidResponse(detail):
                return detail
            case let .apiError(source):
                return source?.localizedDescription ?? providerError.localizedDescription
            default:
                return providerError.localizedDescription
            }
        }
        return error.localizedDescription
    }
}

struct APIKeychainAccessDiagnostic: Identifiable, Equatable {
    enum Operation: Equatable {
        case loadAPIKey
    }

    enum Reason: Equatable {
        case interactionNotAllowed
        case authenticationFailed
        case userInteractionCancelled
        case keychainError
        case unexpectedError

        var displayMessage: String {
            switch self {
            case .interactionNotAllowed:
                "Keychain access was not allowed without user interaction."
            case .authenticationFailed:
                "Keychain authentication failed."
            case .userInteractionCancelled:
                "Keychain authentication was cancelled."
            case .keychainError:
                "Keychain access failed."
            case .unexpectedError:
                "Secret loading failed."
            }
        }
    }

    let id: UUID
    let provider: AIProviderType?
    let operation: Operation
    let reason: Reason
    let occurredAt: Date

    init(
        id: UUID = UUID(),
        provider: AIProviderType?,
        operation: Operation,
        reason: Reason,
        occurredAt: Date = Date()
    ) {
        self.id = id
        self.provider = provider
        self.operation = operation
        self.reason = reason
        self.occurredAt = occurredAt
    }

    var message: String {
        let providerName = provider?.displayName ?? "Provider"
        return "\(providerName): \(reason.displayMessage)"
    }
}
