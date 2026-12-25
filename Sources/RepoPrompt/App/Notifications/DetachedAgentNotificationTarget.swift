import Foundation

/// User-facing messaging constants for notification actions targeting detached sessions.
/// The runtime-isolated `AgentNotificationActionTarget` implementation lives in
/// `AgentSessionRuntimeHost+W25RemoteUI.swift` so it flips cleanly with `@AgentSessionActor`.
enum DetachedAgentNotificationTarget {
    /// The reply may have been saved or accepted before the failure, so this must not suggest resending blindly.
    static let unconfirmedReplyMessage = "Couldn't confirm your reply was sent. Open the session in RepoPrompt to check before sending it again."
}
