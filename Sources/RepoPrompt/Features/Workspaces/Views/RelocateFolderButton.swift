import AppKit
import SwiftUI

/// Points a workspace at a folder that has moved, from Manage Workspaces or from a chat that can't start.
struct RelocateFolderButton: View {
    let path: String
    @Binding var isRelocating: Bool
    @Binding var failure: String?
    let relocate: @MainActor (String, URL) async throws -> Void

    var body: some View {
        Button("Relocate Folder…") {
            let panel = NSOpenPanel()
            panel.message = "Choose the new location of “\(path)”. Saved file selections and presets keep their previous paths."
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.allowsMultipleSelection = false
            guard panel.runModal() == .OK, let url = panel.url else { return }
            isRelocating = true
            Task {
                defer { isRelocating = false }
                do { try await relocate(path, url) } catch { failure = error.localizedDescription }
            }
        }
        .disabled(isRelocating)
    }
}

extension View {
    func relocationFailureAlert(_ failure: Binding<String?>) -> some View {
        alert("Couldn’t relocate folder", isPresented: Binding(
            get: { failure.wrappedValue != nil },
            set: { if !$0 { failure.wrappedValue = nil } }
        )) {
            Button("OK") { failure.wrappedValue = nil }
        } message: {
            Text(failure.wrappedValue ?? "")
        }
    }
}
