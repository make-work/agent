extension WorkspaceFilesViewModel {
    var visibleRootFolders: [FolderViewModel] {
        rootFolders.filter { !$0.isSystemRoot }
    }
}
