import SwiftUI

struct TimerPreferences: View {
    let model: AppModel
    @AppStorage(FocusRain.storageKey, store: DefaultStorageLocation.defaults) private var rain = false

    var body: some View {
        VStack(alignment: .leading) {
            Label("On this device", systemImage: "desktopcomputer.and.macbook").font(.headline)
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
        .animateChange(of: rain)
        .background(.background, in: .rect(cornerRadius: 22))
    }
}
