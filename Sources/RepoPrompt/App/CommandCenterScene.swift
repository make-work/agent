import SwiftUI

struct WindowMenuCommands: Commands {
    @ObservedObject var background: BackgroundProjects

    var body: some Commands {
        CommandGroup(before: .windowList) {
            if !background.projects.isEmpty {
                Menu(BackgroundProjects.menuTitle) {
                    ForEach(background.projects) { project in
                        Button(project.menuTitle) { background.reopen(project.id) }
                    }
                }
            }
            Button("MCP Connections…") {
                MCPBackgroundModeCoordinator.shared.showConnectionsDashboard()
            }
        }
    }
}
