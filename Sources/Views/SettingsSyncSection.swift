import SwiftUI

struct SettingsAppearanceCard: View {
    @AppStorage(AppAppearancePreference.storageKey, store: DefaultStorageLocation.defaults)
    private var appearance = AppAppearancePreference.system

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Appearance", systemImage: "circle.lefthalf.filled")
                .font(.headline)
            Picker("Appearance", selection: $appearance) {
                ForEach(AppAppearancePreference.allCases) { option in
                    Text(option.title).tag(option)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityLabel("Appearance")
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background, in: .rect(cornerRadius: 22))
    }
}

struct SettingsSyncCard: View {
    let model: AppModel
    @State private var showsJoinRoom = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            statusRows
            NavigationLink {
                AccountView(model: model, embedded: true)
            } label: {
                Label("Account & notifications", systemImage: "person.crop.circle")
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            }
            NavigationLink {
                NetworkScreen(model: model)
            } label: {
                Label("Sync & rooms", systemImage: "network")
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background, in: .rect(cornerRadius: 22))
        .sheet(isPresented: $showsJoinRoom) { JoinIrohRoomView(model: model) }
        .accessibilityIdentifier("settings.sync-section")
    }

    private var header: some View {
        HStack {
            Label("Sync", systemImage: "arrow.triangle.2.circlepath")
                .font(.headline)
            Spacer()
            Text(model.syncLabel)
                .font(.subheadline)
                .foregroundStyle(
                    model.syncAttention != nil ? PomodoroughTheme.signalText : PomodoroughTheme.secondaryText
                )
        }
    }

    @ViewBuilder
    private var statusRows: some View {
        if let user = model.user {
            Text(user.email)
                .font(.subheadline)
                .foregroundStyle(PomodoroughTheme.secondaryText)
            if Self.showsCloudSyncOffHint(isSignedIn: model.isSignedIn, mode: model.replicationMode) {
                Text("You are signed in, but cloud sync is off. Choose Pomodorough Cloud in Sync & rooms to sync.")
                    .font(.subheadline)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } else {
            GoogleSignInPrompt(isOpening: model.isWorking, signIn: model.signIn)
        }
        irohSummaryRow
    }

    @ViewBuilder
    private var irohSummaryRow: some View {
        if model.replicationMode == .iroh, let room = model.activeRoom {
            HStack(spacing: 6) {
                Text(room.roomName ?? String(localized: "Unnamed room"))
                Text(verbatim: "·")
                Text("\(room.peerCount) peers")
            }
            .font(.caption)
            .foregroundStyle(PomodoroughTheme.secondaryText)
        } else if model.replicationMode != .iroh, model.preferredRoom != nil {
            Text("Iroh: \(String(localized: "Saved"))")
                .font(.caption)
                .foregroundStyle(PomodoroughTheme.secondaryText)
        }
    }

    /// Signing in does not choose a sync mode. A room is a deliberate choice,
    /// so only the on-device mode explains why the account does not sync.
    static func showsCloudSyncOffHint(isSignedIn: Bool, mode: ReplicationMode) -> Bool {
        isSignedIn && mode == .offline
    }

    static func showsSavedIrohRow(mode: ReplicationMode, preferredRoom: IrohRoomSnapshot?) -> Bool {
        mode != .iroh && preferredRoom != nil
    }

    static func showsActiveRoomRow(mode: ReplicationMode, activeRoom: IrohRoomSnapshot?) -> Bool {
        mode == .iroh && activeRoom != nil
    }
}
