import Foundation
@main struct PhoneSnapshotTests {
    static func main() {
        var count = 0
        func check(_ condition: Bool, _ label: String) { precondition(condition, label); count += 1 }
        let time = 100.0
        var sample = PhoneRenderSample(phoneMonotonicSeconds: time, sourceSeconds: [2, 2.001], deviceClockSeconds: [time,time], rates: [1,1], nativePlaying: [true,true], outputLatencySeconds: 0, ioBufferDurationSeconds: 0, scheduledPhoneSeconds: 98, stopped: false, reason: "test", lastObservationBracketSeconds: [0.002,0.004], sourceObservationTimesSeconds: [time,time+0.001], observationSequence: 7, observationGeneration: 3, readRequestedAtSeconds: time+0.005, sampleKind: "cached-watchdog-native")
        check(sample.readyNativeUncertainty(at: time+0.010) == 0.002, "uncertainty uses native bracket not fast copy")
        let original = sample
        sample.readRequestedAtSeconds = 100.049
        check(sample.readyNativeUncertainty(at: 100.049) == 0.002, "fresh copied observation stays valid")
        check(sample.phoneMonotonicSeconds == original.phoneMonotonicSeconds && sample.sourceObservationTimesSeconds == original.sourceObservationTimesSeconds && sample.observationSequence == original.observationSequence, "request time never advances native evidence")
        check(sample.readyNativeUncertainty(at: 100.051) == nil, "stale original capture cannot earn READY")
        check(sample.readyNativeUncertainty(at: 99.999) == nil, "future capture rejected")
        sample.sourceObservationTimesSeconds = [100, nil]
        check(sample.readyNativeUncertainty(at: 100.010) == nil, "missing per-track capture rejected")
        sample.sourceObservationTimesSeconds = [100, .nan]
        check(sample.readyNativeUncertainty(at: 100.010) == nil, "nonfinite capture rejected")
        sample = original; sample.lastObservationBracketSeconds = [0.002, 0.011]
        check(sample.readyNativeUncertainty(at: 100.010) == nil, "wide actual bracket rejected")
        sample = original; sample.lastObservationBracketSeconds = [0.002]
        check(sample.readyNativeUncertainty(at: 100.010) == nil, "incomplete bracket vector rejected")
        sample = original; sample.completedTrackIndices = [0]
        check(sample.readyNativeUncertainty(at: 100.010) != nil, "completed track can retain actually refreshed capture")
        sample.sourceObservationTimesSeconds = [99.0, 100.001]
        check(sample.readyNativeUncertainty(at: 100.010) == nil, "completed state cannot conceal stale capture")
        let available: Set<String> = ["electronics", "primers", "cantamus", "metronome", "reference"]
        let three = FlockMixerLevels(master: 0, electronics: 1, primers: 1, cantamus: 1, metronome: 0, reference: 0, strings: 0)
        let selected: Set<String> = ["electronics", "primers", "cantamus"]
        check(PhoneComponentSelection.prepared(available: available, levels: three) == selected, "master0retains requested threeparts")
        let allZero = FlockMixerLevels(master: 1, electronics: 0, primers: 0, cantamus: 0, metronome: 0, reference: 0, strings: 0)
        check(PhoneComponentSelection.prepared(available: available, levels: allZero) == ["clock"], "allzero uses explicit silentclock")
        check(!PhoneComponentSelection.permitsMix(available: available, prepared: ["electronics", "primers"], levels: three), "unprepared voicecannotbeenabled")
        check(PhoneComponentSelection.permitsMix(available: available, prepared: selected, levels: allZero), "preparedparts canmute")
        check(PhoneComponentSelection.permitsMix(available: available, prepared: selected, levels: three), "preparedparts canreunmute")
        check(PhoneComponentSelection.prepared(available: ["electronics", "cantamus"], levels: three) == ["electronics", "cantamus"], "authored missingShadowprimer notinvented")
        print("PASS \(count) native snapshot and component contract checks")
    }
}
