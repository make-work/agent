import Foundation
import RepoPromptShared

/// Whether a saved chat applies file edits without a review.
///
/// Minibrain Agent's importer used to save "off" in every chat it copied, whatever the chat had before.
/// Chats saved since then carry `settledMark`. An "off" without it follows the app default when read.
package enum AgentSessionAutoEditPreference {
    package static let defaultsKey = "agentModeAutoEditEnabled"

    /// Saved with every chat and index record. Nil, and so absent, in RepoPrompt CE.
    package static let settledMark: Bool? = MCPFilesystemIdentity.current.mayHaveImportedAutoEditOff ? true : nil

    /// The setting for chats that have none of their own.
    package static func appDefault(
        identity: MCPFilesystemIdentity = .current, defaults: UserDefaults = .standard
    ) -> Bool {
        identity.authorityChoice(defaultsKey, in: defaults, default: true)
    }

    static func loaded(
        _ saved: Bool, isSettled: Bool?, identity: MCPFilesystemIdentity = .current, defaults: UserDefaults = .standard
    ) -> Bool {
        guard !saved, isSettled != true, identity.mayHaveImportedAutoEditOff else { return saved }
        return appDefault(identity: identity, defaults: defaults)
    }
}
