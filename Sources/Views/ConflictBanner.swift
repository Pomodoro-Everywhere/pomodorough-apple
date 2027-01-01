import SwiftUI

/// The one sync message that needs the person. It has one action: Dismiss
/// for a refused change, or a titled button that opens Account.
struct ConflictBanner: View {
    enum Action {
        case dismiss(() -> Void)
        case open(title: String, perform: () -> Void)
    }

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let message: String
    let action: Action

    init(message: String, dismiss: @escaping () -> Void) {
        self.message = message
        self.action = .dismiss(dismiss)
    }

    init(message: String, actionTitle: String, perform: @escaping () -> Void) {
        self.message = message
        self.action = .open(title: actionTitle, perform: perform)
    }

    static let identifier = "conflict-banner"
    static let dismissIdentifier = "conflict-banner.dismiss"
    static let actionIdentifier = "conflict-banner.action"

    var body: some View {
        content
            .padding()
            .foregroundStyle(.white)
            .background(PomodoroughTheme.danger, in: .rect(cornerRadius: 16))
            // The container keeps Dismiss as its only element and gives UI
            // tests the banner's whole frame.
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier(Self.identifier)
    }

    /// R55-AU11: at accessibility text sizes the icon and Dismiss share the
    /// top row and the text takes the full banner width below them. Beside
    /// both, the text column was so narrow that "attention" broke inside the
    /// word.
    @ViewBuilder private var content: some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top, spacing: 12) {
                    icon
                    Spacer()
                    actionButton
                }
                text
            }
        } else {
            HStack(alignment: .top, spacing: 12) {
                icon
                text
                Spacer()
                actionButton
            }
        }
    }

    private var icon: some View {
        Image(systemName: "arrow.trianglehead.2.clockwise.rotate.90.circle.fill")
            .accessibilityHidden(true)
    }

    private var text: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("Sync needs attention").font(.headline)
            Text(message).font(.subheadline)
        }
        .accessibilityHidden(true)
    }

    @ViewBuilder private var actionButton: some View {
        switch action {
        case .dismiss(let dismiss):
            dismissButton(dismiss)
        case .open(let title, let perform):
            // White fill with danger text keeps the danger/white contrast.
            Button(title, action: perform)
                .buttonStyle(.borderedProminent)
                .tint(.white)
                .foregroundStyle(PomodoroughTheme.danger)
                .accessibilityLabel(Self.accessibilityLabel(message: message, actionTitle: title))
                .accessibilityIdentifier(Self.actionIdentifier)
        }
    }

    @ViewBuilder private func dismissButton(_ dismiss: @escaping () -> Void) -> some View {
#if os(iOS)
        // R55-AU08: the row keeps the glyph's own size, so the banner does
        // not grow when its text is shorter than the touch target. The
        // control floats over that slot from its top-trailing corner and
        // spills its larger target into the banner's padding.
        Image(systemName: "xmark")
            .hidden()
            .accessibilityHidden(true)
            .overlay(alignment: .topTrailing) { dismissControl(dismiss) }
#else
        dismissControl(dismiss)
#endif
    }

    private func dismissControl(_ dismiss: @escaping () -> Void) -> some View {
        Button(action: dismiss) {
            Label("Dismiss", systemImage: "xmark")
                .labelStyle(.iconOnly)
#if os(iOS)
                // The system minimum touch target. The shape keeps the
                // clear part of that frame pressable under any button style.
                .frame(minWidth: 44, minHeight: 44, alignment: .topTrailing)
                .contentShape(.rect)
#endif
        }
        .accessibilityLabel(Self.accessibilityLabel(message: message))
        .accessibilityIdentifier(Self.dismissIdentifier)
    }

    /// R55-AU12: the label's format closes the message with its own
    /// punctuation, so the message's closing punctuation is dropped first.
    /// Otherwise "…was rejected." reads as "…was rejected.. Dismiss".
    static func accessibilityLabel(message: String) -> String {
        String(localized: "Sync needs attention. \(labelClause(message)). Dismiss")
    }

    static func accessibilityLabel(message: String, actionTitle: String) -> String {
        String(localized: "Sync needs attention. \(labelClause(message)). \(actionTitle)")
    }

    /// The message without its trailing closing punctuation (`.`, `?`, `!`,
    /// `…`, `。`, `؟` and every other terminal mark) or trailing whitespace.
    /// Trailing format characters, such as the bidirectional marks and
    /// isolates of right-to-left text, stay at the end so the text keeps its
    /// direction. A message with nothing else is returned unchanged.
    static func labelClause(_ message: String) -> String {
        var clause = Array(message.unicodeScalars)
        var trailingFormat: [Unicode.Scalar] = []
        while let last = clause.last, isTrailingFormat(last) || isClosingMark(last) {
            if isTrailingFormat(last) { trailingFormat.insert(last, at: 0) }
            clause.removeLast()
        }
        guard !clause.isEmpty else { return message }
        var scalars = String.UnicodeScalarView(clause)
        scalars.append(contentsOf: trailingFormat)
        return String(scalars)
    }

    private static func isTrailingFormat(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.generalCategory == .format
    }

    private static func isClosingMark(_ scalar: Unicode.Scalar) -> Bool {
        // Unicode leaves the ellipsis out of Terminal_Punctuation.
        scalar.properties.isTerminalPunctuation
            || scalar == "\u{2026}"
            || scalar.properties.isWhitespace
    }
}

#if DEBUG
#Preview {
    ConflictBanner(message: "A synchronized change was rejected.", dismiss: {})
        .padding()
}
#endif
