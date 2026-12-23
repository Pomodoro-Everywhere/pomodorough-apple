import SwiftUI

struct SyncToolbarStatus: View {
    let model: AppModel

    var body: some View {
        // The status stays a Button when it cannot sync: the iOS 27 glass
        // bar sizes a plain view in the navigation slot to a circle and
        // cuts the label.
        Button {
            Task { await model.sync(force: true) }
        } label: {
            statusLabel
        }
        .accessibilityLabel(String(localized: "Sync status, \(model.syncLabel)"))
        .accessibilityHint(model.isSignedIn ? String(localized: "Sync now") : String(localized: "Sign in to sync across devices"))
        .disabled(!canSync)
    }

    private var canSync: Bool {
        model.isSignedIn && !model.isSyncing && !model.isHistoryResolutionBlocking
    }

    private var statusLabel: some View {
        HStack(spacing: 6) {
            statusIcon
            statusText
        }
        // UIKit resizes the iOS 27 Liquid Glass bar-button capsule on its own
        // timeline; SwiftUI transitions lag behind it and ghost text outside the pill.
        .transaction { $0.animation = nil }
    }

    /// Fixed icon footprint across syncing, healthy, and error states so the
    /// status label never jumps horizontally or cross-fades two icons on top
    /// of each other.
    private var statusIcon: some View {
        Image(systemName: "exclamationmark.triangle.fill")
            .hidden()
            .overlay { Image(systemName: isHealthy ? "checkmark.circle.fill" : "exclamationmark.triangle.fill") }
            .foregroundStyle(statusIconColor)
            .opacity(model.isSyncing ? 0 : 1)
            .overlay {
                if model.isSyncing {
                    ProgressView().controlSize(.small)
                }
            }
            .accessibilityHidden(true)
    }

    /// Adaptive icon foreground: navy in Light Mode / sky in Dark Mode when
    /// healthy (R56-AP11), and adaptive `signalText` when attention is needed.
    var statusIconColor: Color {
        isHealthy ? PomodoroughTheme.syncHealthyStatus : PomodoroughTheme.signalText
    }

    /// IOS27-08: the system dims the label of a disabled bar button to
    /// about 2.3:1. The pinned secondary grey stays above 4.5:1. Keeping a
    /// single Text identity avoids cross-fading outgoing text past the pill.
    private var statusText: some View {
        Text("Resolving history")
            .lineLimit(2, reservesSpace: true)
            .hidden()
            .overlay {
                Text(model.syncLabel)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .minimumScaleFactor(0.85)
            }
            .font(.caption2.monospacedDigit().bold())
            .foregroundStyle(canSync ? AnyShapeStyle(.tint) : AnyShapeStyle(PomodoroughTheme.secondaryText))
    }

    private var isHealthy: Bool {
        model.conflictMessage == nil && !model.isHistoryResolutionBlocking && !model.completionSyncFailed
    }
}

#if DEBUG
#Preview {
    SyncToolbarStatus(model: AppModel.preview(.signedIn))
        .padding()
}
#endif
