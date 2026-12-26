import Foundation

/// User-facing messaging constants for notification actions targeting detached sessions.
/// The runtime-isolated `AgentNotificationActionTarget` implementation lives in
/// `AgentSessionRuntimeHost+W25RemoteUI.swift` so it flips cleanly with `@AgentSessionActor`.
enum DetachedAgentNotificationTarget {
    /// The reply may have been saved or accepted before the failure, so this must not suggest resending blindly.
    static let unconfirmedReplyMessage = "Couldn't confirm your reply was sent. Open the session in RepoPrompt to check before sending it again."
    /// The reply certainly went nowhere, and its text is a draft again.
    static let returnedReplyMessage = "Your reply wasn't sent. It's back in the chat's message field."
}
