import SwiftUI

/// Warns that sessions held only by this device cannot reach the account, and
/// offers the one choice that keeps them.
struct UncoveredLocalContentNote: View {
    let model: AppModel

    var body: some View {
        if let content = model.uncoveredLocalContent {
            VStack(alignment: .leading, spacing: 12) {
                if content.holdsSessions {
                    Label {
                        Text(Self.sessionWarning)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(PomodoroughTheme.signalText)
                            .accessibilityHidden(true)
                    }
                    .font(.subheadline)
                }
                Button("Keep data on this device") {
                    Task { await model.setReplicationMode(.offline) }
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .accessibilityHint("Turns off cloud sync and keeps this device's data")
            }
            .foregroundStyle(PomodoroughTheme.panelInk)
        }
    }

    static var sessionLoss: String {
        String(localized: "Sessions saved only on this device will be removed.")
    }

    static var sessionWarning: String {
        String(localized: "Sessions saved only on this device can't move to your account. Every choice above removes them from this device.")
    }
}
