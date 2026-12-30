import Testing
@testable import Pomodorough

/// A successful sign-in does not turn cloud sync on, so the screens that show
/// the account must say what is still missing.
@Suite("Signed-in sync hint")
@MainActor
struct SignedInSyncHintTests {
    @Test(arguments: [ReplicationMode.offline, .iroh])
    func cloudLineAsksASignedInPersonToChooseIt(mode: ReplicationMode) {
        #expect(NetworkSectionView.cloudDetail(isSignedIn: true, mode: mode)
            == "You are signed in, but cloud sync is off. Choose this line to sync.")
    }

    @Test func cloudLineIsQuietWhileItSyncsAndAsksForSignInOtherwise() {
        #expect(NetworkSectionView.cloudDetail(isSignedIn: true, mode: .centralized).isEmpty)
        #expect(NetworkSectionView.cloudDetail(isSignedIn: false, mode: .centralized)
            == "Selected, waiting for sign-in. Sign in with Google to start cloud sync.")
        #expect(NetworkSectionView.cloudDetail(isSignedIn: false, mode: .offline)
            == "Sign in with Google to use cloud synchronization.")
    }

    @Test func settingsSaysThatTheAccountDoesNotSyncOnDevice() {
        #expect(SettingsSyncCard.showsCloudSyncOffHint(isSignedIn: true, mode: .offline))
        #expect(!SettingsSyncCard.showsCloudSyncOffHint(isSignedIn: true, mode: .centralized))
        #expect(!SettingsSyncCard.showsCloudSyncOffHint(isSignedIn: true, mode: .iroh))
        #expect(!SettingsSyncCard.showsCloudSyncOffHint(isSignedIn: false, mode: .offline))
    }
}
