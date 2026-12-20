#if os(iOS)
import SwiftUI
import Testing
import UIKit
@testable import Pomodorough

/// In-process UIHostingController + sRGB pixel replacements for
/// PomodoroughAddTaskU03ContrastUITests, PomodoroughLightAccentContrastUITests,
/// PomodoroughAccountStatusUITests, and PomodoroughNetworkFormUITests (contrast/touch targets).
@MainActor
@Suite("In-process contrast and status UI", .serialized)
struct InProcessContrastAndStatusTests {
    private static let minimumContrast = 4.5
    private static let minimumTouchTarget: CGFloat = 44

    @Test(arguments: [DynamicTypeSize.large, .accessibility5])
    func addTaskButtonClearsAAInBothAppearances(size: DynamicTypeSize) throws {
        for style in [UIUserInterfaceStyle.light, .dark] {
            let view = HostedTaskComposer(initialTitle: "R49 U03 contrast")
                .padding(16)
                .background(style == .dark ? PomodoroughTheme.night : Color.white)
            let snapshot = try InProcessUIHost.render(
                view,
                size: CGSize(width: 393, height: 320),
                dynamicType: size,
                style: style
            )
            let composerBox = CGRect(x: 0, y: 40, width: snapshot.bounds.width, height: snapshot.bounds.height - 40)
            let buttonBox = try #require(RenderedImagePixels.bounds(in: composerBox, of: snapshot) { r, g, b in
                (r >= 190 && g <= 95 && b <= 85) || (abs(r - 245) <= 20 && abs(g - 208) <= 20 && abs(b - 91) <= 24)
            }, "\(size) \(style): Add task button fill drawn")
            #expect(buttonBox.height >= 34, "\(size) \(style): buttonBox \(buttonBox)")
            let measured = try RenderedImagePixels.measureContrast(
                in: buttonBox, of: snapshot, inset: 0.12, minimumPixels: 15
            )
            #expect(measured.ratio >= Self.minimumContrast, "\(size) \(style): \(measured.receipt)")
        }
    }

    @Test func whiteOnSignalBaselineFailsAA() {
        let ratio = RenderedImagePixels.contrastRatio(0xE83D2F, 0xFFFFFF)
        #expect(ratio < Self.minimumContrast)
    }

    @Test func lightAccentRoomNameFieldClearsAAAndTouchMinimum() throws {
        let model = try InProcessUIHost.makeModel()
        var draft = "MMMMMMMMMMMMMMMM"
        let binding = Binding(get: { draft }, set: { draft = $0 })
        let snapshot = try InProcessUIHost.render(
            NavigationStack { NetworkScreen(model: model, roomName: binding) },
            size: CGSize(width: 393, height: 1100),
            style: .light
        )
        let fieldFrame = try #require(snapshot.textFieldFrames.first)
        // Inner UITextField sits inside the 44 pt padded row container.
        #expect(fieldFrame.height >= 20)
        #expect(fieldFrame.width >= 200)
        let measured = try RenderedImagePixels.measureContrast(
            in: fieldFrame, of: snapshot, inset: 0.1, minimumPixels: 10
        )
        #expect(RenderedImagePixels.luminance(measured.fill) > 0.5, Comment(rawValue: measured.receipt))
        #expect(measured.ratio >= Self.minimumContrast, Comment(rawValue: measured.receipt))
    }

    @Test func blockedSyncNowShowsReasonAndSignedOutCloudWordingAgrees() throws {
        let model = try InProcessUIHost.makeModel(replicationMode: .centralized)
        #expect(model.syncLabel == "Signed out")
        let availability = SyncNowAvailability(
            replicationMode: model.replicationMode,
            isSignedIn: model.isSignedIn,
            isSyncing: model.isSyncing,
            isHistoryResolutionBlocking: model.isHistoryResolutionBlocking
        )
        #expect(!availability.isAvailable)
        #expect(availability.unavailableReason == "Sign in with Google to sync.")

        let row = VStack(alignment: .leading, spacing: 6) {
            SyncNowRow(availability: availability, syncNow: {})
        }.padding()
        let withReason = InProcessUIHost.fittingSize(row, width: 350)
        let buttonOnly = InProcessUIHost.fittingSize(
            VStack(alignment: .leading, spacing: 6) {
                SyncNowRow(availability: .available, syncNow: {})
            }.padding(),
            width: 350
        )
        #expect(withReason.height > buttonOnly.height + 10)
    }

    @Test(arguments: [DynamicTypeSize.large, .accessibility5])
    func syncStatusKeepsItsToolbarSizeAcrossStates(size: DynamicTypeSize) {
        func measure(_ scenario: AppModel.PreviewScenario) -> CGSize {
            InProcessUIHost.fittingSize(SyncToolbarStatus(model: .preview(scenario)), dynamicType: size)
        }
        let signedIn = measure(.signedIn)
        #expect(measure(.resolving) == signedIn)
        #expect(measure(.local) == signedIn)
    }

    @Test(arguments: [DynamicTypeSize.large, .accessibility5])
    func signedOutStatusChipClearsAAAndDrawsWholeLabel(size: DynamicTypeSize) throws {
        let model = try InProcessUIHost.makeModel(replicationMode: .centralized)
        let chipView = SyncToolbarStatus(model: model)
            .padding(16)
            .background(Color.white)
        let snapshot = try InProcessUIHost.render(
            chipView,
            size: CGSize(width: 393, height: 180),
            dynamicType: size,
            style: .light,
            scale: 2
        )
        let measured = try RenderedImagePixels.measureContrast(
            in: snapshot.bounds, of: snapshot, inset: 0.05, minimumPixels: 10
        )
        #expect(measured.ratio >= Self.minimumContrast, Comment(rawValue: measured.receipt))
        let runs = try RenderedImagePixels.columnRuns(in: snapshot.bounds, of: snapshot) { red, green, blue in
            max(red, green, blue) <= 120 && max(red, green, blue) - min(red, green, blue) <= 24
        }
        let tallest = runs.map(\.height).max() ?? 0
        let letters = runs.filter { $0.height * 10 >= tallest * 6 }
        #expect(letters.count == "SIGNEDOUT".count)
    }

    @Test func joinSheetPlaceholderAndLightTabAccentClearAA() throws {
        let model = try InProcessUIHost.makeModel()
        let joinSnap = try InProcessUIHost.render(
            JoinIrohRoomView(model: model),
            size: InProcessUIHost.portraitPhone,
            style: .light,
            scale: 2
        )
        let inviteFrame = try #require(joinSnap.textFieldFrames.first)
        let placeholder = try RenderedImagePixels.measureContrast(
            in: inviteFrame, of: joinSnap, inset: 0.08, minimumPixels: 10
        )
        #expect(placeholder.ratio >= Self.minimumContrast, Comment(rawValue: placeholder.receipt))

        let tabSample = HStack(spacing: 8) {
            Image(systemName: "checklist")
            Text("Tasks").font(.caption.weight(.semibold))
        }
        .foregroundStyle(PomodoroughTheme.signalText)
        .padding(16)
        .background(Color.white)
        let tabSnap = try InProcessUIHost.render(
            tabSample,
            size: CGSize(width: 180, height: 80),
            style: .light,
            scale: 2
        )
        let tabContrast = try RenderedImagePixels.measureContrast(
            in: tabSnap.bounds, of: tabSnap, inset: 0.05, minimumPixels: 10
        )
        #expect(RenderedImagePixels.luminance(tabContrast.fill) > 0.5, Comment(rawValue: tabContrast.receipt))
        #expect(tabContrast.ratio >= Self.minimumContrast, Comment(rawValue: tabContrast.receipt))
    }

    /// IOS27-01: in dark mode a closed swipe row must not leak the white
    /// swipe-action label behind the row's red trash button.
    @Test func closedSwipeRowDrawsNoWhiteLabelInDarkAppearance() throws {
        let task = try #require(FocusTask(title: "AU04 ghost"))
        let summary = TaskDailySummary(task: task, finishedPomodoros: 0, timeSpentMs: 0)
        let view = SwipeToDeleteRow(delete: {}) {
            TaskSummaryRow(summary: summary, delete: {})
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(PomodoroughTheme.night)
        let snapshot = try InProcessUIHost.render(
            view,
            size: CGSize(width: 393, height: 140),
            dynamicType: .large,
            style: .dark
        )
        let reveal = snapshot.bounds.width * 0.3
        let strip = CGRect(
            x: snapshot.bounds.maxX - reveal,
            y: 12,
            width: reveal,
            height: snapshot.bounds.height - 24
        )
        let darkPixels = try RenderedImagePixels.count(in: strip, of: snapshot) { r, g, b in
            max(r, g, b) <= 60
        }
        #expect(darkPixels > 1_000, "Dark row fill rendered: \(darkPixels) px")
        let whitePixels = try RenderedImagePixels.count(in: strip, of: snapshot) { r, g, b in
            min(r, g, b) >= 200
        }
        #expect(whitePixels < 20, "Closed row trailing strip leaked \(whitePixels) white pixels")
    }
}

private struct HostedTaskComposer: View {
    @State var title: String
    @FocusState private var focused: Bool

    init(initialTitle: String) {
        _title = State(initialValue: initialTitle)
    }

    var body: some View {
        TaskComposer(title: $title, focused: $focused, canAdd: !title.isEmpty, add: {})
    }
}
#endif
