import SwiftUI

struct TodayEstimateSheet: View {
    let model: AppModel
    let task: FocusTask
    @Environment(\.dismiss) private var dismiss

    private var estimateBinding: Binding<Int> {
        Binding(
            get: { model.dayPlanState.estimate(for: task.id) ?? 0 },
            set: { value in
                model.setPlanEstimate(value == 0 ? nil : value, for: task.id)
            }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(task.title).font(.headline)
            Stepper(value: estimateBinding, in: 0...12) {
                if estimateBinding.wrappedValue == 0 {
                    Text("No estimate")
                } else {
                    Text("Estimated sessions: \(estimateBinding.wrappedValue)")
                }
            }
            Button("Done") { dismiss() }
                .primaryActionButtonStyle()
        }
        .padding()
        .presentationDetents([.medium, .large])
    }
}
