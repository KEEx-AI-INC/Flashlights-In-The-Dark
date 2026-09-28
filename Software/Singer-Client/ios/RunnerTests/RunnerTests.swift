import Flutter
import UIKit
import XCTest
@testable import Runner

class RunnerTests: XCTestCase {

  func testNativeQueueDropsStartBeyondLatenessLimit() {
    XCTAssertTrue(ElectronicsClipEngine.startIsTimely(deadline: 10, now: 10.250))
    XCTAssertFalse(ElectronicsClipEngine.startIsTimely(deadline: 10, now: 10.251))
    XCTAssertTrue(ElectronicsClipEngine.startIsTimely(deadline: 10, now: 9.8))
    XCTAssertFalse(ElectronicsClipEngine.startIsTimely(deadline: .nan, now: 10))
  }

  func testStopInvalidatesEveryPreviouslyCapturedTicket() {
    let generation = PlaybackGeneration()
    let first = generation.current
    let second = generation.cancel()
    XCTAssertNotEqual(first, generation.current)
    XCTAssertEqual(second, generation.current)
    generation.cancel()
    XCTAssertNotEqual(second, generation.current)
  }

  func testUnpreparedAssetCannotStartOrAllocateAVoice() {
    let engine = ElectronicsClipEngine()
    let reply = engine.play(assetKey: "missing.mp3", gain: 0.1, startDelayMs: 500)
    XCTAssertEqual(reply["mode"] as? String, "failed")
    XCTAssertEqual(engine.diagnosticsPayload()["electronicsPlayers"] as? Int, 0)
    XCTAssertNotNil(reply["error"] as? String)
  }

  func testStopWorksBeforeInitialization() {
    let engine = ElectronicsClipEngine()
    let before = engine.diagnosticsPayload()["electronicsGeneration"] as? Int
    engine.stopAll()
    let after = engine.diagnosticsPayload()
    XCTAssertEqual(after["electronicsGeneration"] as? Int, (before ?? 0) + 1)
    XCTAssertEqual(after["electronicsPlayers"] as? Int, 0)
    XCTAssertEqual(after["electronicsStatus"] as? String, "failed")
  }

  func testWindowRejectsMoreThanCurrentAndNextWithExactMissingKeys() {
    let engine = ElectronicsClipEngine()
    let finished = expectation(description: "Window reply")
    let keys = ["current.mp3", "next.mp3", "third.mp3"]
    engine.prepareWindow(keys) { reply in
      XCTAssertEqual(reply["status"] as? String, "failed")
      XCTAssertEqual(reply["count"] as? Int, 0)
      XCTAssertEqual(Set(reply["missing"] as? [String] ?? []), Set(keys))
      finished.fulfill()
    }
    wait(for: [finished], timeout: 3)
  }

  func testWindowCannotClaimReadyBeforeInventoryVerification() {
    let engine = ElectronicsClipEngine()
    let finished = expectation(description: "Window reply")
    engine.prepareWindow(["unverified.mp3"]) { reply in
      XCTAssertEqual(reply["status"] as? String, "failed")
      XCTAssertEqual(reply["assets"] as? [String], [])
      XCTAssertEqual(reply["missing"] as? [String], ["unverified.mp3"])
      finished.fulfill()
    }
    wait(for: [finished], timeout: 3)
  }

}
