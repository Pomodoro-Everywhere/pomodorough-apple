import SwiftUI

/// VoiceOver explains that the disconnected timer may be stale.
struct WatchConnectionNotice: View {
    var body: some View {
        Label("Not connected", systemImage: "iphone.slash")
            .labelStyle(.iconOnly)
            .foregroundStyle(.orange)
            .lineLimit(1)
            .minimumScaleFactor(0.4)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("iPhone unreachable, showing last synced timer")
    }
}
