import Foundation
import MCP
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptWorkspaceContext

package extension ToolOutputFormatter {
    // MARK: - Prompt

    static func formatPrompt(value: Value) -> [MCP.Tool.Content] {
        // Try envelope first (new format)
        if let envelope = value.decode(ToolResultDTOs.PromptToolEnvelope.self) {
            if let exportReply = envelope.export {
                return formatPromptExport(exportReply)
            } else if let promptReply = envelope.prompt {
                return formatPromptReply(promptReply)
            } else if let presetsList = envelope.presetsList {
                return formatPresetsList(presetsList.presets)
            } else if let selectedPreset = envelope.selectedPreset {
                return formatSelectedPreset(selectedPreset)
            }
        }
        // Fallback: try direct PromptExportReply (legacy)
        if let dto = value.decode(ToolResultDTOs.PromptExportReply.self) {
            return formatPromptExport(dto)
        }
        // Fallback: try direct PromptReply (legacy)
        if let dto = value.decode(ToolResultDTOs.PromptReply.self) {
            return formatPromptReply(dto)
        }
        return formatGeneric(value: value)
    }

    private static func formatPromptExport(_ dto: ToolResultDTOs.PromptExportReply) -> [MCP.Tool.Content] {
        var out: [String] = []
        out.reserveCapacity(10 + dto.files.count * 2)
        out.append("## Prompt Export \(statusIcon(success: true))")
        out.append("- **Path**: `\(dto.path)`")
        if let preset = dto.copyPreset {
            let kindInfo = preset.kind != nil ? " (\(preset.kind!))" : ""
            out.append("- **Copy Preset**: \(preset.name)\(kindInfo)")
        }
        out.append("- **Files**: \(dto.files.count)")
        out.append("- **Tokens**: \(formatTokenCount(dto.tokens))")
        out.append("- **Bytes**: \(dto.bytes)")
        if !dto.files.isEmpty {
            out.append("")
            out.append(contentsOf: selectionFolderGroupedLines(files: dto.files))
        }
        return [.text(text: out.joined(separator: "\n"), annotations: nil, _meta: nil)]
    }

    private static func formatPresetsList(_ presets: [ToolResultDTOs.CopyPresetListItemDTO]) -> [MCP.Tool.Content] {
        var out: [String] = []
        out.reserveCapacity(presets.count * 4 + 5)
        out.append("## Copy Presets \(statusIcon(success: true))")
        out.append("**\(presets.count) presets available**")
        out.append("")

        for preset in presets {
            let icon = preset.icon ?? ""
            let kindInfo = preset.preset.kind != nil ? " (\(preset.preset.kind!))" : ""
            let builtInTag = preset.preset.isBuiltIn ? " [built-in]" : ""
            out.append("### \(icon) \(preset.preset.name)\(kindInfo)\(builtInTag)")
            out.append("- **ID**: `\(preset.preset.id)`")
            if let desc = preset.description, !desc.isEmpty {
                out.append("- \(desc)")
            }

            // Configuration summary
            var config: [String] = []
            if let includeFiles = preset.includeFiles {
                config.append("files: \(includeFiles ? "yes" : "no")")
            }
            if let fileTreeMode = preset.fileTreeMode, fileTreeMode != "auto" {
                config.append("tree: \(fileTreeMode)")
            }
            if let gitInclusion = preset.gitInclusion, gitInclusion != "none" {
                config.append("git: \(gitInclusion)")
            }
            if !config.isEmpty {
                out.append("- Config: \(config.joined(separator: ", "))")
            }
            out.append("")
        }

        return [.text(text: out.joined(separator: "\n"), annotations: nil, _meta: nil)]
    }

    private static func formatSelectedPreset(_ preset: ToolResultDTOs.CopyPresetDescriptorDTO) -> [MCP.Tool.Content] {
        var out: [String] = []
        out.append("## Copy Preset Selected \(statusIcon(success: true))")
        let kindInfo = preset.kind != nil ? " (\(preset.kind!))" : ""
        let builtInTag = preset.isBuiltIn ? " [built-in]" : ""
        out.append("- **Preset**: \(preset.name)\(kindInfo)\(builtInTag)")
        out.append("- **ID**: `\(preset.id)`")
        return [.text(text: out.joined(separator: "\n"), annotations: nil, _meta: nil)]
    }

    private static func formatPromptReply(_ dto: ToolResultDTOs.PromptReply) -> [MCP.Tool.Content] {
        var out: [String] = []
        out.reserveCapacity(18)
        out.append("## Prompt \(statusIcon(success: true))")
        out.append("- **Lines**: \(dto.lines)")

        // Preset information
        if let copyPresetName = dto.copyPresetName,
           let chatPresetName = dto.chatPresetName,
           let chatMode = dto.chatMode
        {
            out.append("")
            out.append("### Active Presets")
            out.append("- **Copy Preset**: \(copyPresetName)")
            out.append("- **Chat Preset**: \(chatPresetName)")
            out.append("- **Chat Mode**: \(chatMode)")
        }

        // Configuration breakdown
        if let includesFiles = dto.includesFiles {
            out.append("")
            out.append("### Configuration")

            // What's included
            var includes: [String] = []
            if includesFiles { includes.append("Files") }
            if dto.includesFileTree == true { includes.append("File Tree") }
            if dto.includesGitDiff == true { includes.append("Git Diff") }
            if dto.includesUserPrompt == true { includes.append("User Prompt") }
            if dto.includesMetaPrompts == true { includes.append("Meta Prompts") }
            if dto.includesStoredPrompts == true { includes.append("Stored Prompts") }

            if !includes.isEmpty {
                out.append("- **Includes**: \(includes.joined(separator: ", "))")
            }

            // Detailed settings
            if let fileTreeMode = dto.fileTreeMode {
                out.append("- **File Tree Mode**: \(fileTreeMode)")
            }
            if let gitInclusion = dto.gitInclusion, gitInclusion != "none" {
                out.append("- **Git Inclusion**: \(gitInclusion)")
            }
        }

        // Token counts
        if let effectiveTokens = dto.effectiveTokens {
            out.append("")
            out.append("### Token Counts")
            out.append("- **Effective Tokens**: \(effectiveTokens) (current context)")
            if let fullFilesTokens = dto.fullFilesTokens, fullFilesTokens != effectiveTokens {
                out.append("- **Full Files Tokens**: \(fullFilesTokens) (if full files included)")
            }
        }

        // Prompt content
        if !dto.prompt.isEmpty {
            out.append("")
            out.append("### Prompt")
            out.append("```text\n\(dto.prompt)\n```")
        }

        return [.text(text: out.joined(separator: "\n"), annotations: nil, _meta: nil)]
    }

    static func formatListModels(value: Value) -> [MCP.Tool.Content] {
        if let dto = value.decode(ToolResultDTOs.ListModelsReply.self) {
            var out: [String] = []
            out.append("## Models \(statusIcon(success: !dto.models.isEmpty))")
            out.append("- **Count**: \(dto.models.count)")
            if !dto.models.isEmpty {
                out.append("")
                for m in dto.models {
                    let modesText: String
                    if let sm = m.supportedModes {
                        var modes: [String] = []
                        if sm.chat { modes.append("chat") }
                        if sm.plan { modes.append("plan") }
                        if sm.review { modes.append("review") }
                        modesText = modes.isEmpty ? "unknown" : modes.joined(separator: ", ")
                    } else {
                        modesText = "unknown"
                    }
                    let descText = (m.description?.isEmpty == false) ? " — \(m.description!)" : ""
                    out.append("- `\(m.id)`: \(m.name) — modes: \(modesText)\(descText)")
                }
            }
            return [.text(text: out.joined(separator: "\n"), annotations: nil, _meta: nil)]
        }
        // Fallbacks: legacy plain list string or array
        if let s = value.stringValue {
            return [.text(text: "## Models \(statusIcon(success: !s.isEmpty))\n\(s)", annotations: nil, _meta: nil)]
        }
        if case let .array(arr) = value {
            let entries: [(id: String, name: String, desc: String?)] = arr.compactMap { v in
                if let o = v.objectValue {
                    let id = o["id"]?.stringValue ?? ""
                    let name = o["name"]?.stringValue ?? ""
                    let desc = o["description"]?.stringValue
                    if id.isEmpty, name.isEmpty { return nil }
                    return (id, name, desc)
                }
                return nil
            }
            if !entries.isEmpty {
                let text = models(entries)
                return [.text(text: text, annotations: nil, _meta: nil)]
            }
        }
        return formatGeneric(value: value)
    }

    static func tokenAccountingSummaryText(_ accounting: ToolResultDTOs.TokenAccountingDTO) -> String {
        var text = "\(accounting.status) from \(accounting.source)"
        if accounting.refreshPending {
            text += "; refresh pending"
        }
        if let incomplete = accounting.incompleteComponents, !incomplete.isEmpty {
            text += "; incomplete: \(incomplete.joined(separator: ", "))"
        }
        return text
    }

    static func selectionTokenTotalIsPending(
        totalTokens: Int?,
        fileCount: Int,
        accounting: ToolResultDTOs.TokenAccountingDTO?
    ) -> Bool {
        guard fileCount > 0 || accounting?.incompleteComponents?.contains("files") == true else { return false }
        guard totalTokens.map({ $0 == 0 }) ?? true else { return false }
        guard let accounting else { return false }
        if accounting.status == "incomplete" { return true }
        if accounting.incompleteComponents?.isEmpty == false { return true }
        let pendingSources: Set = [
            "active_tab_published",
            "bound_tab_cached_state",
            "bound_tab_cache"
        ]
        return accounting.refreshPending && pendingSources.contains(accounting.source)
    }

    /// Formats a SelectionReply to a string for embedding in other responses
    static func formatSelectionReplyToString(_ dto: ToolResultDTOs.SelectionReply) -> String {
        var out: [String] = []
        let fileCount = dto.files?.count ?? 0
        let rangeLookup = selectionRangeLookup(from: dto.fileSlices)
        out.reserveCapacity(12 + fileCount * 3)

        if let summary = dto.summary {
            let totalCount = summary.fullCount + summary.sliceCount + summary.codemapCount
            let countBreakdown = selectionCountBreakdownText(summary)
            if totalCount > 0 {
                if countBreakdown.isEmpty {
                    out.append("- Files: \(totalCount) total")
                } else {
                    out.append("- Files: \(totalCount) total (\(countBreakdown))")
                }
            }
            let totalTokens = dto.totalTokens ?? (summary.fullTokens + summary.sliceTokens + summary.codemapTokens)
            if selectionTokenTotalIsPending(
                totalTokens: totalTokens,
                fileCount: fileCount,
                accounting: dto.tokenAccounting
            ) {
                out.append("- Total tokens: pending (Auto view)")
            } else {
                out.append("- Total tokens: \(totalTokens) (Auto view)")
            }
            let tokenBreakdown = selectionTokenBreakdownText(summary)
            if !tokenBreakdown.isEmpty {
                out.append("- Token breakdown: \(tokenBreakdown)")
            }
        } else {
            if let files = dto.files {
                out.append("- Files: \(files.count)")
            }
            if let total = dto.totalTokens {
                if selectionTokenTotalIsPending(
                    totalTokens: total,
                    fileCount: fileCount,
                    accounting: dto.tokenAccounting
                ) {
                    out.append("- Total tokens: pending (Auto view)")
                } else {
                    out.append("- Total tokens: \(total) (Auto view)")
                }
            }
        }

        if let accounting = dto.tokenAccounting {
            out.append("- Token accounting: \(tokenAccountingSummaryText(accounting))")
        }

        if let files = dto.files, !files.isEmpty {
            out.append("")
            out.append("### Files")
            out.append(contentsOf: selectionFolderGroupedLines(files: files, rangeLookup: rangeLookup))
        } else if let slices = dto.fileSlices, !slices.isEmpty {
            out.append("")
            out.append("### Selection Slices")
            out.append(contentsOf: selectionSlicesLines(slices: slices))
        }

        return out.joined(separator: "\n")
    }

    static func formatManageSelection(args: [String: Value], value: Value) -> [MCP.Tool.Content] {
        if let dto = value.decode(ToolResultDTOs.SelectionReply.self) {
            var out: [String] = []
            let fileCount = dto.files?.count ?? 0
            let blockCount = dto.blocks?.count ?? 0
            out.reserveCapacity(20 + fileCount * 4 + blockCount)

            // Compute totals
            let fileTokens = dto.totalTokens ?? 0
            let autoTotal = dto.tokenStats?.total ?? fileTokens

            let totalPending = selectionTokenTotalIsPending(
                totalTokens: autoTotal,
                fileCount: fileCount,
                accounting: dto.tokenAccounting
            )
            let autoFileTokensPending = selectionTokenTotalIsPending(
                totalTokens: fileTokens,
                fileCount: fileCount,
                accounting: dto.tokenAccounting
            )

            // Header
            out.append("## Selection \(statusIcon(success: true))")
            if totalPending {
                out.append("**Token accounting pending**")
            } else {
                out.append("**\(formatTokenCount(autoTotal)) total tokens**")
            }
            if let accounting = dto.tokenAccounting {
                out.append("Token accounting: \(tokenAccountingSummaryText(accounting))")
            }

            if let ts = dto.tokenStats {
                out.append("")

                if autoFileTokensPending {
                    out.append("Files: pending (\(fileCount) file\(fileCount == 1 ? "" : "s"))")
                } else if ts.files > 0 {
                    out.append("Files: \(formatTokenCount(ts.files))")
                }

                // Other components (compact single line)
                var otherParts: [String] = []
                if let prompt = ts.prompt, prompt > 0 { otherParts.append("prompt \(formatTokenCount(prompt))") }
                if let fileTree = ts.fileTree, fileTree > 0 { otherParts.append("tree \(formatTokenCount(fileTree))") }
                if let meta = ts.meta, meta > 0 { otherParts.append("stored \(formatTokenCount(meta))") }
                if let git = ts.git, git > 0 { otherParts.append("git \(formatTokenCount(git))") }
                if !otherParts.isEmpty {
                    out.append("Other: \(otherParts.joined(separator: ", "))")
                }

            }

            // Invalid paths
            if let invalid = dto.invalidPaths, !invalid.isEmpty {
                out.append("")
                for p in invalid {
                    out.append("Invalid: \(p)")
                }
            }

            let rangeLookup = selectionRangeLookup(from: dto.fileSlices)

            // Folder-grouped file listing
            if let files = dto.files, !files.isEmpty {
                out.append("")
                out.append(contentsOf: selectionFolderGroupedLines(files: files, rangeLookup: rangeLookup))
            } else if let slices = dto.fileSlices, !slices.isEmpty {
                out.append("")
                out.append("### Selection Slices")
                out.append(contentsOf: selectionSlicesLines(slices: slices))
            }

            // File content blocks (if requested)
            if let blocks = dto.blocks, !blocks.isEmpty {
                out.append("")
                out.append("---")
                out.append(blocks.joined(separator: "\n\n"))
            }

            return [.text(text: out.joined(separator: "\n"), annotations: nil, _meta: nil)]
        }
        // Fallbacks unchanged…
        if case let .object(obj) = value {
            var out: [String] = []
            out.append("## Selection")
            if let status = obj["status"]?.stringValue { out.append("Status: \(status)") }
            if let total = obj["total_tokens"]?.intValue ?? Int(obj["totalTokens"]?.stringValue ?? "") {
                out.append("Total tokens: \(total)")
            }
            if let filesArr = obj["files"]?.arrayValue {
                out.append("Files: \(filesArr.count)")
                out.append("")
                for v in filesArr {
                    if let o = v.objectValue {
                        let p = o["path"]?.stringValue ?? ""
                        let t = o["tokens"]?.intValue ?? 0
                        if !p.isEmpty { out.append("  \(p) \u{2014} \(t) tokens") }
                    } else if let p = v.stringValue {
                        out.append("  \(p)")
                    }
                }
            }
            if let invalidArr = obj["invalid_paths"]?.arrayValue, !invalidArr.isEmpty {
                out.append("")
                for v in invalidArr {
                    if let p = v.stringValue { out.append("Invalid: \(p)") }
                }
            }
            return [.text(text: out.joined(separator: "\n"), annotations: nil, _meta: nil)]
        }
        if let s = value.stringValue {
            return [.text(text: "## Selection\n\(s)", annotations: nil, _meta: nil)]
        }
        return formatGeneric(value: value)
    }

    /// Formats token count with thousands separator (fast path avoids NumberFormatter allocation)
    static func formatTokenCount(_ count: Int) -> String {
        if #available(macOS 12.0, iOS 15.0, *) {
            count.formatted(.number.grouping(.automatic))
        } else {
            legacyTokenFormatter.string(from: NSNumber(value: count)) ?? "\(count)"
        }
    }

    private static let legacyTokenFormatter: NumberFormatter = {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.groupingSeparator = ","
        return f
    }()

    /// Formats file render description (full, lines X-Y, or origin for codemaps)
    static func fileRenderDescription(
        info: ToolResultDTOs.SelectedFileInfo,
        fallbackRanges: [ToolResultDTOs.LineRangeDTO]? = nil
    ) -> String {
        let effectiveRanges = info.ranges ?? fallbackRanges
        switch info.renderMode {
        case "full":
            if let effectiveRanges, !effectiveRanges.isEmpty {
                let formatted = formatRanges(effectiveRanges)
                return "lines \(formatted)"
            }
            return "full"
        case "slice":
            if let effectiveRanges, !effectiveRanges.isEmpty {
                let formatted = formatRanges(effectiveRanges)
                return "lines \(formatted)"
            }
            return "slice"
        case "codemap":
            // For codemaps, just show origin since section header says "Codemaps"
            if let origin = info.codemapOrigin {
                switch origin {
                case "auto":
                    return "auto"
                case "manual":
                    return "manual"
                case "selected_mode":
                    return "selected"
                default:
                    return origin
                }
            }
            return ""
        default:
            return info.renderMode
        }
    }
}
