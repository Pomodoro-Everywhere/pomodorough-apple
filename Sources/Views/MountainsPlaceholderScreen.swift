import SwiftUI

/// Replaced by full Core `history.landscape.v1` Mountains screen in Step 6.
struct MountainsScreen: View {
    let model: AppModel
    let openToday: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Mountains")
                    .font(.title2.weight(.bold))
                Text("\(model.completedFocusCountToday) focus sessions today")
                    .foregroundStyle(PomodoroughTheme.secondaryText)
            }
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .avoidsDisplayDivisions()
        .background(TimerBackdrop())
        .navigationTitle("Mountains")
        .inlineNavigationTitleIfSupported()
    }
}
