import AppKit
import Carbon.HIToolbox
import KeyboardShortcuts
import RepoPromptDesignSystem
import RepoPromptSettingsCore
import SwiftUI

/// User-assignable bindings that are dispatched by the focused view instead of Carbon.
///
/// Carbon hot keys swallow their key everywhere in the app, so contextual commands (Queue message in
/// the composer) would break ordinary typing if registered there.
/// These names live in the Settings catalog like every other binding, but the coordinator keeps them
/// unregistered and the owning view matches the current assignment itself.
enum LocalKeyboardShortcut {
    static let names: [KeyboardShortcuts.Name] = [.queueMessage]

    /// Local bindings honor the Settings master switch like every other catalog row.
    @MainActor
    static var isEnabled: Bool {
        GlobalSettingsStore.shared.enableKeyboardShortcuts()
    }

    /// Whether `event` is the current, enabled assignment for `name`. Keypad Enter matches Return.
    @MainActor
    static func matches(_ event: NSEvent, _ name: KeyboardShortcuts.Name) -> Bool {
        guard isEnabled, let shortcut = KeyboardShortcuts.getShortcut(for: name) else { return false }
        return matches(event, shortcut)
    }

    static func matches(_ event: NSEvent, _ shortcut: KeyboardShortcuts.Shortcut) -> Bool {
        guard event.type == .keyDown else { return false }
        let relevant: NSEvent.ModifierFlags = [.command, .option, .control, .shift]
        return normalizedKeyCode(Int(event.keyCode)) == normalizedKeyCode(shortcut.carbonKeyCode)
            && event.modifierFlags.intersection(relevant) == shortcut.modifiers.intersection(relevant)
    }

    /// Return and keypad Enter are one key for these commands, whichever was recorded.
    private static func normalizedKeyCode(_ keyCode: Int) -> Int {
        keyCode == kVK_ANSI_KeypadEnter ? kVK_Return : keyCode
    }
}

/// Limit shortcut remap updates to the hint instead of invalidating the editor.
private struct LocalShortcutTooltip: ViewModifier {
    let title: String
    let name: KeyboardShortcuts.Name
    @ObservedObject var display = GlobalKeyboardShortcutsCoordinator.shared.bindingDisplay

    func body(content: Content) -> some View {
        let key = display.localLabel(for: name)
        content.hoverTooltip(key.isEmpty ? title : "\(title) (\(key))")
    }
}

extension View {
    func localShortcutTooltip(_ title: String, for name: KeyboardShortcuts.Name) -> some View {
        modifier(LocalShortcutTooltip(title: title, name: name))
    }
}
