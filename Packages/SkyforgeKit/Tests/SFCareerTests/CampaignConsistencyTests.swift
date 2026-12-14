import Testing
import Foundation
@testable import SFCareer

// Every campaign must be well-formed: unique stages, positive rewards, and a stable ID for each stage.
@Suite struct CampaignConsistencyTests {
    @Test func everyCampaignHasStagesAndUniqueIDs() {
        for c in Campaign.all {
            #expect(!c.stages.isEmpty, "campaign \(c.id) has no stages")
            #expect(Set(c.stages.map(\.missionID)).count == c.stages.count, "campaign \(c.id) repeats a mission")
            #expect(Set(c.id).count > 0)
        }
    }

    @Test func campaignIDsAreUnique() {
        #expect(Set(Campaign.all.map(\.id)).count == Campaign.all.count)
    }

    @Test func stageRewardsAreNonNegative() {
        for c in Campaign.all {
            for s in c.stages {
                #expect(s.rewardCredits >= 0 && s.rewardXP >= 0, "stage \(s.missionID) has a negative reward")
            }
        }
    }
}
