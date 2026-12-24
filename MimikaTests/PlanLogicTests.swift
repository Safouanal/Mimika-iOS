import XCTest
@testable import Mimika

final class PlanLogicTests: XCTestCase {
    func testRebalanceKeepsOneHundred() {
        XCTAssertEqual(PlanLogic.rebalance([78, 22], index: 0, next: 50), [50, 50])
        XCTAssertEqual(PlanLogic.rebalance([50, 30, 20], index: 0, next: 80), [80, 12, 8])
        XCTAssertEqual(PlanLogic.rebalance([100], index: 0, next: 10), [100])
        let next = PlanLogic.rebalance([40, 35, 25], index: 1, next: 10)
        XCTAssertEqual(next.reduce(0, +), 100)
    }

    func testQuotaResetsOnANewDay() {
        let today = Date()
        let usage = Usage(day: PlanLogic.dayKey(today), seconds: 8 * 60)
        XCTAssertEqual(PlanLogic.remaining(usage: usage, now: today), 2 * 60, accuracy: 0.1)
        XCTAssertFalse(PlanLogic.allows(duration: 121, usage: usage, now: today))
        let tomorrow = Calendar.current.date(byAdding: .day, value: 1, to: today)!
        XCTAssertEqual(PlanLogic.remaining(usage: usage, now: tomorrow), 10 * 60, accuracy: 0.1)
    }

    func testVoiceCloneDoesNotReturnAudio() async {
        do {
            _ = try await VoiceCloneEngine.render(fromAudio: URL(fileURLWithPath: "/tmp/none.m4a"))
            XCTFail("Une piste ne doit pas être créée")
        } catch {
            XCTAssertTrue(error is VoiceCloneEngine.Unavailable)
        }
    }
}
