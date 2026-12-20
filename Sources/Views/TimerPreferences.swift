import SwiftUI

struct TimerPreferences: View {
    let model: AppModel
    @AppStorage(DialTheme.storageKey, store: DefaultStorageLocation.defaults) private var theme = DialTheme.alpine
    @AppStorage(FocusRain.storageKey, store: DefaultStorageLocation.defaults) private var rain = false

    var body: some View {
        VStack(alignment: .leading) {
            Label("On this device", systemImage: "desktopcomputer.and.macbook").font(.headline)
            Picker("Dial theme", selection: $theme) {
                Text("Alpine").tag(DialTheme.alpine)
                Text("Dusk").tag(DialTheme.dusk)
            }
            .pickerStyle(.segmented)
            Toggle("Soft rain during focus", isOn: $rain)
            Text("Plays while the app is active. Pauses with the timer and stops for breaks.")
                .font(.caption).foregroundStyle(.secondary)
            Divider()
            DurationPresetList(model: model)
            Divider()
            Text("Task order, pins, estimates and completed checkmarks also stay on this device.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding()
        .animateChange(of: theme)
        .animateChange(of: rain)
        .background(.background, in: .rect(cornerRadius: 22))
    }
}
