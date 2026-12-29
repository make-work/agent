import AppKit
import SwiftUI

/// Only for checks that can run a model, not sign-in or catalog discovery.
struct ProviderTestButton: View {
    let provider: String
    var savesSettings = false
    var isLoading = false
    var detail: String?
    let action: () -> Void
    @State private var confirming = false

    /// Space and assistive actions can activate a focused button. Return
    /// always belongs to Cancel, even when a different button has focus.
    static func confirm(_ presented: inout Bool, event: NSEvent?, action: () -> Void) {
        guard presented else { return }
        presented = false
        if let event, event.type == .keyDown || event.type == .keyUp,
           [36, 53, 76].contains(event.keyCode)
        {
            return
        }
        action()
    }

    var body: some View {
        Button { confirming = true } label: {
            if isLoading {
                ProgressView("Testing…").controlSize(.small)
            } else if savesSettings {
                Text("Test & Save…").frame(maxWidth: .infinity)
            } else {
                Label("Test Connection…", systemImage: "antenna.radiowaves.left.and.right")
            }
        }
        .disabled(isLoading)
        .accessibilityHint("Review possible usage or charges before sending a test prompt.")
        .sheet(isPresented: $confirming) {
            VStack(alignment: .leading, spacing: 12) {
                let warning = "This sends a test prompt to a model. Requests may count against your plan or incur charges."
                Text("Test \(provider)?").font(.headline)
                Text(warning)
                if let detail {
                    Text(detail)
                }
                HStack {
                    Spacer()
                    Button("Cancel", role: .cancel) { confirming = false }
                        .keyboardShortcut(.defaultAction)
                    Button(savesSettings ? "Send Test & Save" : "Send Test Prompt") {
                        Self.confirm(&confirming, event: NSApp.currentEvent, action: action)
                    }
                    .accessibilityHint(warning)
                }
                .buttonStyle(.bordered)
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(width: 360)
            .padding(20)
            .onExitCommand { confirming = false }
        }
    }
}
