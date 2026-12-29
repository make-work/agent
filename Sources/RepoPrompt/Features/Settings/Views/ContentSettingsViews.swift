import RepoPromptDesignSystem
import RepoPromptFileSystem
import RepoPromptSettingsCore
import RepoPromptSettingsUI
import RepoPromptShared
import RepoPromptWorkspaceContext
import SwiftUI

struct FilesAndFoldersSettingsView: View {
    @ObservedObject private var globalSettings = GlobalSettingsStore.shared
    private var respectGitignoreBinding: Binding<Bool> {
        Binding(
            get: { globalSettings.respectGitignore() },
            set: { setFileSystemPreference($0, key: "file_system.respect_gitignore", store: { globalSettings.setRespectGitignore($0) }) }
        )
    }

    private var respectRepoIgnoreBinding: Binding<Bool> {
        Binding(
            get: { globalSettings.respectRepoIgnore() },
            set: { setFileSystemPreference($0, key: "file_system.respect_repo_ignore", store: { globalSettings.setRespectRepoIgnore($0) }) }
        )
    }

    private var respectCursorignoreBinding: Binding<Bool> {
        Binding(
            get: { globalSettings.respectCursorignore() },
            set: { setFileSystemPreference($0, key: "file_system.respect_cursorignore", store: { globalSettings.setRespectCursorignore($0) }) }
        )
    }

    private var enableHierarchicalIgnoresBinding: Binding<Bool> {
        Binding(
            get: { globalSettings.enableHierarchicalIgnores() },
            set: { setFileSystemPreference($0, key: "file_system.enable_hierarchical_ignores", store: { globalSettings.setEnableHierarchicalIgnores($0) }) }
        )
    }

    private var skipSymlinksBinding: Binding<Bool> {
        Binding(
            get: { globalSettings.skipSymlinks() },
            set: { setFileSystemPreference($0, key: "file_system.skip_symlinks", store: { globalSettings.setSkipSymlinks($0) }) }
        )
    }

    private var showEmptyFoldersBinding: Binding<Bool> {
        Binding(
            get: { globalSettings.showEmptyFolders() },
            set: { setFileSystemPreference($0, key: "file_system.show_empty_folders", store: { globalSettings.setShowEmptyFolders($0) }) }
        )
    }

    private func setFileSystemPreference(
        _ value: Bool,
        key: String,
        store: (Bool) -> Void
    ) {
        store(value)
        globalSettings.postFileSystemPreferencesDidChange(key: key)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SettingSection(
                title: "Folder scanning",
                description: "Changes refresh open folders in all workspaces."
            ) {
                SettingToggle(
                    title: "Respect .gitignore rules",
                    description: "Turning this off may expose ignored files to agents. Other ignore rules still apply.",
                    isOn: respectGitignoreBinding
                )

                SettingToggle(
                    title: "Respect .repo_ignore rules",
                    description: "Edit .repo_ignore in Ignore Patterns.",
                    isOn: respectRepoIgnoreBinding
                )

                SettingToggle(
                    title: "Respect .cursorignore rules",
                    description: "Turning this off may expose ignored files to agents.",
                    isOn: respectCursorignoreBinding
                )

                SettingToggle(
                    title: "Respect nested ignore files",
                    description: "Apply rules in subfolders too.",
                    isOn: enableHierarchicalIgnoresBinding
                )

                SettingToggle(
                    title: "Follow symbolic links",
                    description: "Links may lead outside a project.",
                    isOn: Binding(
                        get: { !globalSettings.skipSymlinks() },
                        set: { skipSymlinksBinding.wrappedValue = !$0 }
                    )
                )

                SettingToggle(
                    title: "Show empty folders",
                    description: "Display empty folders in workspace folder listings.",
                    isOn: showEmptyFoldersBinding
                )
            }
        }
    }
}

struct PromptPackagingSettingsView: View {
    @ObservedObject var promptViewModel: PromptViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            aiBehaviorSection
            savedPromptsSection
        }
    }

    private var aiBehaviorSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            SettingSection(
                title: "Prompt Packaging",
                description: "Used in copied prompts and chat instructions."
            ) {
                Picker("File path display", selection: $promptViewModel.filePathDisplayOption) {
                    ForEach(FilePathDisplay.allCases, id: \.self) { mode in
                        Text(mode.rawValue)
                    }
                }
                .pickerStyle(.menu)

                SettingToggle(
                    title: "Include datetime in user instructions",
                    description: "Add a timestamp attribute to user instruction tags when packaging prompts.",
                    isOn: $promptViewModel.includeDatetimeInUserInstructions
                )
            }
        }
    }

    // MARK: - Saved Prompts

    private var savedPromptsSection: some View {
        SettingSection(
            title: "Saved Prompts",
            description: "Reset removes all custom prompts."
        ) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    Button("Export Prompts") {
                        let savePanel = NSSavePanel()
                        savePanel.title = "Export Saved Prompts"
                        savePanel.prompt = "Export"
                        savePanel.nameFieldStringValue = "SavedPrompts.json"

                        if savePanel.runModal() == .OK, let url = savePanel.url {
                            do {
                                try promptViewModel.exportPrompts(to: url)
                            } catch {
                                let alert = NSAlert()
                                alert.messageText = "Export Failed"
                                alert.informativeText = error.localizedDescription
                                alert.alertStyle = .warning
                                alert.runModal()
                            }
                        }
                    }
                    .buttonStyle(CustomButtonStyle())
                    .frame(minWidth: 120)

                    Button("Import Prompts") {
                        let openPanel = NSOpenPanel()
                        openPanel.title = "Import Saved Prompts"
                        openPanel.prompt = "Import"
                        openPanel.allowedFileTypes = ["json"]
                        openPanel.canChooseFiles = true
                        openPanel.canChooseDirectories = false

                        if openPanel.runModal() == .OK, let url = openPanel.url {
                            do {
                                let addedCount = try promptViewModel.importPrompts(from: url)
                                let alert = NSAlert()
                                alert.messageText = "Import Complete"
                                alert.informativeText = "Successfully added \(addedCount) new prompt(s)."
                                alert.runModal()
                            } catch {
                                let alert = NSAlert()
                                alert.messageText = "Import Failed"
                                alert.informativeText = error.localizedDescription
                                alert.alertStyle = .warning
                                alert.runModal()
                            }
                        }
                    }
                    .buttonStyle(CustomButtonStyle())
                    .frame(minWidth: 120)

                    Button("Reset Prompts") {
                        let alert = NSAlert()
                        alert.messageText = "Reset Saved Prompts"
                        alert.informativeText = "This will remove all custom prompts and restore the default prompts. This action cannot be undone."
                        alert.alertStyle = .warning
                        alert.addButton(withTitle: "Reset")
                        alert.addButton(withTitle: "Cancel")

                        let response = alert.runModal()
                        if response == .alertFirstButtonReturn {
                            promptViewModel.resetUserPrompts()
                        }
                    }
                    .buttonStyle(CustomButtonStyle())
                    .hoverTooltip("Clears all user-defined prompts and restores the default built-in prompts.")
                    .frame(minWidth: 120)
                }
            }
        }
    }
}

struct WorkspaceLinksSettingsView: View {
    private var canonicalURLPrefix: String {
        "\(AppDeepLinkURLScheme.canonical)://"
    }

    var body: some View {
        SettingSection(
            title: "Open with a link",
            description: "Use \(MCPFilesystemIdentity.current.productDisplayName) links to open folders, select files, seed prompt text, and focus windows from external tools."
        ) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Canonical scheme: \(AppDeepLinkURLScheme.canonical)://")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .textSelection(.enabled)

                VStack(alignment: .leading, spacing: 8) {
                    urlExampleRow(
                        title: "Open a folder",
                        value: "\(canonicalURLPrefix)open//Users/example/Project"
                    )
                    urlExampleRow(
                        title: "Select files and prompt text",
                        value: "\(canonicalURLPrefix)open//Users/example/Project?files=Sources/App.swift,README.md&prompt=Review%20the%20selected%20files"
                    )
                    urlExampleRow(
                        title: "Focus or create an ephemeral workspace",
                        value: "\(canonicalURLPrefix)open//Users/example/Project?workspace=Review&focus=true&ephemeral=true"
                    )
                    urlExampleRow(
                        title: "Create a saved prompt",
                        value: "\(canonicalURLPrefix)prompt?title=Review&content=Review%20the%20current%20selection&focus=true"
                    )
                }

                Text("Supported opener parameters: workspace, files, prompt, focus, ephemeral, and persist. Use \(canonicalURLPrefix) for external links.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
    }

    private func urlExampleRow(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.caption)
                .fontWeight(.semibold)
                .foregroundColor(.secondary)

            HStack(alignment: .top, spacing: 8) {
                Text(value)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .background(Color(NSColor.textBackgroundColor))
                    .cornerRadius(6)

                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(value, forType: .string)
                }
                .buttonStyle(CustomButtonStyle())
                .accessibilityLabel("Copy \(title) link")
            }
        }
    }
}
