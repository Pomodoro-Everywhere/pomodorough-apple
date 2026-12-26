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
        } else {
            GoogleSignInPrompt(isOpening: model.isWorking, signIn: model.signIn)
        }
        Text("Iroh: \(model.irohStatusLabel)")
            .font(.caption)
            .foregroundStyle(PomodoroughTheme.secondaryText)
    }
}
