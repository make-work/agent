import AppKit

@MainActor
final class DockMenuController: NSObject {
    private let activateApplication: @MainActor () -> Void
    private let requestNewWindow: @MainActor () -> Void
    private let backgroundProjects: @MainActor () -> [BackgroundProject]
    private let reopenBackgroundProject: @MainActor (UUID) -> Void
    /// Menu items hold their targets weakly.
    private var projectTargets: [ProjectTarget] = []

    init(
        activateApplication: @escaping @MainActor () -> Void = {
            NSApplication.shared.activate(ignoringOtherApps: true)
        },
        requestNewWindow: @escaping @MainActor () -> Void = {
            AppWindowOpener.shared.requestMainWindowFromDock()
        },
        backgroundProjects: @escaping @MainActor () -> [BackgroundProject] = { WindowStatesManager.shared.backgroundProjects() },
        reopenBackgroundProject: @escaping @MainActor (UUID) -> Void
    ) {
        self.activateApplication = activateApplication
        self.requestNewWindow = requestNewWindow
        self.backgroundProjects = backgroundProjects
        self.reopenBackgroundProject = reopenBackgroundProject
        super.init()
    }

    func makeMenu() -> NSMenu {
        let menu = NSMenu()
        let newWindowItem = NSMenuItem(
            title: "New Window",
            action: #selector(openNewWindow(_:)),
            keyEquivalent: ""
        )
        newWindowItem.target = self
        menu.addItem(newWindowItem)
        addBackgroundProjects(to: menu)
        return menu
    }

    private func addBackgroundProjects(to menu: NSMenu) {
        let projects = backgroundProjects()
        projectTargets = projects.map { project in
            ProjectTarget { [weak self] in
                self?.reopenBackgroundProject(project.id)
                self?.activateApplication()
            }
        }
        guard !projects.isEmpty else { return }
        let submenu = NSMenu()
        for (project, target) in zip(projects, projectTargets) {
            let item = NSMenuItem(title: project.menuTitle, action: #selector(ProjectTarget.open(_:)), keyEquivalent: "")
            item.target = target
            submenu.addItem(item)
        }
        let parent = NSMenuItem(title: BackgroundProjects.menuTitle, action: nil, keyEquivalent: "")
        parent.submenu = submenu
        menu.addItem(parent)
    }

    /// The Dock can send an action without its menu item, so each entry's target carries its project.
    @MainActor
    private final class ProjectTarget: NSObject {
        private let action: @MainActor () -> Void

        init(action: @escaping @MainActor () -> Void) {
            self.action = action
        }

        @objc func open(_ sender: Any?) {
            action()
        }
    }

    @objc private func openNewWindow(_ sender: Any?) {
        requestNewWindow()
        activateApplication()
    }
}
