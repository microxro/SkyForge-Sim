import Testing
import Foundation
@testable import SFGameplay
@testable import SFCareer

// Every campaign stage must point at a real mission in the library, so no career step can be unreachable.
@Suite struct CampaignMissionWiringTests {
    @Test func everyCampaignStageResolvesToALibraryMission() {
        let ids = Set(MissionLibrary.all.map(\.id))
        for c in Campaign.all {
            for s in c.stages {
                #expect(ids.contains(s.missionID), "campaign \(c.id) stage \(s.missionID) is not in MissionLibrary")
            }
        }
    }
}
