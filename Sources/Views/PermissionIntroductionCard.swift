#if os(iOS) || os(macOS)
import SwiftUI

struct PermissionIntroductionCard: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    /// R56-AP10: clearance around the title2 symbol scales with Dynamic Type
    /// so the icon badge grows past 44 pt at accessibility sizes without clipping.
    @ScaledMetric(relativeTo: .title2) private var iconPadding: CGFloat = 10

    let icon: String
    let title: String
    let detail: String
    let color: Color

    var body: some View {
        cardLayout
            .padding(16)
            .background(PomodoroughTheme.panel.opacity(0.9), in: .rect(cornerRadius: 18))
            .overlay {
                RoundedRectangle(cornerRadius: 18)
                    .stroke(PomodoroughTheme.porcelain.opacity(0.12), lineWidth: 1)
            }
            .accessibilityRepresentation {
                Text(title)
                    .accessibilityValue(detail)
            }
    }

    @ViewBuilder
    private var cardLayout: some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 12) {
                iconBadge
                copy
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            HStack(alignment: .top, spacing: 16) {
                iconBadge
                copy
                Spacer(minLength: 0)
            }
        }
    }

    private var iconBadge: some View {
        Image(systemName: icon)
            .font(.title2)
            .foregroundStyle(PomodoroughTheme.platform)
            .padding(iconPadding)
            .frame(minWidth: 44, minHeight: 44)
            .background(color, in: .rect(cornerRadius: 12))
            .accessibilityHidden(true)
    }

    private var copy: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .font(.headline)
                .foregroundStyle(PomodoroughTheme.panelInk)
            Text(detail)
                .font(.subheadline)
                .foregroundStyle(PomodoroughTheme.panelDetail)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

#if DEBUG
#Preview {
    PermissionIntroductionCard(
        icon: "bell.badge.fill",
        title: "Notifications",
        detail: "Sends an alert when an interval ends.",
        color: PomodoroughTheme.sky
    )
    .padding()
    .background(PomodoroughTheme.platform)
}
#endif
#endif
