import SwiftUI

struct ServicePatternScreen: View {
    @Bindable var model: AppModel

    var body: some View {
        content.navigationTitle("Settings")
    }

    private var content: some View {
        ScrollView {
            VStack(spacing: 12) {
                if model.syncAttention != nil {
                    SyncAttentionBanner(model: model)
                }
                ServicePatternCard(model: model)
                TimerPreferences(model: model)
                SettingsAppearanceCard()
                DeviceRolePicker()
#if os(macOS)
                MenuBarTimerPicker()
                    .padding(18)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.background, in: .rect(cornerRadius: 22))
#endif
                SettingsSyncCard(model: model)
                AppVersionFooter()
            }
            .padding()
            .frame(maxWidth: 760)
            .frame(maxWidth: .infinity)
        }
        .avoidsDisplayDivisions()
        .background(TimerBackdrop())
        .inlineNavigationTitleIfSupported()
    }
}

#if DEBUG
#Preview {
    NavigationStack {
        ServicePatternScreen(model: AppModel.preview(.populated))
    }
}
#endif
