import Foundation

/// Program coordinate of a final-gated returned buffer at its actual past host
/// boundary. This does not bound waveform features, DAC or acoustic onset.
struct PhoneProgramCoordinateEvidence: Codable {
    static let version = "explicit-count-native-host-2"
    var contract = Self.version
    let sampleRate: Double
    let sourceFrameCount: UInt64
    let blockFrames: Int, intervalFrames: Int, inputLatencyFrames: Int, outputLatencyFrames: Int, outputQuantumFrames: Int
    let nativeTickSeconds: Double
    let sourceFrame: Double, endpointHostSeconds: Double, endpointCapturedAtSeconds: Double
    let endpointSequence: UInt64, endpointGeneration: UInt64
    let authorityCheckedAtSeconds: Double
    let authorityGeneration: UInt64, expectedCancellationGeneration: UInt64, cancellationGeneration: UInt64, pendingStops: UInt64
    let controlStopped: Bool, nativeFailureCode: Int
    let leaseSeconds: Double, deadlineSeconds: Double

    func validatedUncertainty(at now: Double, sample: PhoneRenderSample) -> Double? {
        guard contract == Self.version, sample.sampleKind == "explicit-past-output-program-endpoint", !sample.stopped,
              sampleRate == 48_000, sourceFrameCount == 21_208_534,
              blockFrames == 2304, intervalFrames == 576, inputLatencyFrames == 1152, outputLatencyFrames == 1152, [256, 480].contains(outputQuantumFrames),
              nativeTickSeconds.isFinite, nativeTickSeconds > 0, nativeTickSeconds <= 0.000001,
              [now, endpointHostSeconds, endpointCapturedAtSeconds, authorityCheckedAtSeconds, leaseSeconds, deadlineSeconds].allSatisfy({ $0.isFinite && $0 > 0 && $0 <= 4_294_967_296 }),
              endpointCapturedAtSeconds <= endpointHostSeconds, endpointHostSeconds <= now, now - endpointHostSeconds <= 0.050,
              authorityCheckedAtSeconds <= now, now - authorityCheckedAtSeconds <= 0.010,
              now < leaseSeconds, now < deadlineSeconds, !controlStopped, nativeFailureCode == 0, pendingStops == 0,
              endpointSequence > 0, endpointGeneration > 0, endpointGeneration == authorityGeneration,
              cancellationGeneration == expectedCancellationGeneration,
              sample.observationSequence == endpointSequence, sample.observationGeneration == endpointGeneration,
              sample.phoneMonotonicSeconds == endpointHostSeconds,
              sourceFrame.isFinite, sourceFrame >= 0, sourceFrame <= Double(sourceFrameCount),
              !sample.sourceSeconds.isEmpty, sample.nativePlaying.count == sample.sourceSeconds.count,
              sample.sourceObservationTimesSeconds.count == sample.sourceSeconds.count,
              sample.sourceSeconds.allSatisfy({ $0.isFinite && abs($0 - sourceFrame / sampleRate) <= 1e-12 }),
              sample.sourceObservationTimesSeconds.allSatisfy({ $0 == endpointHostSeconds }) else { return nil }
        // Cover every possible native timestamp join across the shifted span,
        // including its boundary; do not add age, CPU time or marker residuals.
        let joins = ceil(Double(outputLatencyFrames) / Double(min(outputQuantumFrames, 256))) + 1
        let continuity = joins * 2 / sampleRate
        let minimumRate = FlockTimelineContract.minimumRate
        let rounding = 0.5 / (sampleRate * minimumRate)
        let timestamp = 16 * Double.ulpOfOne * max(1, abs(now), abs(endpointHostSeconds)) + 2 * nativeTickSeconds
        let interpolation = 16 * Double.ulpOfOne * max(1, Double(sourceFrameCount)) / (sampleRate * minimumRate)
        let bound = continuity + rounding + timestamp + interpolation
        return bound.isFinite && bound <= 0.010 ? bound : nil
    }
}

struct PhoneRenderSample: Codable {
        let phoneMonotonicSeconds: Double
        let sourceSeconds: [Double]
        let deviceClockSeconds: [Double]
        let rates: [Float]
        let nativePlaying: [Bool]
        let outputLatencySeconds: Double
        let ioBufferDurationSeconds: Double
        let scheduledPhoneSeconds: Double?
        let stopped: Bool
        let reason: String
        var maximumObservationBracketSeconds: Double = 0
        var lastObservationBracketSeconds: [Double] = []
        var discardedObservationCount: Int = 0
        var diagnosticReadDurationSeconds: Double = 0
        var sourceObservationAgeSeconds: [Double?] = []
        var sourceObservationTimesSeconds: [Double?] = []
        var observationSequence: UInt64 = 0
        var observationGeneration: UInt64 = 0
        var readRequestedAtSeconds: Double? = nil
        var sampleKind: String = "direct-native"
        var maximumRouteQueryDurationSeconds: Double = 0
        var maximumNativeGetterDurationSeconds: Double = 0
        var maximumTickDurationSeconds: Double = 0
        var routeQueryCount: UInt64 = 0
        var completedTrackIndices: [Int] = []
        var sessionMetadataCapturedAtSeconds: Double? = nil
        var slowestNativeGetter: String? = nil
        var slowestNativeComponent: String? = nil
        var slowestNativeGetterEndedAtSeconds: Double? = nil
        var rateObservationTimesSeconds: [Double?] = []
        var deviceClockObservationTimesSeconds: [Double?] = []
        var preparedComponents: [String] = []
        var resourceStorage: String = "file-backed"
        var preparedResourceBytes: Int = 0
        var timingAdmissible: Bool = true
        var callbackEvidenceJSON: String? = nil
        var programCoordinateEvidence: PhoneProgramCoordinateEvidence? = nil

        /// A lookup duration cannot establish native timing. Retain actual capture
        /// brackets and reject a stale or incomplete native observation.
        func readyNativeUncertainty(at now: Double) -> Double? {
            if let programCoordinateEvidence {
                guard timingAdmissible else { return nil }
                return programCoordinateEvidence.validatedUncertainty(at: now, sample: self)
            }
            guard timingAdmissible, !stopped, !sourceSeconds.isEmpty, sourceSeconds.allSatisfy({ $0.isFinite && $0 >= 0 }),
                  sourceObservationTimesSeconds.count == sourceSeconds.count,
                  lastObservationBracketSeconds.count == sourceSeconds.count,
                  sourceObservationTimesSeconds.allSatisfy({ time in
                      guard let time else { return false }
                      return time.isFinite && now >= time && now - time <= 0.050
                  }), lastObservationBracketSeconds.allSatisfy({ $0.isFinite && $0 >= 0 && $0 <= 0.010 }) else { return nil }
            return (lastObservationBracketSeconds.max() ?? 0) / 2
        }
    }

protocol PhoneRendering: AnyObject {
    func configure(_ assignment: FlockAssignment) throws
    func authorizeTail()
    func stop(_ reason: String)
    func reservation() -> UInt64
    func prepare(resources: URL, reservation: UInt64) throws
    func renew(lease: Double, originalDeadline: Double) throws
    func schedule(sourceZeroAt: Double, rate: Double) throws
    func enqueue(rate: Double, at: Double) throws
    func sample() -> PhoneRenderSample
}
