import XCTest
@testable import FlashlightsInTheDark

/// Real AVAudioPlayer test on explicitly selected built-in speakers, both gains
/// and actual-event click gain zero. Synthetic timing, not acoustic evidence.
@MainActor final class LiveTapNativeTailTests: XCTestCase {
    func testMutedNativeNearEndJointTailCompletesWithoutEarlyStop() async throws {
        let output = try XCTUnwrap(AudioOutputDevices.list().first { $0.usable && $0.name.lowercased().contains("speaker") })
        let renderer = MacAudioRenderer()
        var failures: [String] = []
        renderer.onFailure = { reason, _ in Task { @MainActor in failures.append(reason) } }
        let resources = try XCTUnwrap(Bundle.main.resourceURL)
        let prepared: Result<MacRenderSnapshot, Error> = await withCheckedContinuation { continuation in
            renderer.prepare(resources: resources, outputUID: output.uid, electronicsGain: 0, primerGain: 0) { continuation.resume(returning: $0) }
        }
        let ready = try prepared.get()
        XCTAssertTrue(ready.prepared && ready.outputBindingsVerified)
        let wallDeadline = ProcessInfo.processInfo.systemUptime + 60
        let begun: UInt64? = await withCheckedContinuation { continuation in
            renderer.begin(healthDeadline: ProcessInfo.processInfo.systemUptime + 0.750, wallDeadline: wallDeadline) { continuation.resume(returning: $0) }
        }
        let token = try XCTUnwrap(begun)
        var tailDeadline: Double?
        let heartbeat = Task { @MainActor in
            while !Task.isCancelled {
                renderer.safety(healthDeadline: ProcessInfo.processInfo.systemUptime + 0.750, wallDeadline: wallDeadline, tailDeadline: tailDeadline, token: token)
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
        }
        defer { heartbeat.cancel(); renderer.requestStop { _ in } }
        let fixture = await withCheckedContinuation { continuation in
            renderer.startMutedTailFixture(source: FullScoreMap.scoreEndSource - 0.800, token: token) { continuation.resume(returning: $0) }
        }
        XCTAssertTrue(fixture, "Muted XCTest-only native fixture must schedule both players")
        for _ in 0..<100 {
            let reading = renderer.observe()
            if reading.playing && min(reading.source, reading.primerSource) > FullScoreMap.scoreEndSource + 0.050 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let reading = renderer.observe()
        XCTAssertTrue(reading.playing)
        XCTAssertGreaterThan(min(reading.source, reading.primerSource), FullScoreMap.scoreEndSource)
        let effective = ProcessInfo.processInfo.systemUptime + 0.300
        let source = reading.source + (effective - reading.capturedAt)
        let segment = ControllerSegment(revision: 100, effective: effective, source: source, rate: 1)
        tailDeadline = effective + (FullScoreMap.electronicsDuration - source) + 0.250
        renderer.scheduleJointTail(segment, deadline: try XCTUnwrap(tailDeadline), token: token)
        var lastPlayingSource = reading.source
        let end = try XCTUnwrap(tailDeadline) + 1
        while ProcessInfo.processInfo.systemUptime < end {
            let observation = renderer.observe()
            if observation.playing { lastPlayingSource = max(lastPlayingSource, min(observation.source, observation.primerSource)) }
            if !failures.isEmpty { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertGreaterThanOrEqual(lastPlayingSource, FullScoreMap.electronicsDuration - 0.250)
        XCTAssertEqual(failures, ["Natural audio completion"], "Unexpected interruption must never count as full-tail completion")
        let stopped: MacRenderSnapshot = await withCheckedContinuation { continuation in renderer.requestStop { continuation.resume(returning: $0) } }
        XCTAssertFalse(stopped.anyNativePlaying)
        XCTAssertFalse(stopped.anyTickPlaying)
    }
}
