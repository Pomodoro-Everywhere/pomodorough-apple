import SwiftUI

struct NetworkScreen: View {
    let model: AppModel
    @State private var showsJoinRoom = false
    private let roomName: Binding<String>?
    private let isCreatingRoom: Binding<Bool>?

    init(
        model: AppModel,
        roomName: Binding<String>? = nil,
        isCreatingRoom: Binding<Bool>? = nil
    ) {
        self.model = model
        self.roomName = roomName
        self.isCreatingRoom = isCreatingRoom
    }

    var body: some View {
        ScrollView {
            NetworkSectionView(
                model: model,
                roomName: roomName,
                isCreating: isCreatingRoom
            ) {
                showsJoinRoom = true
            }
            .padding()
            .frame(maxWidth: 760)
            .frame(maxWidth: .infinity)
        }
        .avoidsDisplayDivisions()
        .background(TimerBackdrop())
        .navigationTitle("Sync")
        .inlineNavigationTitleIfSupported()
#if os(iOS)
        // Sync can open directly from Settings, without Account hosting the alert.
        .modifier(ErrorMessageAlert(model: model, host: .accountSheet))
#endif
        .sheet(isPresented: $showsJoinRoom, onDismiss: {
#if os(iOS)
            if model.errorAlertHost == .root { model.errorAlertHost = .accountSheet }
#endif
        }) {
            JoinIrohRoomView(model: model)
        }
    }
}

#if DEBUG
#Preview {
    NavigationStack {
        NetworkScreen(model: AppModel.preview(.signedIn))
    }
}
#endif
