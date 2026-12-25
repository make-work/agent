/// Presentation only: these preferences never authorize or disable a feature.
package enum OptionalToolbarButton: CaseIterable, Hashable {
    case interview
    case computerUse

    var preference: WritableKeyPath<GlobalScalarPreferences.UISettings, Bool?> {
        switch self {
        case .interview: \.showInterviewButton
        case .computerUse: \.showComputerUseButton
        }
    }

    package func isVisible(in shownButtons: Set<Self>, eligible: Bool = true, activeOrBusy: Bool = false) -> Bool {
        eligible && (shownButtons.contains(self) || activeOrBusy)
    }
}
