#if os(iOS)
import SwiftUI
import Testing
import UIKit
@testable import Pomodorough

@MainActor
@Suite("In-process contrast and status UI", .serialized)
struct InProcessContrastAndStatusTests {
    private static let minimumContrast = 4.5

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

    @Test func joinSheetPlaceholderAndLightAccentClearAA() throws {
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
    }
}
#endif
