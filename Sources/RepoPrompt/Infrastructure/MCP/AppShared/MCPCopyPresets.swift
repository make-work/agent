import Foundation
import MCP
import RepoPromptSettingsCore

/// Finds and describes copy presets for the `prompt` and `workspace_context` tools.
enum MCPCopyPresets {
    /// Selector for identifying a copy preset via MCP args
    struct Selector {
        var id: UUID?
        var kind: CopyPresetKind?
        var name: String?
    }

    /// Parses a copy_preset arg value into a selector.
    /// Accepts either a string (UUID, kind, or name) or an object with id/kind/name keys.
    static func selector(from value: Value?) -> Selector? {
        guard let value else { return nil }

        // Handle string shorthand
        if let str = value.stringValue {
            let trimmed = str.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }

            // Try UUID first
            if let uuid = UUID(uuidString: trimmed) {
                return Selector(id: uuid, kind: nil, name: nil)
            }

            // Try CopyPresetKind (case-insensitive)
            let lowercased = trimmed.lowercased()
            for kind in CopyPresetKind.allCases {
                if kind.rawValue.lowercased() == lowercased {
                    return Selector(id: nil, kind: kind, name: nil)
                }
            }

            // Fallback to name
            return Selector(id: nil, kind: nil, name: trimmed)
        }

        // Handle object
        if case let .object(obj) = value {
            var selector = Selector()

            if let idStr = obj["id"]?.stringValue, let uuid = UUID(uuidString: idStr) {
                selector.id = uuid
            }

            if let kindStr = obj["kind"]?.stringValue {
                let lowercased = kindStr.lowercased()
                for kind in CopyPresetKind.allCases {
                    if kind.rawValue.lowercased() == lowercased {
                        selector.kind = kind
                        break
                    }
                }
            }

            if let nameStr = obj["name"]?.stringValue {
                selector.name = nameStr.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines)
            }

            // Return nil if all fields are empty
            if selector.id == nil, selector.kind == nil, selector.name?.isEmpty ?? true {
                return nil
            }

            return selector
        }

        return nil
    }

    /// Resolves a preset selector to an actual CopyPreset.
    /// Resolution priority: id → kind → name (case-insensitive).
    static func preset(for selector: Selector) async -> CopyPreset? {
        if selector.id == nil, let kind = selector.kind {
            return BuiltInCopyPresets.preset(for: kind)
        }
        let presets = await CopyPresetManager.currentPresets()
        if let id = selector.id {
            return presets.first { $0.id == id }
        }

        // Try by name (case-insensitive)
        if let name = selector.name, !name.isEmpty {
            let lowercased = name.lowercased()
            return presets.first {
                $0.name.lowercased() == lowercased
            }
        }

        return nil
    }

    // MARK: - DTO Conversion Helpers

    /// Converts a CopyPreset to a compact descriptor DTO
    static func descriptor(_ preset: CopyPreset) -> ToolResultDTOs.CopyPresetDescriptorDTO {
        ToolResultDTOs.CopyPresetDescriptorDTO(
            id: preset.id.uuidString,
            name: preset.name,
            kind: preset.builtInKind?.rawValue,
            isBuiltIn: preset.isBuiltIn
        )
    }

    /// Converts a CopyPreset to a full list item DTO with all configuration fields
    static func listItem(_ preset: CopyPreset) -> ToolResultDTOs.CopyPresetListItemDTO {
        ToolResultDTOs.CopyPresetListItemDTO(
            preset: descriptor(preset),
            description: preset.description,
            icon: preset.icon,
            includeFiles: preset.includeFiles,
            includeUserPrompt: preset.includeUserPrompt,
            includeMetaPrompts: preset.includeMetaPrompts,
            includeFileTree: preset.includeFileTree,
            fileTreeMode: preset.fileTreeMode?.rawValue,
            gitInclusion: preset.gitInclusion?.rawValue
        )
    }

    /// Builds a CopyPresetContextDTO showing active and effective presets
    static func context(
        active: CopyPreset,
        effective: CopyPreset
    ) -> ToolResultDTOs.CopyPresetContextDTO {
        ToolResultDTOs.CopyPresetContextDTO(
            active: descriptor(active),
            effective: descriptor(effective),
            isOverridden: active.id != effective.id
        )
    }

    /// Builds the full list of available presets as DTOs
    static func list() async -> [ToolResultDTOs.CopyPresetListItemDTO] {
        await CopyPresetManager.currentPresets().map { listItem($0) }
    }

    /// `copy_preset`: nil when the caller named none.
    static func named(_ value: Value?) async throws -> CopyPreset? {
        guard let selector = Self.selector(from: value) else { return nil }
        guard let preset = await Self.preset(for: selector) else { throw MCPError.invalidParams("copy_preset not found") }
        return preset
    }

    /// `select_preset`: the caller must name one.
    static func required(_ value: Value?) async throws -> CopyPreset {
        guard let selector = Self.selector(from: value) else {
            throw MCPError.invalidParams("preset parameter required for select_preset (UUID, kind, or name)")
        }
        guard let preset = await Self.preset(for: selector) else { throw MCPError.invalidParams("preset not found") }
        return preset
    }
}

extension MCPServerViewModel {
    /// Configuration for computing selection projection under a copy preset
    struct CopyPresetProjectionConfig {
        let includeFiles: Bool
    }

    /// Builds a projection config from a resolved prompt context
    nonisolated func projectionConfig(from resolved: PromptContextResolved) -> CopyPresetProjectionConfig {
        CopyPresetProjectionConfig(
            includeFiles: resolved.includeFiles
        )
    }
}
