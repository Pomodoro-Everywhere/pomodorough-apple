import SwiftUI

struct JoinIrohRoomView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    // Test seam: DEBUG UI tests prefill the invite without focusing the
    // field. Unresolved hypothesis: focusing a field may hang the main
    // thread in a layout loop on narrow (SE-width) simulators; requires
    // physical-SE verification and an Apple Feedback filing before
    // asserting as fact, so the failed-join regression is exercised
    // without summoning the keyboard.
    @State private var inviteText: String = {
#if DEBUG
        ProcessInfo.processInfo.environment["POMODOROUGH_UI_TEST_INVITE"] ?? ""
#else
        ""
#endif
    }()
    @State private var isJoining = false
    @State private var joinError: String?
    @FocusState private var isInviteFocused: Bool
    @State private var minimumInviteFieldHeight: CGFloat = 0
    @State private var joinActionsHeight: CGFloat = 0
    @State private var unobscuredHeight: CGFloat = 0

    let model: AppModel

    var body: some View {
        NavigationStack {
            content
            .navigationTitle("Join room")
            .inlineNavigationTitleIfSupported()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { cancelButton }
            }
#if os(iOS)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .interactiveDismissDisabled(isJoining)
#endif
        }
#if os(iOS)
        // IOS27-02: the sheet always draws the navy railway backdrop, so the
        // bar uses the dark scheme in both appearances. In light mode the
        // system title was black on navy (about 1.3:1).
        .environment(\.colorScheme, .dark)
#endif
        .modifier(ErrorMessageAlert(model: model, host: .joinRoomSheet))
#if os(macOS)
        .frame(minWidth: 520, minHeight: 460)
#endif
    }

    private var cancelButton: some View {
        Button { dismiss() } label: {
#if os(iOS)
            // IOS27-02: the accent tint is 3.7:1 on the navy bar glass.
            Text("Cancel")
                .foregroundStyle(PomodoroughTheme.porcelain.opacity(isJoining ? 0.4 : 1))
#else
            Text("Cancel")
#endif
        }
        .disabled(isJoining)
    }

    private var content: some View {
        ZStack {
            RailwayBackdrop()
            ScrollViewReader { scroller in
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        heading
                        Text("Joining saves your current workspace, downloads the room's fixed genesis and operations, then switches views. Leaving restores your previous workspace unchanged.")
                            .foregroundStyle(PomodoroughTheme.sky)
                            .fixedSize(horizontal: false, vertical: true)
                        inviteField
                            .background(alignment: .top) { minimumInviteFieldProbe }
                            .id(Self.inviteFieldAnchor)
                            .onGeometryChange(for: CGFloat.self, of: \.size.height) { _ in
                                revealInviteField(with: scroller)
                            }
                        if !isJoinActionsDocked { joinActions }
                        Text("Invite contains room secret and peer addresses. Treat it as sensitive. Endpoint secret key never leaves this device.")
                            .font(.footnote)
                            .foregroundStyle(PomodoroughTheme.steel)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(Self.contentPadding)
                    .frame(maxWidth: 620)
                    .frame(maxWidth: .infinity)
                }
                .scrollDismissesKeyboard(.interactively)
                // IOS18-06: the invite field grows to ten lines, which pushed
                // "Validate and join" under the keyboard. A bottom inset rides
                // the keyboard's safe area without inflating the ZStack when
                // docked actions exceed the keyboard-free height on SE landscape.
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    if isJoinActionsDocked { dockedJoinActions }
                }
                .onScrollGeometryChange(for: CGFloat.self, of: \.contentInsets.bottom) { _, _ in
                    revealInviteField(with: scroller)
                }
                .onChange(of: isJoinActionsDocked) {
                    if joinError == nil { revealInviteField(with: scroller) }
                }
            }
        }
        // The stack sits inside the safe area, so its height runs from the
        // navigation bar to the keyboard (or the bottom of the sheet). The
        // dock is an inset of the scroll view inside it, so docking does not
        // change this measure.
        .onGeometryChange(for: CGFloat.self, of: \.size.height) { unobscuredHeight = $0 }
    }

    private static let inviteFieldAnchor = "invite-field"

    /// R55-AU14, R55-AU15: the dock keeps "Validate and join" above the
    /// keyboard only while the field at its minimum height still fits
    /// beside it. At accessibility text sizes the dock (and a join error in
    /// it) is taller than the space the keyboard leaves, and in phone
    /// landscape the keyboard leaves no room for both. The actions then
    /// scroll below the field, so the field keeps the whole visible height.
    /// A field grown past its minimum by a long invite keeps the dock: the
    /// reveal shows its bottom, where the caret is (IOS18-06, R55-AU05).
    /// Both placements have the same width, so the measured action height
    /// does not change when they move.
    private var isJoinActionsDocked: Bool {
        unobscuredHeight > 0
            && minimumInviteFieldHeight > 0
            && minimumInviteFieldHeight + joinActionsHeight <= unobscuredHeight
    }

    /// R55-AU15: phone landscape leaves less height than the four-line
    /// field and its scroll-container padding need, which hid the typed first
    /// line under the navigation bar or pushed actions too far under the
    /// keyboard. The field then starts at one line and still grows to ten.
    private var inviteFieldLineLimit: ClosedRange<Int> {
        minimumInviteFieldHeight + Self.contentPadding <= unobscuredHeight ? 4...10 : 1...10
    }

    /// The field's height at four lines, whatever it holds: the same font
    /// and padding with four non-empty lines (an empty `Text` collapses even
    /// with `reservesSpace`). Hidden; only measured.
    private var minimumInviteFieldProbe: some View {
        Text(verbatim: "A\nA\nA\nA")
            .font(Self.inviteFont)
            .padding(Self.inviteFieldPadding)
            .fixedSize(horizontal: false, vertical: true)
            .hidden()
            .accessibilityHidden(true)
            .onGeometryChange(for: CGFloat.self, of: \.size.height) { minimumInviteFieldHeight = $0 }
    }

    /// R55-AU05: the keyboard, the docked action and its error shrink
    /// the viewport, but the system only scrolls the caret line into
    /// view. On short phones (iPhone SE) the dock then covered the field.
    /// Aligning the field's bottom with the top of the dock leaves taller
    /// phones still: there the target offset clamps to the top of the
    /// content, because the field already fits.
    private func revealInviteField(with scroller: ScrollViewProxy) {
        guard isInviteFocused || joinError != nil else { return }
        // Keep inline errors in view when the dock no longer fits.
        if joinError != nil {
            guard isJoinActionsDocked else { return }
            scroller.scrollTo(Self.inviteFieldAnchor, anchor: .bottom)
        } else {
            withAnimation(reduceMotion ? nil : .default) {
                scroller.scrollTo(Self.inviteFieldAnchor, anchor: .bottom)
            }
        }
    }

    private var dockedJoinActions: some View {
        joinActions
            .padding(.horizontal, 24)
            .frame(maxWidth: 620)
            .frame(maxWidth: .infinity)
            // Matches the bottom of RailwayBackdrop, so scrolled text never
            // shows through the action.
            .background(PomodoroughTheme.platform)
    }

    private var joinActions: some View {
        VStack(alignment: .leading, spacing: 12) {
            joinButton
            joinErrorView
        }
        .padding(.vertical, 12)
        .onGeometryChange(for: CGFloat.self, of: \.size.height) { joinActionsHeight = $0 }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("join-room-actions")
    }

    private var heading: some View {
        HStack(spacing: 14) {
            RouteClockMark(compact: true)
            VStack(alignment: .leading, spacing: 3) {
                Text("Peer transfer")
                    .font(.caption.monospaced().bold())
                    .tracking(1.2)
                    .foregroundStyle(PomodoroughTheme.ticket)
                Text("Join an Iroh room")
                    .font(.title.bold())
                    .foregroundStyle(PomodoroughTheme.porcelain)
            }
        }
    }

    private static let inviteFont = Font.callout.monospaced()
    private static let inviteFieldPadding: CGFloat = 14
    private static let contentPadding: CGFloat = 24

    private var inviteField: some View {
        TextField("pomodorough1.…", text: $inviteText, prompt: invitePrompt, axis: .vertical)
            .lineLimit(inviteFieldLineLimit)
            .font(Self.inviteFont)
            .textFieldStyle(.plain)
            .padding(Self.inviteFieldPadding)
            .foregroundStyle(PomodoroughTheme.track)
            .background(PomodoroughTheme.porcelain, in: .rect(cornerRadius: 14))
            .accessibilityLabel("Room invite")
            .accessibilityHint("Paste complete invite beginning with pomodorough1 dot")
#if os(iOS)
            // IOS27-10: an invite is an exact token; capitals or spelling
            // fixes would corrupt it.
            .textInputAutocapitalization(.never)
#endif
            .autocorrectionDisabled()
            .focused($isInviteFocused)
            .onChange(of: inviteText) { joinError = nil }
    }

    /// IOS27-08: the field stays porcelain in both appearances, so the
    /// placeholder uses the light-surface grey (about 8.5:1) instead of the
    /// system placeholder (about 1.7:1).
    private var invitePrompt: Text {
        Text("pomodorough1.…").foregroundStyle(PomodoroughTheme.secondaryTextOnLightSurface)
    }

    private var joinButton: some View {
        Button {
            isJoining = true
            joinError = nil
            Task {
                if await model.joinIrohRoom(inviteText: inviteText) {
                    dismiss()
                } else if let message = model.errorMessage {
                    // Keep the failure inside the sheet: the global RootView
                    // error alert would displace this sheet and drop the
                    // typed invite (fail-closed join contract).
                    model.errorMessage = nil
                    joinError = message
                }
                isJoining = false
            }
        } label: {
            HStack {
                if isJoining { ProgressView().tint(PomodoroughTheme.platformDeep) }
                Label("Validate and join", systemImage: "arrow.right.circle.fill")
            }
            .frame(maxWidth: .infinity, minHeight: 48)
            // R55-AU03: a plain button hit-tests only drawn content, so the
            // label's shape must cover the whole yellow bar drawn behind it;
            // it also sizes the accessibility frame.
            .contentShape(.rect(cornerRadius: 14))
        }
        .buttonStyle(.plain)
        .font(.headline)
        .foregroundStyle(PomodoroughTheme.platformDeep)
        .background(PomodoroughTheme.ticket, in: .rect(cornerRadius: 14))
        .disabled(isJoining || inviteText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    @ViewBuilder
    private var joinErrorView: some View {
        if let joinError {
            Text(joinError)
                .font(.footnote)
                .foregroundStyle(PomodoroughTheme.signal)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("Join room error")
        }
    }
}

#if DEBUG
#Preview {
    JoinIrohRoomView(model: AppModel.preview(.local))
}
#endif
