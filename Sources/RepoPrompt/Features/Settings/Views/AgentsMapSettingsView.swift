import RepoPromptDesignSystem
import SwiftUI

struct AgentsMapSettingsView: View {
    @Environment(\.repoPromptFontScalePreset) private var fontPreset

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: fontPreset.scaledClamped(16, max: 24)) {
                VStack(alignment: .leading, spacing: fontPreset.scaledClamped(4, max: 7)) {
                    Text(SettingsTab.agentsMap.title)
                        .font(fontPreset.swiftUIFont(sizeAtNormal: 22, weight: .bold))
                    Text("This connection tells agents which messages come from Agents Map.")
                        .font(fontPreset.swiftUIFont(sizeAtNormal: 12))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                AgentsMapConnectionSection()
            }
            .padding(fontPreset.scaledClamped(20, max: 28))
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
    }
}
