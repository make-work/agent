import RepoPromptDesignSystem
import RepoPromptDomainRuntime
import SwiftUI

struct CustomProviderSettingsView: View {
    @ObservedObject var viewModel: APISettingsViewModel

    @State private var showAlert = false
    @State private var alertMessage = ""
    @State private var searchText = ""
    @State private var isValidating = false

    private var filteredModels: [String] {
        let models = viewModel.availableCustomModels
        let searchKey = searchText.lowercased()
        let indexedModels = models.map { model in
            (model: model, key: model.lowercased())
        }
        let sortedModels = indexedModels.sorted { model1, model2 in
            // First sort by enabled status
            if viewModel.isCustomModelEnabled(model1.model) != viewModel.isCustomModelEnabled(model2.model) {
                return viewModel.isCustomModelEnabled(model1.model)
            }
            // Then sort alphabetically within each group
            if model1.key != model2.key {
                return model1.key < model2.key
            }
            return model1.model < model2.model
        }

        if searchKey.isEmpty {
            return Array(sortedModels.prefix(20).map(\.model))
        }
        return sortedModels
            .filter { $0.key.contains(searchKey) }
            .prefix(20)
            .map(\.model)
    }

    var body: some View {
        ScrollView {
            APIProviderSetup(settings: viewModel.featureSettings, feature: .customEndpoint, configured: viewModel.isCustomProviderValid) {
                settingsContent
            }
            .padding(.horizontal)
        }
        .alert(isPresented: $showAlert) {
            Alert(title: Text("Custom API"), message: Text(alertMessage), dismissButton: .default(Text("OK")))
        }
    }

    private func validateProvider(model: String) {
        isValidating = true
        Task {
            defer { isValidating = false }
            // A catalog fetch must never become a model test after a field change.
            guard viewModel.customProviderUserModel.trimmingCharacters(in: .whitespacesAndNewlines) == model else { return }
            do {
                guard try await viewModel.validateCustomProvider() else { return }
                alertMessage = "Custom provider saved."
            } catch {
                alertMessage = "Error validating custom provider: \(error.localizedDescription)"
            }
            showAlert = true
        }
    }

    private var settingsContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Use a trusted OpenAI-compatible endpoint. It receives your key and prompts.")
            TextField("https://api.example.com/v1", text: $viewModel.customProviderURL)
                .textFieldStyle(RoundedBorderTextFieldStyle())

            ProviderHTTPConsentView(endpoint: viewModel.customProviderConsentURL, consentEndpoint: Binding(
                get: { viewModel.customProviderHTTPConsentEndpoint },
                set: { endpoint in
                    isValidating = true
                    Task {
                        defer { isValidating = false }
                        do { try await viewModel.setCustomProviderHTTPConsent(endpoint) }
                        catch {
                            alertMessage = "Could not update HTTP consent: \(error.localizedDescription)"
                            showAlert = true
                        }
                    }
                }
            ))
            .disabled(isValidating)

            SecureField("API Key", text: $viewModel.customProviderApiKey)
                .textFieldStyle(RoundedBorderTextFieldStyle())

            TextField("Preferred model ID (optional)", text: $viewModel.customProviderUserModel)
                .textFieldStyle(RoundedBorderTextFieldStyle())
            Text("Leave blank to fetch models. If the provider can’t list models, enter an ID to test it directly.").font(.caption).foregroundColor(.secondary)

            HStack {
                Text("Default Output Max Tokens:")
                TextField("e.g., 8192", text: $viewModel.customProviderMaxTokensString)
                    .textFieldStyle(RoundedBorderTextFieldStyle())
                    .frame(maxWidth: 100)
                Button(action: {
                    Task {
                        do {
                            try await viewModel.saveCustomProviderMaxTokens()
                            alertMessage = "Maximum token limit updated."
                        } catch {
                            alertMessage = "Failed to save max tokens: \(error.localizedDescription)"
                        }
                        showAlert = true
                    }
                }) {
                    Image(systemName: "tray.and.arrow.down")
                        .frame(width: 16, height: 16)
                }
                .disabled(!viewModel.isCustomProviderValid || isValidating)
                .buttonStyle(CustomButtonStyle())
            }
            Text("Set to 0 for model default. Increase if outputs are cut off.").font(.caption).foregroundColor(.secondary)

            Toggle("Content-Type header", isOn: $viewModel.customProviderIncludeContentType)
            HStack {
                Group {
                    let model = viewModel.customProviderUserModel.trimmingCharacters(in: .whitespacesAndNewlines)
                    if model.isEmpty {
                        Button("Fetch Models & Save") { validateProvider(model: "") }
                    } else {
                        ProviderTestButton(provider: "custom model \(model)", savesSettings: true) {
                            validateProvider(model: model)
                        }
                    }
                }
                .disabled(isValidating)
                .buttonStyle(.bordered)
                if isValidating {
                    ProgressView().controlSize(.small)
                }

                Button("Delete Provider") {
                    Task {
                        do {
                            try await viewModel.deleteCustomProvider()
                            alertMessage = "Custom provider deleted"
                        } catch {
                            alertMessage = "Failed to delete custom provider: \(error.localizedDescription)"
                        }
                        showAlert = true
                    }
                }
                .disabled(!viewModel.isCustomProviderValid || isValidating)
                .buttonStyle(.bordered)
            }

            if viewModel.isCustomProviderValid {
                modelListSection
            } else {
                Spacer()
            }
        }
    }

    private var modelListSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Available Models").font(.headline)

            TextField("Search models...", text: $searchText)
                .textFieldStyle(RoundedBorderTextFieldStyle())
                .padding(.bottom, 8)

            if viewModel.availableCustomModels.isEmpty {
                Text("No models available")
                    .foregroundColor(.secondary)
                Spacer()
            } else {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(filteredModels, id: \.self) { model in
                        modelRow(model)
                    }

                    if viewModel.availableCustomModels.count > 20 {
                        Text("Showing first 20").font(.caption).foregroundColor(.secondary).padding(.vertical, 8)
                    }
                }
            }
        }
    }

    private func modelRow(_ model: String) -> some View {
        HStack {
            Button(action: {
                Task { await viewModel.toggleCustomModel(model) }
            }) {
                Image(systemName: viewModel.isCustomModelEnabled(model) ? "minus.circle.fill" : "plus.circle")
                    .foregroundColor(viewModel.isCustomModelEnabled(model) ? .red : .blue)
            }
            .buttonStyle(PlainButtonStyle())

            Text(model)

            if viewModel.isCustomModelEnabled(model) {
                Text("Enabled")
                    .font(.caption)
                    .foregroundColor(.green)
            }
        }
        .padding(.vertical, 4)
    }
}
