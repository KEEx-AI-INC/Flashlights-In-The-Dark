import XCTest
import AVFoundation
@testable import FlashlightsInTheDark

@MainActor final class MusicalPlaybackTests: XCTestCase {
    func testMeterCapturesTransientBetweenDisplayTicksAndReleasesSmoothly() {
        let store = AuditionMeterStore()
        let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8)!
        buffer.frameLength = 8
        for channel in 0..<2 { for frame in 0..<8 { buffer.floatChannelData![channel][frame] = 0.8 } }
        store.record(buffer, id: "master")
        for channel in 0..<2 { for frame in 0..<8 { buffer.floatChannelData![channel][frame] = 0.1 } }
        store.record(buffer, id: "master")
        XCTAssertEqual(store.takeLevels()["master"]![0], 0.8, accuracy: 0.001)
        XCTAssertTrue(store.takeLevels().isEmpty)
        let display = AuditionMeterDisplay()
        display.update(peaks: [0.8, 0.2], clips: [false, false], at: 1)
        display.update(peaks: [0, 0], clips: [false, false], at: 1.5)
        XCTAssertEqual(display.peaks[0], 0.8 * pow(10, -9.0 / 20), accuracy: 0.001)
        XCTAssertEqual(display.heldPeaks[0], 0.8)
        display.update(peaks: [0, 0], clips: [true, false], at: 2.5)
        XCTAssertLessThan(display.heldPeaks[0], 0.8)
        display.clearLevels()
        XCTAssertEqual(display.peaks, [0, 0])
        XCTAssertEqual(display.clips, [true, false])
    }

    func testMuteSoloPreservesGainsAndMultipleSolosAreAdditive() {
        let preferences = UserDefaults(suiteName: "test.mutes." + UUID().uuidString)!
        let mixer = MacAuditionMixer(preferences: preferences)
        mixer.channelLevels["strings"] = 0.7
        mixer.channelLevels["concrete"] = 0.4
        mixer.toggleSolo("strings")
        XCTAssertEqual(mixer.gain(kind: "concrete", part: ""), 0)
        XCTAssertEqual(mixer.gain(kind: "strings", part: ""), 0.7)
        mixer.toggleSolo("electronics")
        XCTAssertEqual(mixer.gain(kind: "concrete", part: ""), 0.4)
        mixer.toggleMute("strings")
        XCTAssertEqual(mixer.gain(kind: "strings", part: ""), 0)
        XCTAssertEqual(mixer.channelLevels["strings"], 0.7)
        mixer.toggleMute("strings")
        XCTAssertEqual(mixer.gain(kind: "strings", part: ""), 0.7)
        let restored = MacAuditionMixer(preferences: preferences)
        XCTAssertEqual(restored.soloedComponents, ["strings", "electronics"])
        XCTAssertTrue(restored.mutedComponents.isEmpty)
        XCTAssertEqual(restored.channelLevels["strings"], 0.7)
        mixer.toggleSolo("strings"); mixer.toggleSolo("electronics")
        mixer.toggleMute("cantamus")
        for part in MacAuditionMixer.vocalParts { XCTAssertEqual(mixer.gain(kind: "vocal", part: part), 0) }
        XCTAssertEqual(mixer.gain(kind: "strings", part: ""), 0.7)
    }

    func testStereoMeterMeasuresSamplesAndLatchesClipping() {
        let store = AuditionMeterStore()
        let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 32)!
        buffer.frameLength = 32
        for i in 0..<32 { buffer.floatChannelData![0][i] = -1.1; buffer.floatChannelData![1][i] = 0.25 }
        store.record(buffer, id: "master")
        XCTAssertEqual(store.snapshot().0["master"]![0], 1.1, accuracy: 0.0001)
        XCTAssertEqual(store.snapshot().0["master"]![1], 0.25, accuracy: 0.0001)
        XCTAssertTrue(store.snapshot().1)
        XCTAssertEqual(store.clips(), [true, false])
        store.reset()
        XCTAssertTrue(store.snapshot().1, "Stop clears levels but preserves clipping evidence")
        store.reset(clearClip: true)
        XCTAssertFalse(store.snapshot().1)
    }
    func testSharedMixerMasterAppliesAfterSummingChannels() throws {
        let engine = AVAudioEngine()
        let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
        var nodes: [AVAudioPlayerNode] = []
        for _ in 0..<2 {
            let node = AVAudioPlayerNode(); engine.attach(node)
            engine.connect(node, to: engine.mainMixerNode, format: format)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8192)!
            buffer.frameLength = 8192
            for c in 0..<2 { for i in 0..<8192 { buffer.floatChannelData![c][i] = 0.4 } }
            node.volume = 0.5; node.scheduleBuffer(buffer); nodes.append(node)
        }
        engine.mainMixerNode.outputVolume = 0.5
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 1024)
        try engine.start(); defer { engine.stop() }
        nodes.forEach { $0.play() }
        let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1024)!
        for _ in 0..<3 { _ = try engine.renderOffline(1024, to: output) }
        XCTAssertEqual(output.floatChannelData![0][512], 0.2, accuracy: 0.001)
        engine.mainMixerNode.outputVolume = 0
        for _ in 0..<3 { _ = try engine.renderOffline(1024, to: output) }
        XCTAssertEqual(output.floatChannelData![0][512], 0, accuracy: 0.001)
    }

    func testLocalMonitorCompensationPersistsAndDoesNotDelayStop() {
        let preferences = UserDefaults(suiteName: "test.monitor." + UUID().uuidString)!
        let delayed = MusicalPlayback(preferences: preferences)
        XCTAssertEqual(delayed.monitorDelayMs, 0)
        delayed.setMonitorDelay(500)
        XCTAssertEqual(MusicalPlayback(preferences: preferences).monitorDelayMs, 500)
        let plain = MusicalPlayback(preferences: UserDefaults(suiteName: "test.monitor." + UUID().uuidString)!)
        let start = Date().timeIntervalSince1970 * 1000 + 1000
        delayed.followBeatTransport(position: 20, startAtUnixMs: start)
        plain.followBeatTransport(position: 20, startAtUnixMs: start)
        let future = ProcessInfo.processInfo.systemUptime + 5
        XCTAssertEqual(plain.monitoredPosition(at: future) - delayed.monitoredPosition(at: future), 0.5, accuracy: 0.002)
        delayed.setMonitorDelay(1000)
        XCTAssertEqual(delayed.monitorDelayMs, 500, "Running transport must not jump during calibration")
        delayed.stop()
        XCTAssertFalse(delayed.playing)
        XCTAssertFalse(delayed.followingLiveCue)
        XCTAssertEqual(delayed.position, 0)
        XCTAssertEqual(delayed.monitorPosition, 0)
        plain.stop()
        delayed.setMonitorDelay(.nan)
        XCTAssertEqual(delayed.monitorDelayMs, 500)
        delayed.setMonitorDelay(5000)
        XCTAssertEqual(delayed.monitorDelayMs, 2000)
    }

    func testDemonCoreEnableAndLevelSurviveRelaunch() {
        let preferences = UserDefaults(suiteName: "test.mixer." + UUID().uuidString)!
        let mixer = MacAuditionMixer(preferences: preferences)
        mixer.channelLevels["concrete"] = 0.52
        XCTAssertEqual(mixer.gain(kind: "concrete", part: ""), 0.52, accuracy: 0.00001)
        let reopened = MacAuditionMixer(preferences: preferences)
        XCTAssertEqual(reopened.gain(kind: "concrete", part: ""), 0.52, accuracy: 0.00001)
        reopened.concreteEnabled = false
        XCTAssertEqual(MacAuditionMixer(preferences: preferences).gain(kind: "concrete", part: ""), 0)
        reopened.concreteEnabled = true
        XCTAssertEqual(MacAuditionMixer(preferences: preferences).gain(kind: "concrete", part: ""), 0.52, accuracy: 0.00001)
    }

    func testChannelFadersUseUnityGainAndIndependentMutes() {
        let preferences = UserDefaults(suiteName: "test.mixer." + UUID().uuidString)!
        let mixer = MacAuditionMixer(preferences: preferences)
        mixer.layered = false
        mixer.channelLevels["reference"] = 0.5
        XCTAssertEqual(mixer.gain(kind: "reference", part: ""), 0.5, accuracy: 0.00001)
        mixer.referenceEnabled = false
        XCTAssertEqual(mixer.gain(kind: "reference", part: ""), 0)
        XCTAssertEqual(mixer.gain(kind: "primers", part: ""), 0)
        mixer.layered = true
        XCTAssertEqual(mixer.gain(kind: "primers", part: ""), 1)
        mixer.primersEnabled = false
        XCTAssertEqual(mixer.gain(kind: "primers", part: ""), 0)
        mixer.channelLevels["strings"] = 0.25
        XCTAssertEqual(mixer.gain(kind: "strings", part: ""), 0.25, accuracy: 0.00001)
        mixer.channelLevels["soprano_l1"] = 0
        XCTAssertEqual(mixer.gain(kind: "vocal", part: "soprano_l1"), 0)
        XCTAssertEqual(mixer.gain(kind: "vocal", part: "soprano_l2"), 1)
        mixer.channelLevels["strings"] = 20
        XCTAssertEqual(mixer.gain(kind: "strings", part: ""), 1)
        mixer.channelLevels["strings"] = .nan
        XCTAssertEqual(mixer.gain(kind: "strings", part: ""), 0)
        XCTAssertEqual(mixer.signalLevel(for: "reference"), 0)
    }
    func testPrimerSwitchDefaultsOnAndIsIndependentOfBank() async {
        let state = ConsoleState(networkingAllowed: false)
        XCTAssertTrue(state.primerPlaybackEnabled)
        XCTAssertFalse(state.dryPrimerTones)
        state.dryPrimerTones = true
        state.primerPlaybackEnabled = true
        XCTAssertTrue(state.dryPrimerTones)
        XCTAssertFalse(state.isArmed)
        state.primerPlaybackEnabled = false
        await state.runDiagnostic(slot: 1, action: "primer", file: "Short24.mp3")
        XCTAssertEqual(state.diagnosticMessage, "Primer playback disabled · no new primer attacks")
        XCTAssertNil(state.diagnosticSlot)
    }
    func testIndependentMutesAndMetronomeDoNotAlterMixMode() {
        let preferences = UserDefaults(suiteName: "test.mixer." + UUID().uuidString)!
        let mixer = MacAuditionMixer(preferences: preferences)
        XCTAssertEqual(mixer.gain(kind: "metronome", part: ""), 0)
        mixer.metronomeEnabled = true
        XCTAssertGreaterThan(mixer.gain(kind: "metronome", part: ""), 0)
        XCTAssertTrue(mixer.layered)
        mixer.layered = true
        XCTAssertEqual(mixer.gain(kind: "reference", part: ""), 0)
        XCTAssertGreaterThan(mixer.gain(kind: "vocal", part: "soprano_shadow"), 0)
        mixer.shadowEnabled = false
        XCTAssertEqual(mixer.gain(kind: "vocal", part: "soprano_shadow"), 0)
        XCTAssertGreaterThan(mixer.gain(kind: "vocal", part: "soprano_l1"), 0)
        mixer.mutedVocalParts.insert("soprano_l1")
        XCTAssertEqual(mixer.gain(kind: "vocal", part: "soprano_l1"), 0)
        XCTAssertGreaterThan(mixer.gain(kind: "vocal", part: "soprano_l2"), 0)
        mixer.stringsEnabled = false
        XCTAssertEqual(mixer.gain(kind: "strings", part: ""), 0)
        XCTAssertFalse(mixer.hasConcreteStem)
        XCTAssertEqual(mixer.gain(kind: "concrete", part: ""), 1)
    }

    func testAuditionDefaultsOffAndSeatPanDoesNotNeedPhoneAssignment() {
        let preferences = UserDefaults(suiteName: "test.mixer." + UUID().uuidString)!
        let mixer = MacAuditionMixer(preferences: preferences)
        XCTAssertFalse(mixer.enabled)
        XCTAssertFalse(mixer.ready)
        XCTAssertEqual(mixer.start(at: 30), 0)
        let seats = [PremiereSeat(id: "r1c1", row: 1, column: 1, name: "", part: "left", endpoint: nil, reviewed: false),
                     PremiereSeat(id: "r1c15", row: 1, column: 15, name: "", part: "right", endpoint: nil, reviewed: false)]
        XCTAssertEqual(MacAuditionMixer.pan(for: "left", seats: seats), -1)
        XCTAssertEqual(MacAuditionMixer.pan(for: "right", seats: seats), 1)
        XCTAssertEqual(MacAuditionMixer.pan(for: "missing", seats: seats), 0)
    }

    func testRepeatedPanicStillNotifiesPreviewAfterStopAlreadyLatched() {
        let state = ConsoleState(networkingAllowed: false)
        let initial = state.stopGeneration
        state.panicAllStop()
        state.panicAllStop()
        XCTAssertTrue(state.panicLatched)
        XCTAssertEqual(state.stopGeneration, initial + 2)
    }

    func testBundledTimelineLoadsAndNeverAuthorizesPhones() throws {
        let transport = MusicalPlayback()
        let doc = try XCTUnwrap(transport.document, transport.error)
        try doc.validate()
        XCTAssertFalse(doc.runtimeEligible)
        XCTAssertEqual(doc.notes.count, 1577)
        XCTAssertEqual(doc.lanes.count, 6)
        XCTAssertEqual(doc.formationLanes.map(\.key), ["soprano_l1", "soprano_l2", "tenor_l", "bass_l", "alto_l1", "alto_l2"])
        XCTAssertEqual(MacAuditionMixer.pan(for: "soprano_l1", seats: []), -1)
        XCTAssertEqual(MacAuditionMixer.pan(for: "alto_shadow", seats: []), 1)
        XCTAssertEqual(MacAuditionMixer.pan(for: "tenor_l", seats: []), 0)
        for lane in doc.formationLanes {
            XCTAssertEqual(lane.spans.count, doc.lanes.first { $0.key == lane.key }?.spans.count)
        }
        XCTAssertEqual(Set(doc.beats.map(\.measure)), Set(1...141))
    }

    func testBeatSteppingSeekAndStop() throws {
        let transport = MusicalPlayback()
        let doc = try XCTUnwrap(transport.document, transport.error)
        transport.step(1)
        XCTAssertEqual(transport.position, doc.scoreOriginSeconds, accuracy: 0.000001)
        transport.step(1)
        XCTAssertEqual(transport.position, doc.beats[1].seconds, accuracy: 0.000001)
        transport.step(-1)
        XCTAssertEqual(transport.position, doc.beats[0].seconds, accuracy: 0.000001)
        transport.seek(.nan)
        XCTAssertEqual(transport.position, doc.beats[0].seconds, accuracy: 0.000001)
        transport.seek(-20)
        XCTAssertEqual(transport.position, 0)
        transport.seek(1e6)
        XCTAssertEqual(transport.position, doc.durationSeconds)
        transport.play()
        XCTAssertTrue(transport.playing)
        XCTAssertEqual(transport.position, 0)
        transport.stop()
        XCTAssertFalse(transport.playing)
        XCTAssertEqual(transport.position, 0)
    }

    func testBeatCoordinatesSurviveTempoAndMeterChanges() throws {
        let doc = try XCTUnwrap(MusicalPlayback().document)
        for beat in doc.beats {
            XCTAssertEqual(doc.quarter(at: beat.seconds), beat.quarter, accuracy: 0.000001)
            XCTAssertEqual(doc.seconds(atQuarter: beat.quarter), beat.seconds, accuracy: 0.000001)
        }
        for seconds in stride(from: 0.0, through: doc.durationSeconds, by: 0.137) {
            XCTAssertEqual(doc.seconds(atQuarter: doc.quarter(at: seconds)), seconds, accuracy: 0.000001)
        }
        XCTAssertLessThan(doc.quarter(at: 0), 0)
    }

    func testLivePlayheadFollowsScheduledSectionWithoutStartingMacAudition() throws {
        let transport = MusicalPlayback()
        let doc = try XCTUnwrap(transport.document)
        transport.followLiveCue(sectionId: 2,
            startAtUnixMs: (Date().timeIntervalSince1970 + 1) * 1000)
        XCTAssertTrue(transport.playing)
        XCTAssertTrue(transport.followingLiveCue)
        XCTAssertEqual(transport.position, doc.sections[1].startSeconds, accuracy: 0.001)
        XCTAssertFalse(transport.audition.ready)
        transport.pause()
        XCTAssertFalse(transport.playing)
        XCTAssertFalse(transport.followingLiveCue)
    }
}
