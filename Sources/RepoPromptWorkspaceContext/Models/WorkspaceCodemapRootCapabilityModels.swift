import Foundation

package struct WorkspaceCodemapRootEpoch: Hashable {
    package let rootID: UUID
    package let rootLifetimeID: UUID

    package init(rootID: UUID, rootLifetimeID: UUID) {
        self.rootID = rootID
        self.rootLifetimeID = rootLifetimeID
    }
}
