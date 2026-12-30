import SwiftUI
#if os(iOS)
import UIKit
#endif

struct TypedStartField: View {
    let model: AppModel
    @Binding var text: String
    var focus: FocusState<Bool>.Binding
    var onExecuted: ((CoreStartParseOutput) -> Void)? = nil
    var onClose: (() -> Void)? = nil

    @State private var parsed: CoreStartParseOutput?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.breakNight) private var breakNight

    private var surfaceFill: Color {
        if let breakNight { return breakNight.surface.color }
        return colorScheme == .dark ? DialSpec.shortBreak.surface.color : DialSpec.focus.surface.color
    }

    private var previewText: String? {
        parsed.flatMap { TypedStartPreview.text(for: $0, model: model) }
    }

    private var matchedTasks: [FocusTask] {
        guard let ids = parsed?.matches, !ids.isEmpty else { return [] }
        let byID = Dictionary(uniqueKeysWithValues: model.tasks.map { ($0.id.uuidString.lowercased(), $0) })
        return ids.compactMap { byID[$0.lowercased()] }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            inputRow
            if !matchedTasks.isEmpty, focus.wrappedValue {
                matchesList
            }
        }
        .onKeyPress(.escape) {
            guard onClose != nil else { return .ignored }
            close()
            return .handled
        }
        .onChange(of: text, initial: true) { _, newValue in
            parsed = newValue.isEmpty ? nil : model.parseTypedStart(newValue)
        }
        .onChange(of: model.activeTimer?.status) {
            if !text.isEmpty { parsed = model.parseTypedStart(text) }
        }
        .onChange(of: model.tasks) {
            if !text.isEmpty { parsed = model.parseTypedStart(text) }
        }
    }

    private var canSubmit: Bool {
        Self.canSubmit(parsed: parsed, isBlocked: model.isWorkspaceMutationBlocked)
    }

    static func canSubmit(parsed: CoreStartParseOutput?, isBlocked: Bool) -> Bool {
        guard !isBlocked, let parsed else { return false }
        return parsed.action != .none
    }

    static var resignKeyboardAction: @MainActor () -> Void = defaultResignKeyboard

    static func defaultResignKeyboard() {
#if os(iOS)
        let resign: @MainActor () -> Void = {
            for scene in UIApplication.shared.connectedScenes {
                guard let windowScene = scene as? UIWindowScene,
                      windowScene.activationState == .foregroundActive else { continue }
                for window in windowScene.windows where window.isKeyWindow {
                    window.endEditing(true)
                }
            }
            UIApplication.shared.sendAction(
                #selector(UIResponder.resignFirstResponder),
                to: nil,
                from: nil,
                for: nil
            )
        }
        resign()
        DispatchQueue.main.async { resign() }
#endif
    }

    static func resignPlatformKeyboard() {
        resignKeyboardAction()
    }

    private var inputRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                TextField(
                    "",
                    text: $text,
                    prompt: Text(String(localized: "Type to start, for example 50 taxes"))
                        .foregroundStyle(PomodoroughTheme.secondaryText)
                )
                .focused(focus)
                .textFieldStyle(.plain)
                .submitLabel(.go)
                .onSubmit {
#if os(iOS)
                    DispatchQueue.main.async { submit() }
#else
                    submit()
#endif
                }
                .frame(minHeight: 44)
                .accessibilityIdentifier("typed-start-field")

                if !text.isEmpty {
                    submitButton
                }
                if onClose != nil {
                    closeButton
                }
            }
            if let previewText {
                Text(previewText)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(PomodoroughTheme.secondaryText)
                    .lineLimit(2)
                    .accessibilityIdentifier("typed-start-preview")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(surfaceFill, in: .rect(cornerRadius: 22))
    }

    private var submitButton: some View {
        Button {
            submit()
        } label: {
            Image(systemName: "arrow.up.circle.fill")
                .font(.title3)
                .frame(minWidth: 44, minHeight: 44)
        }
        .buttonStyle(.plain)
        .disabled(!canSubmit)
        .accessibilityLabel("Run typed command")
    }

    private var closeButton: some View {
        Button {
            close()
        } label: {
            Image(systemName: "xmark")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(PomodoroughTheme.secondaryText)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Dismiss")
        .accessibilityIdentifier("typed-start-close")
    }

    private func close() {
        text = ""
        parsed = nil
        focus.wrappedValue = false
        Self.resignPlatformKeyboard()
        onClose?()
    }

    private var matchesList: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(matchedTasks) { task in
                Button {
                    text = task.title
                    submit()
                } label: {
                    Text(verbatim: task.title)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .padding(.horizontal, 14)
                }
                .buttonStyle(.plain)
            }
        }
        .background(surfaceFill, in: .rect(cornerRadius: 16))
        .accessibilityIdentifier("typed-start-matches")
    }

    private func submit() {
        let current = text
        guard !current.isEmpty else { return }
        if canSubmit {
            focus.wrappedValue = false
            Self.resignPlatformKeyboard()
        }
        Task {
            if let result = await model.executeTypedStart(current) {
                text = ""
                parsed = nil
                focus.wrappedValue = false
                Self.resignPlatformKeyboard()
                onExecuted?(result)
            }
        }
    }
}
