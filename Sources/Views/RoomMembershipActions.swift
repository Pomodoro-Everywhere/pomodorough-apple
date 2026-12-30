import SwiftUI

/// Join and Leave for the current room. The pair shares a row only when
/// both labels fit on one line each; at 375 pt "Join another room" wrapped
/// beside "Leave room" (IOS18-06), so the buttons stack instead.
/// Accessibility sizes always stack.
struct RoomMembershipActions: View {
    let canLeave: Bool
    let isLeaving: Bool
    var hasConflict: Bool = false
    let join: @MainActor () -> Void
    let leave: @MainActor () -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    static func canJoinAnotherRoom(canLeave: Bool) -> Bool {
        !canLeave
    }

    static var leaveBeforeJoiningGuidance: String {
        String(
            localized: "iroh-error.room-already-active",
            defaultValue: "Leave the current room before joining another room."
        )
    }

    static func joinDisabledGuidance(hasConflict: Bool) -> String {
        hasConflict
            ? String(localized: "Create a replacement room above to repair this conflict before joining another room.")
            : leaveBeforeJoiningGuidance
    }

    static func joinAccessibilityHint(canLeave: Bool, hasConflict: Bool) -> String {
        guard canLeave else { return "" }
        return joinDisabledGuidance(hasConflict: hasConflict)
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            if !dynamicTypeSize.isAccessibilitySize {
                HStack { buttons }
            }
            VStack(alignment: .leading, spacing: 12) { buttons }
        }
    }

    @ViewBuilder
    private var buttons: some View {
        // R56-AP09: the touch-target minimum belongs on each label;
        // bordered buttons without it rendered ~34-36 pt tall on iOS.
        Button(action: join) {
            Label("Join another room", systemImage: "arrow.triangle.branch")
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(.rect)
        }
        .buttonStyle(.bordered)
        .disabled(!Self.canJoinAnotherRoom(canLeave: canLeave))
        .accessibilityHint(Self.joinAccessibilityHint(canLeave: canLeave, hasConflict: hasConflict))
        if canLeave {
            Button(role: .destructive, action: leave) {
                Text("Leave room")
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(.rect)
            }
            .buttonStyle(.bordered)
            .disabled(isLeaving)
        }
    }
}

#if DEBUG
#Preview {
    RoomMembershipActions(canLeave: true, isLeaving: false, join: {}, leave: {})
        .padding()
}
#endif
