import SwiftUI

struct NetworkSectionView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    /// R56-AP10: badge padding scales with the title2 symbol so the circular
    /// container grows cleanly at accessibility text sizes without clipping.
    @ScaledMetric(relativeTo: .title2) private var headerBadgePadding: CGFloat = 10
    @State private var localRoomName = ""
    @State private var localIsCreating = false
    /// Width of the widest mode icon at the current text size; zero until
    /// measured.
    @State private var modeIconColumnWidth: CGFloat = 0

    let model: AppModel
    let join: () -> Void
    private let suppliedRoomName: Binding<String>?
    private let suppliedIsCreating: Binding<Bool>?

    init(
        model: AppModel,
        roomName: Binding<String>? = nil,
        isCreating: Binding<Bool>? = nil,
        join: @escaping () -> Void
    ) {
        self.model = model
        self.join = join
        suppliedRoomName = roomName
        suppliedIsCreating = isCreating
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            header
            modeBoard
                .disabled(isCreating.wrappedValue || model.isLeavingIrohRoom)
            Divider().overlay(PomodoroughTheme.steel.opacity(0.45))
            roomControls
                .disabled(isCreating.wrappedValue || model.isLeavingIrohRoom)
            privacyNote
        }
        .padding(20)
        .foregroundStyle(PomodoroughTheme.panelInk)
        .background {
            RoundedRectangle(cornerRadius: 24)
                .fill(PomodoroughTheme.panelEdge.gradient)
                .overlay {
                    RailwayNetworkLines()
                        .clipShape(.rect(cornerRadius: 24))
                }
        }
        .overlay {
            RoundedRectangle(cornerRadius: 24)
                .stroke(PomodoroughTheme.ticket.opacity(0.5), lineWidth: 1.5)
        }
        .padding(.vertical, 4)
        .animateChange(of: model.replicationMode)
        .animateChange(of: model.preferredRoom)
        .animateChange(of: model.roomInvite)
        .animateChange(of: model.irohStatusLabel)
        .animateChange(of: isCreating.wrappedValue)
        .animateChange(of: model.isLeavingIrohRoom)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Sync settings")
        .confirmationDialog(
            "Leave this Iroh room?",
            isPresented: Binding(
                get: { model.isIrohRoomLeaveConfirmationPresented },
                set: { if !$0 { model.dismissIrohRoomLeaveConfirmation() } }
            )
        ) {
            Button("Leave room", role: .destructive) {
                model.confirmIrohRoomLeave()
            }
            Button("Cancel", role: .cancel) { model.cancelIrohRoomLeave() }
        } message: {
            Text("Leaving restores the workspace you used before joining. The room's retained operation log stays saved on this device so you can return later.")
        }
    }

    private var header: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 12) { headerContent }
            } else {
                HStack(spacing: 14) { headerContent }
            }
        }
    }

    @ViewBuilder
    private var headerContent: some View {
        headerBadge
        VStack(alignment: .leading, spacing: 3) {
            Text("SYNC")
                .font(.caption.monospaced().bold())
                .tracking(1.2)
                .foregroundStyle(PomodoroughTheme.panelAccent)
            Text("Choose how to sync")
                .font(.title3.bold())
            Text("Timer stays usable and saved on this device in every mode.")
                .font(.subheadline)
                .foregroundStyle(PomodoroughTheme.panelDetail)
        }
    }

    private var headerBadge: some View {
        Image(systemName: "point.3.connected.trianglepath.dotted")
            .font(.title2.bold())
            .foregroundStyle(PomodoroughTheme.platformDeep)
            .padding(headerBadgePadding)
            .frame(minWidth: 44, minHeight: 44)
            .background(PomodoroughTheme.ticket, in: .circle)
            .accessibilityHidden(true)
    }

    private var modeBoard: some View {
        VStack(spacing: 8) {
            modeButton(
                .offline,
                symbol: "iphone",
                detail: String(localized: "Save only on this device.")
            )
            modeButton(
                .iroh,
                symbol: "point.3.filled.connected.trianglepath.dotted",
                detail: model.hasIrohRoom
                    ? String(localized: "Sync directly with devices in your room.")
                    : String(localized: "Create or join a room to use this option.")
            )
            modeButton(
                .centralized,
                symbol: "cloud",
                detail: cloudDetail
            )
        }
        .onPreferenceChange(ReplicationModeIconWidthKey.self) { modeIconColumnWidth = $0 }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Sync mode")
    }

    /// IOS27-12: a selected but signed-out Cloud line says that it waits for
    /// sign-in, so it never reads as syncing next to a "Signed out" status.
    private var cloudDetail: String {
        if model.isSignedIn { return String(localized: "Sync through your Pomodorough account.") }
        if model.replicationMode == .centralized {
            return String(localized: "Selected, waiting for sign-in. Sign in with Google to start cloud sync. The timer keeps working on this device.")
        }
        return String(localized: "Sign in with Google to use cloud synchronization.")
    }

    private func modeAccessibilityValue(_ mode: ReplicationMode) -> String {
        guard model.replicationMode == mode else { return String(localized: "Not selected") }
        if mode == .centralized && !model.isSignedIn { return String(localized: "Selected, signed out") }
        return String(localized: "Selected")
    }

    private func modeButton(
        _ mode: ReplicationMode,
        symbol: String,
        detail: String
    ) -> some View {
        let selected = model.replicationMode == mode
        return Button {
            Task { await model.setReplicationMode(mode) }
        } label: {
            ReplicationModeRowLabel(
                symbol: symbol,
                title: mode.title,
                detail: detail,
                isSelected: selected,
                iconColumnWidth: modeIconColumnWidth
            )
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .foregroundStyle(selected ? PomodoroughTheme.platformDeep : PomodoroughTheme.panelInk)
            .background(
                selected ? PomodoroughTheme.ticket : PomodoroughTheme.panel.opacity(0.72),
                in: .rect(cornerRadius: 14)
            )
        }
        .buttonStyle(.plain)
        .disabled(mode == .iroh && !model.hasIrohRoom)
        .accessibilityLabel(mode.title)
        .accessibilityValue(modeAccessibilityValue(mode))
        .accessibilityHint(detail)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: selected)
    }

    private var roomName: Binding<String> {
        suppliedRoomName ?? $localRoomName
    }

    private var isCreating: Binding<Bool> {
        suppliedIsCreating ?? $localIsCreating
    }

    @ViewBuilder
    private var roomControls: some View {
        if let room = model.preferredRoom {
            activeRoomControls(room)
        } else {
            emptyRoomControls
        }
    }

    private func activeRoomControls(_ room: IrohRoomSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            roomSummaryHeader(room)
            roomMetrics(room)
            if room.conflict != nil {
                Label("Immutable-ID conflict. Iroh sync is stopped; rotate to a new room to repair.", systemImage: "exclamationmark.octagon.fill")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(PomodoroughTheme.signalText)
                roomCreationForm(replacingConflict: true)
            } else if model.replicationMode == .iroh {
                createInviteButton
            }
            if let invite = model.roomInvite {
                invitePanel(invite)
            }
            if room.conflict == nil {
                DisclosureGroup(String(localized: "Create another room")) {
                    roomCreationForm()
                }
                .tint(PomodoroughTheme.ticket)
            }
            RoomMembershipActions(
                canLeave: model.replicationMode == .iroh,
                isLeaving: model.isLeavingIrohRoom,
                join: { join() },
                leave: { model.requestIrohRoomLeave() }
            )
        }
    }

    private var emptyRoomControls: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Create or join a room")
                .font(.caption.monospaced().bold())
                .foregroundStyle(PomodoroughTheme.panelAccent)
            roomCreationForm()
            Button { join() } label: {
                // IOS27-18: the label fills the 44 pt touch minimum;
                // the bordered capsule alone was 36 pt tall.
                Label("Join with invite", systemImage: "rectangle.and.text.magnifyingglass")
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(.rect)
            }
            .buttonStyle(.bordered)
        }
    }

    private func roomSummaryHeader(_ room: IrohRoomSnapshot) -> some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 6) {
                    roomIdentity(room)
                    roomStatusLabel(room)
                }
            } else {
                HStack(alignment: .firstTextBaseline) {
                    roomIdentity(room)
                    Spacer()
                    roomStatusLabel(room)
                }
            }
        }
    }

    private func roomIdentity(_ room: IrohRoomSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(room.roomName ?? String(localized: "Unnamed room"))
                .font(.headline)
            Text(String(localized: "Room \(room.roomID.prefix(8))"))
                .font(.caption2.monospaced().bold())
                .foregroundStyle(PomodoroughTheme.panelMuted)
        }
    }

    private func roomStatusLabel(_ room: IrohRoomSnapshot) -> some View {
        Text(model.replicationMode == .iroh ? model.irohStatusLabel : String(localized: "Saved"))
            .font(.caption.monospaced().bold())
            .foregroundStyle(room.conflict == nil ? PomodoroughTheme.panelHealthy : PomodoroughTheme.signalText)
    }

    private func roomMetrics(_ room: IrohRoomSnapshot) -> some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 6) { roomMetricLabels(room) }
            } else {
                HStack(spacing: 18) { roomMetricLabels(room) }
            }
        }
        .font(.caption)
        .foregroundStyle(PomodoroughTheme.panelDetail)
    }

    @ViewBuilder
    private func roomMetricLabels(_ room: IrohRoomSnapshot) -> some View {
        Label("\(room.peerCount) peers", systemImage: "person.2")
        Label("\(room.operationCount) records", systemImage: "tray.full")
    }

    private var createInviteButton: some View {
        Button {
            Task { await model.refreshIrohInvite() }
        } label: {
            // R56-AP09: the touch-target minimum belongs on the label;
            // the bordered-prominent capsule alone was ~34-36 pt tall on iOS.
            Label("Create invite", systemImage: "ticket")
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(.rect)
        }
        .buttonStyle(.borderedProminent)
        .tint(PomodoroughTheme.ticket)
        .foregroundStyle(PomodoroughTheme.platformDeep)
    }

    private func roomCreationForm(replacingConflict: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            TextField(
                replacingConflict ? "Replacement room name (optional)" : "Room name (optional)",
                text: roomName,
                prompt: roomNamePrompt(replacingConflict: replacingConflict)
            )
            .textFieldStyle(.plain)
            .padding(.horizontal)
            // IOS27-18: the rounded-border field was 34 pt tall and cannot
            // grow; this field meets the 44 pt touch minimum.
            .frame(minHeight: 44)
            // The track colour, not `.primary`: inside this card the
            // hierarchical primary is porcelain, which is invisible on the
            // porcelain field.
            .foregroundStyle(PomodoroughTheme.track)
            .background(PomodoroughTheme.porcelain, in: .rect(cornerRadius: 10))
            .accessibilityHint("Optional, up to 64 characters. Room name is display-only.")
            Button {
                let name = roomName.wrappedValue
                isCreating.wrappedValue = true
                Task {
                    _ = await model.createIrohRoom(name: name)
                    isCreating.wrappedValue = false
                }
            } label: {
                Label {
                    if replacingConflict {
                        Text(isCreating.wrappedValue ? String(localized: "Rotating room") : String(localized: "Create replacement room"))
                    } else {
                        Text(isCreating.wrappedValue ? String(localized: "Creating room") : String(localized: "Create Iroh room"))
                    }
                } icon: {
                    Image(systemName: replacingConflict ? "arrow.triangle.2.circlepath" : "plus.circle.fill")
                }
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(.rect)
            }
            .buttonStyle(.borderedProminent)
            .tint(PomodoroughTheme.ticket)
            .foregroundStyle(PomodoroughTheme.platformDeep)
            .disabled(isCreating.wrappedValue || roomName.wrappedValue.unicodeScalars.count > 64)
        }
    }

    /// IOS27-08: the field is porcelain in both appearances, so the
    /// placeholder uses the light-surface grey (about 8.5:1) instead of the
    /// system placeholder (about 1.7:1).
    private func roomNamePrompt(replacingConflict: Bool) -> Text {
        let title: LocalizedStringKey = replacingConflict ? "Replacement room name (optional)" : "Room name (optional)"
        return Text(title).foregroundStyle(PomodoroughTheme.secondaryTextOnLightSurface)
    }

    private func invitePanel(_ invite: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Room invite")
                .font(.caption2.monospaced().bold())
                .foregroundStyle(PomodoroughTheme.panelAccent)
            Text(invite)
                .font(.caption.monospaced())
                .lineLimit(3)
                .textSelection(.enabled)
                .foregroundStyle(PomodoroughTheme.panelDetail)
            ShareLink(item: invite) {
                // R56-AP09: the touch-target minimum belongs on the label;
                // the bordered capsule alone was ~34-36 pt tall on iOS.
                Label("Share invite", systemImage: "square.and.arrow.up")
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(.rect)
            }
            .buttonStyle(.bordered)
            .accessibilityHint("Invite grants full read and write access to this room")
        }
        .padding(12)
        .background(PomodoroughTheme.panelInset.opacity(0.58), in: .rect(cornerRadius: 12))
    }

    private var privacyNote: some View {
        Label {
            Text("Peers may see each other's IP addresses. Relays keep content encrypted but can observe endpoint IDs, addresses, timing, and traffic volume. Anyone with an invite has full room access; v1 has no member revocation.")
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "eye.trianglebadge.exclamationmark")
                .foregroundStyle(PomodoroughTheme.panelAccent)
        }
        .foregroundStyle(PomodoroughTheme.panelDetail)
        .accessibilityElement(children: .combine)
    }
}

/// R55-AU06: the widest of the mode icons, measured at the current text
/// size. A fixed column was narrower than a large icon, which spilled out of
/// it and over the title.
private struct ReplicationModeIconWidthKey: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// Icon, title and detail of one replication mode row. The icons share a
/// column as wide as the widest of them, so the titles line up. At
/// accessibility text sizes the icon sits above the text, which then gets
/// the full row width and wraps between words.
struct ReplicationModeRowLabel: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let symbol: String
    let title: String
    let detail: String
    let isSelected: Bool
    let iconColumnWidth: CGFloat

    var body: some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top, spacing: 12) {
                    icon
                    Spacer(minLength: 6)
                    checkmark
                }
                titleAndDetail
            }
        } else {
            HStack(alignment: .top, spacing: 12) {
                icon.frame(minWidth: iconColumnWidth)
                titleAndDetail
                Spacer(minLength: 6)
                checkmark
            }
        }
    }

    private var icon: some View {
        Image(systemName: symbol)
            .font(.headline)
            .foregroundStyle(isSelected ? PomodoroughTheme.platformDeep : PomodoroughTheme.panelAccent)
            .background {
                GeometryReader { proxy in
                    Color.clear.preference(key: ReplicationModeIconWidthKey.self, value: proxy.size.width)
                }
            }
            .accessibilityHidden(true)
    }

    private var titleAndDetail: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.headline)
                .fixedSize(horizontal: false, vertical: true)
            Text(detail)
                .font(.caption)
                .foregroundStyle(isSelected ? PomodoroughTheme.platform : PomodoroughTheme.panelDetail)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private var checkmark: some View {
        if isSelected {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(PomodoroughTheme.platform)
                .accessibilityHidden(true)
        }
    }
}

#if DEBUG
#Preview {
    NetworkSectionView(model: AppModel.preview(.local), join: {})
        .padding()
}
#endif
