import Dispatch
import Foundation

/// Shared global actor for agent sessions and session links.
///
/// The execution mode is read once at launch via a hidden launch setting (never exposed in Settings):
/// - **ON (default):** executes on a dedicated serial `DispatchSerialQueue` off the main thread.
/// - **OFF:** executes on the main thread via `MainActor.sharedUnownedExecutor`.
///
/// Resolution precedence:
/// 1. Launch argument `-agentSessionActorOffMain <value>` or `-agentSessionActorOffMain=<value>`
/// 2. Environment variable `REPOPROMPT_AGENT_SESSION_ACTOR_OFF_MAIN` (`1`/`true`/`yes`/`y`/`on` or `0`/`false`/`no`/`n`/`off`)
/// 3. Default `true` (off-main serial queue)
@globalActor
public actor AgentSessionActor {
    /// Environment variable for selecting the launch execution mode (also used by test runs).
    public static let offMainEnvironmentKey = "REPOPROMPT_AGENT_SESSION_ACTOR_OFF_MAIN"

    /// Hidden launch argument name (`-agentSessionActorOffMain`) for selecting the launch execution mode.
    public static let offMainArgumentKey = "agentSessionActorOffMain"

    /// Default label for the dedicated serial queue when running off the main thread.
    public static let defaultQueueLabel = "com.repoprompt.agent-session-actor"

    /// Process-wide launch decision, evaluated once at launch.
    public static let isRunningOffMain: Bool = resolveOffMainLaunchSetting()

    /// Shared global actor instance backing `@AgentSessionActor`.
    public static let shared = AgentSessionActor(
        runsOffMainThread: isRunningOffMain,
        queueLabel: defaultQueueLabel
    )

    public static var sharedUnownedExecutor: UnownedSerialExecutor {
        shared.unownedExecutor
    }

    private let backingQueue: DispatchSerialQueue?
    private let queueTokenKey: DispatchSpecificKey<UUID>?
    private let queueToken: UUID?

    /// Whether this actor instance executes on its own serial queue (`true`) or on the main thread (`false`).
    public nonisolated let runsOffMainThread: Bool

    /// Test and internal construction seam allowing verification of both ON and OFF modes
    /// without mutating the process-wide `shared` executor.
    package init(
        runsOffMainThread: Bool,
        queueLabel: String = defaultQueueLabel
    ) {
        self.runsOffMainThread = runsOffMainThread
        if runsOffMainThread {
            let queue = DispatchSerialQueue(label: queueLabel, qos: .userInitiated)
            let key = DispatchSpecificKey<UUID>()
            let token = UUID()
            queue.setSpecific(key: key, value: token)
            backingQueue = queue
            queueTokenKey = key
            queueToken = token
        } else {
            backingQueue = nil
            queueTokenKey = nil
            queueToken = nil
        }
    }

    /// Creates an actor instance configured from explicit launch inputs (environment and arguments).
    package static func makeForTesting(
        environment: [String: String] = [:],
        arguments: [String] = [],
        queueLabel: String = "com.repoprompt.agent-session-actor.test"
    ) -> AgentSessionActor {
        AgentSessionActor(
            runsOffMainThread: resolveOffMainLaunchSetting(
                environment: environment,
                arguments: arguments
            ),
            queueLabel: queueLabel
        )
    }

    public nonisolated var unownedExecutor: UnownedSerialExecutor {
        if let backingQueue {
            return backingQueue.asUnownedSerialExecutor()
        }
        return MainActor.sharedUnownedExecutor
    }

    /// Returns whether the current execution context is on this actor's backing serial queue
    /// (when running off-main) or on the main thread (when main-backed).
    package nonisolated func isCurrentExecutionContextOnActor() -> Bool {
        if let queueTokenKey, let queueToken {
            return DispatchQueue.getSpecific(key: queueTokenKey) == queueToken
        }
        return Thread.isMainThread
    }

    /// Executes an operation isolated to this actor instance.
    package func perform<T: Sendable>(
        _ operation: @Sendable (isolated AgentSessionActor) async throws -> T
    ) async rethrows -> T {
        try await operation(self)
    }

    /// Executes a synchronous operation isolated to `@AgentSessionActor`.
    public static func run<T: Sendable>(
        resultType _: T.Type = T.self,
        body: @AgentSessionActor @Sendable () throws -> T
    ) async rethrows -> T {
        try await _runOnActor(body)
    }

    @AgentSessionActor
    private static func _runOnActor<T>(
        _ body: @AgentSessionActor () throws -> T
    ) rethrows -> T {
        try body()
    }

    /// Resolves the hidden launch setting from explicit launch inputs.
    /// Precedence: launch argument > environment variable > default (`true`).
    package static func resolveOffMainLaunchSetting(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        arguments: [String] = ProcessInfo.processInfo.arguments
    ) -> Bool {
        if let parsedArgument = parseArgumentFlag(from: arguments) {
            return parsedArgument
        }
        if let rawEnvironment = environment[offMainEnvironmentKey],
           let parsedEnvironment = parseBooleanFlag(rawEnvironment)
        {
            return parsedEnvironment
        }
        return true
    }

    private static func parseArgumentFlag(from arguments: [String]) -> Bool? {
        let flag = "-\(offMainArgumentKey)"
        let prefix = "\(flag)="
        var resolved: Bool?
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            if argument == flag {
                if index + 1 < arguments.count, let parsed = parseBooleanFlag(arguments[index + 1]) {
                    resolved = parsed
                    index += 2
                    continue
                }
            } else if argument.hasPrefix(prefix) {
                let rawValue = String(argument.dropFirst(prefix.count))
                if let parsed = parseBooleanFlag(rawValue) {
                    resolved = parsed
                }
            }
            index += 1
        }
        return resolved
    }

    private static func parseBooleanFlag(_ raw: String) -> Bool? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "1", "true", "yes", "y", "on":
            true
        case "0", "false", "no", "n", "off":
            false
        default:
            nil
        }
    }
}
