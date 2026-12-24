import SwiftUI

struct ServicePatternScreen: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @Bindable var model: AppModel

    var body: some View {
        content.navigationTitle("Settings")
    }

    private var content: some View {
        GeometryReader { proxy in
            ScrollView {
                VStack(spacing: 12) {
                    ServicePatternCard(model: model)
                    TimerPreferences(model: model)
                    DeviceRolePicker()
#if os(macOS)
                    MenuBarTimerPicker()
                        .padding(18)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.background, in: .rect(cornerRadius: 22))
#endif
                    AppVersionFooter()
                }
                .padding()
                .padding(.bottom, TabBarScrollInset.bottom(
                    safeBottom: proxy.safeAreaInsets.bottom,
                    isAccessibilitySize: dynamicTypeSize.isAccessibilitySize
                ))
                .frame(maxWidth: 760)
                .frame(maxWidth: .infinity)
            }
        }
        .avoidsDisplayDivisions()
        .background(TimerBackdrop())
        .inlineNavigationTitleIfSupported()
        .primaryRouteAccountToolbar(model: model)
    }
}

#if DEBUG
#Preview {
    NavigationStack {
        ServicePatternScreen(model: AppModel.preview(.populated))
    }
}
#endif
