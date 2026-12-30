import Foundation
import Testing
@testable import Pomodorough

@Suite(.serialized)
@MainActor
struct BackgroundSyncCoordinatorTests {
    @Test
    func hexEncodingAndSilentWakeRouting() async {
        var synced = 0
        let coordinator = BackgroundSyncCoordinator {
            synced += 1
            return true
        }
        let hex = BackgroundSyncCoordinator.hexEncodedToken(Data([0x0a, 0xbc, 0x00, 0xff]))
        #expect(hex == "0abc00ff")

        let ignored = await coordinator.handleSilentWakeNotification(userInfo: ["sync": ["type": "other"]])
        #expect(!ignored)
        #expect(synced == 0)

        let handled = await coordinator.handleSilentWakeNotification(
            userInfo: ["sync": ["type": "sync_v2_head", "logEpoch": 1, "headSeq": 5]]
        )
        #expect(handled)
        #expect(synced == 1)
    }

    @Test
    func shortTokenIsRejectedBeforeNetwork() async {
        let coordinator = BackgroundSyncCoordinator { true }
        let ok = await coordinator.updateAPNsToken(
            Data([0x01, 0x02]),
            baseURL: URL(string: "https://example.invalid")!,
            accessToken: "token",
            deviceID: "dev-1",
            sandbox: true
        )
        #expect(!ok)
    }
}
