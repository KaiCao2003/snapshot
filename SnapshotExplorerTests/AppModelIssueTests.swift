import Testing
@testable import SnapshotExplorer

@MainActor
struct AppModelIssueTests {
    @Test func ordinaryMountFailureDoesNotBlameAuthentication() {
        let issue = AppModel.UserFacingIssue.snapshots(
            SnapshotMountManagerError.mountFailed("No such file or directory")
        )

        #expect(issue.recoverySuggestion?.contains("does not need to be reconnected") == true)
        #expect(issue.recoverySuggestion?.contains("renew its SMB session") == false)
    }

    @Test func authenticationFailureStillSuggestsFinderReconnect() {
        let issue = AppModel.UserFacingIssue.snapshots(
            SnapshotMountManagerError.mountVerificationFailed("Permission denied")
        )

        #expect(issue.recoverySuggestion?.contains("renew its SMB session") == true)
    }
}
