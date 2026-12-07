import CoreGraphics
import Testing
@testable import SnapshotExplorer

struct SnapshotTimelineGeometryTests {
    @Test(arguments: [2, 81, 500])
    func everyDrawnSnapshotTickSelectsItsOwnVersion(snapshotCount: Int) {
        let geometry = SnapshotTimelineGeometry(snapshotCount: snapshotCount, height: 542)
        for index in 0..<snapshotCount {
            #expect(geometry.snapshotIndex(at: geometry.yPosition(forSnapshotAt: index)) == index)
        }
    }

    @Test func presentUsesHalfATickInsteadOfAFixedPixelCutoff() {
        let geometry = SnapshotTimelineGeometry(snapshotCount: 81, height: 542)
        let newestY = geometry.yPosition(forSnapshotAt: 0)
        let midpoint = (newestY + geometry.bottom) / 2
        #expect(geometry.bottom - newestY < 8)
        #expect(geometry.snapshotIndex(at: midpoint + 0.1) == nil)
        #expect(geometry.snapshotIndex(at: midpoint - 0.1) == 0)
        #expect(geometry.snapshotIndex(at: geometry.bottom + 100) == nil)
        #expect(geometry.snapshotIndex(at: geometry.top - 100) == 80)
    }

    @Test func emptyTimelineSelectsPresent() {
        let geometry = SnapshotTimelineGeometry(snapshotCount: 0, height: 542)
        #expect(geometry.snapshotIndex(at: geometry.top) == nil)
        #expect(geometry.snapshotIndex(at: geometry.bottom) == nil)
    }
}
