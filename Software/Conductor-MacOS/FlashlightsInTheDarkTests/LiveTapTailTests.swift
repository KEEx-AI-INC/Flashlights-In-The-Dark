import XCTest
@testable import FlashlightsInTheDark

final class LiveTapTailTests: XCTestCase {
    func testTailDeadlineCompletionNeverMasksOtherFaults() {
        let end=FullScoreMap.electronicsDuration
        func complete(tail:Double?=100,health:Double=101,wall:Double=120,captured:Double=99.98,
                      electronics:Double?=nil,primer:Double?=nil,route:Bool=true,active:Bool=true)->Bool {
            NativeTailCompletionPolicy.completed(now:100,tailDeadline:tail,healthDeadline:health,wallDeadline:wall,
                capturedAt:captured,electronicsSource:electronics ?? end-0.100,primerSource:primer ?? end-0.120,
                routeValid:route,stopStillActive:active)
        }
        XCTAssertTrue(complete())
        XCTAssertFalse(complete(tail:nil))
        XCTAssertFalse(complete(tail:100.001))
        XCTAssertFalse(complete(health:100))
        XCTAssertFalse(complete(wall:100))
        XCTAssertFalse(complete(captured:99.899))
        XCTAssertFalse(complete(captured:100.001))
        XCTAssertFalse(complete(electronics:end-0.251))
        XCTAssertFalse(complete(primer:end-0.251))
        XCTAssertFalse(complete(electronics:.nan))
        XCTAssertFalse(complete(route:false))
        XCTAssertFalse(complete(active:false))
    }

    func testFullScoreModelCommitsFutureContinuousTailWithoutFinalTap() throws {
        try runFullScore(tapScale: 1)
    }
    func testFasterJointPerformancePreservesWirelessSchedulingLead() throws {
        try runFullScore(tapScale: 0.93)
    }
    private func runFullScore(tapScale: Double) throws {
        let url = try XCTUnwrap(Bundle.main.url(forResource: "full-score-manifest", withExtension: "json"))
        let score = try JSONDecoder().decode(ScoreDisplayManifest.self, from: Data(contentsOf: url))
        var core = LocalPracticeController()
        core.jointScheduling = true
        XCTAssertTrue(core.configure(rows: score.quarterOnsets))
        var local = MacRenderSnapshot(generation: 1, prepared: true, capturedAt: 100, route: 1)
        XCTAssertTrue(core.arm(local: local, now: 100))
        XCTAssertTrue(core.tap(timestamp: 100, now: 100, local: local).begin)
        XCTAssertTrue(core.confirmNativeBegin(generation: 2))
        var nextQuarter = -27.0
        var tails = 0
        var rateCommands = 0
        var tailSegment: ControllerSegment?
        var tailDeadline: Double?
        for index in 1...24_000 {
            let now = 100 + Double(index) * 0.025
            local.generation = 2; local.capturedAt = now
            local.source = max(0, core.trajectory.source(at: now)); local.primerSource = local.source
            local.rate = core.trajectory.rate(at: now); local.primerRate = local.rate
            local.playing = core.startSegment.map { now >= $0.effective } ?? false
            local.scheduled = core.startSegment.map { now < $0.effective } ?? false
            // The last written boundary is intentionally NOT tapped.
            if nextQuarter < 535 {
                let tapAt = 100 + (FullScoreMap.sourceSeconds(atQuarter: nextQuarter) - FullScoreMap.sourceSeconds(atQuarter: -28)) * tapScale
                if now >= tapAt {
                    let tapOutput = core.tap(timestamp: tapAt, now: now, local: local)
                    if let rate = tapOutput.rate {
                        rateCommands += 1
                        XCTAssertGreaterThanOrEqual(rate.effective - now, 0.499)
                    }
                    nextQuarter += 1
                }
            }
            let before = core.trajectory
            let output = core.tick(now: now, local: local, jointTail: true)
            if let rate = output.rate {
                rateCommands += 1
                XCTAssertGreaterThanOrEqual(rate.effective - now, 0.499)
            }
            XCTAssertFalse(output.tail, "Joined mode must not use immediate local-only tail freeze")
            if let tail = output.jointTail {
                tails += 1; tailSegment = tail; tailDeadline = core.tailDeadline
                XCTAssertGreaterThanOrEqual(tail.effective - now, 0.499)
                XCTAssertEqual(tail.source, before.source(at: tail.effective), accuracy: 1e-9)
                XCTAssertEqual(tail.rate, before.rate(at: tail.effective), accuracy: 1e-9)
                XCTAssertLessThanOrEqual(try XCTUnwrap(core.tailDeadline), core.wallDeadline)
            }
            if tails > 0, !output.stop {
                XCTAssertNil(output.rate, "No new ordinary rates after tail commitment")
                XCTAssertEqual(core.tailDeadline, tailDeadline)
            }
            if output.stop {
                XCTAssertEqual(tails, 1, core.message)
                XCTAssertTrue(core.message.contains("Bounded tail complete"), core.message)
                break
            }
        }
        let tail = try XCTUnwrap(tailSegment), deadline = try XCTUnwrap(tailDeadline)
        XCTAssertGreaterThanOrEqual(tail.position(at: deadline), FullScoreMap.electronicsDuration)
        if tapScale == 1 {
            XCTAssertEqual(rateCommands, 0, "Exact written tempo needs no redundant audible rate revisions")
        } else { XCTAssertGreaterThan(rateCommands, 0) }
        XCTAssertLessThan(rateCommands, 4000, "Settled playback should not emit rate revisions every tick")
        XCTAssertEqual(core.phase, .stopped)
    }
}
