import SwiftUI

struct DurationPresetList: View {
    let model: AppModel
    @AppStorage("timer.duration.presets", store: DefaultStorageLocation.defaults) private var saved = Data()
    @State private var presets: [DurationValues] = []
    @State private var warning: String?

    var body: some View {
        VStack(alignment: .leading) {
            Text("Duration presets").font(.headline)
            Text("Focus · Short break · Long break, in minutes. Applying a preset updates synced durations.")
                .font(.caption).foregroundStyle(.secondary)
            ForEach(Array(presets.enumerated()), id: \.offset) { _, preset in
                presetRow(preset)
            }
            Button("Save current durations", systemImage: "plus") {
                save(presets + [model.currentDurations])
            }
            .disabled(presets.contains(model.currentDurations) || model.isWorkspaceMutationBlocked)
            if let warning { Text(warning).foregroundStyle(.secondary) }
        }
        .animateChange(of: presets)
        .animateChange(of: warning)
        .animateChange(of: model.currentDurations)
        .onChange(of: saved, initial: true) { _, data in
            do {
                presets = try Self.decode(data)
                warning = nil
            } catch {
                presets = []
                warning = String(localized: "Couldn’t read presets. Saving a new preset will replace them.")
            }
        }
    }

    private func presetRow(_ preset: DurationValues) -> some View {
        let minutes = TimerPhase.allCases.map { (preset.durationMs(for: $0) / DurationValues.wireUnitMs).formatted() }
        let title = minutes.joined(separator: " · ")
        return HStack {
            Button(title) {
                warning = model.applyDurationPreset(preset) ? nil :
                    String(localized: "Couldn’t apply all durations. Check timer settings and try again.")
            }
            .disabled(preset == model.currentDurations || model.isWorkspaceMutationBlocked)
            .accessibilityLabel("Apply preset \(title)")
            Spacer()
            Button(role: .destructive) {
                save(presets.filter { $0 != preset })
            } label: {
                Label("Remove preset \(title)", systemImage: "trash")
                    .labelStyle(.iconOnly)
                    .frame(minWidth: 44, minHeight: 44)
            }
        }
        .buttonStyle(.borderless)
    }

    static func decode(_ data: Data) throws -> [DurationValues] {
        guard !data.isEmpty else { return [] }
        let presets = try JSONDecoder().decode([DurationValues].self, from: data)
        guard presets.allSatisfy(\.isValid) else { throw CocoaError(.coderInvalidValue) }
        return presets
    }

    private func save(_ presets: [DurationValues]) {
        do {
            saved = try JSONEncoder().encode(presets)
            warning = nil
        } catch {
            warning = String(localized: "Couldn’t save presets. Try again.")
        }
    }
}
