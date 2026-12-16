import SwiftUI

struct SectionHeading: View {
    let kicker: LocalizedStringKey
    let title: LocalizedStringKey
    let subtitle: LocalizedStringKey

    var body: some View {
        VStack(alignment: .leading) {
            Text(kicker)
                .font(.caption2.monospaced().bold())
                .foregroundStyle(PomodoroughTheme.signalText)
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            Text(subtitle).font(.caption).foregroundStyle(PomodoroughTheme.secondaryText)
        }
    }
}

#if DEBUG
#Preview {
    SectionHeading(
        kicker: "ACCOUNT SYNC", title: "Timer settings",
        subtitle: "Durations and auto-start sync when you sign in."
    )
    .padding()
}
#endif
