import Testing
import Foundation
@testable import SFPerf

@Suite struct MemoryPressurePolicyTests {
    @Test func warningStepsDownOneLevel() {
        #expect(MemoryPressurePolicy.level(after: .warning, current: 0, maxLevel: 7) == 1)
    }
    @Test func criticalAlsoStepsOneLevel() {
        #expect(MemoryPressurePolicy.level(after: .critical, current: 3, maxLevel: 7) == 4)
    }
    @Test func clampsAtMaxLevel() {
        #expect(MemoryPressurePolicy.level(after: .critical, current: 7, maxLevel: 7) == 7)
    }
    @Test func neverNegativeOrCrashesOnBadInput() {
        #expect(MemoryPressurePolicy.level(after: .warning, current: -5, maxLevel: 0) == 0)
    }
}
