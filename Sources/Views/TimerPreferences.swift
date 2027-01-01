import SwiftUI

struct TimerPreferences: View {
    let model: AppModel
    @AppStorage(FocusRain.storageKey, store: DefaultStorageLocation.defaults) private var rain = false
    @AppStorage(FlowModePreference.storageKey, store: DefaultStorageLocation.defaults) private var flowMode = false

    var body: some View {
        VStack(alignment: .leading) {
            Label("On this device", systemImage: "desktopcomputer.and.macbook").font(.headline)
            Toggle(FlowModePreference.settingTitle, isOn: $flowMode)
            Toggle("Soft rain during focus", isOn: $rain)
            Divider()
            DurationPresetList(model: model)
        }
        .padding()
        .animateChange(of: rain)
        .animateChange(of: flowMode)
        .background(.background, in: .rect(cornerRadius: 22))
    }
}
