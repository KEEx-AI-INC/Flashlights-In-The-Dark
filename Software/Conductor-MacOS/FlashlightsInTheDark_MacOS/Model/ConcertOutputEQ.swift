import AVFoundation
import AudioToolbox

struct ConcertEQBand: Codable, Equatable {
    var frequency: Double
    var gain: Double = 0
    var q: Double = 1
    var enabled = true

    static let frequencyRange = 20.0...20_000.0
    static let gainRange = -12.0...12.0
    static let qRange = 0.25...12.0
    static let defaults = [80.0, 250, 1_200, 6_000].map { ConcertEQBand(frequency: $0) }

    static func bounded(_ value: Double, to range: ClosedRange<Double>, fallback: Double) -> Double {
        value.isFinite ? min(range.upperBound, max(range.lowerBound, value)) : fallback
    }

    func sanitized(fallback: ConcertEQBand) -> ConcertEQBand {
        ConcertEQBand(frequency: Self.bounded(frequency, to: Self.frequencyRange, fallback: fallback.frequency),
                      gain: Self.bounded(gain, to: Self.gainRange, fallback: 0),
                      q: Self.bounded(q, to: Self.qRange, fallback: 1), enabled: enabled)
    }

    var bandwidth: Double { 2 * asinh(0.5 / q) / log(2) }
}

struct ConcertEQSettings: Codable, Equatable {
    var enabled = false
    var bands = ConcertEQBand.defaults
    var trim = 0.0
    static let trimRange = -24.0...0.0

    var sanitized: ConcertEQSettings {
        var settings = self
        settings.bands = bands.count == 4 ? zip(bands, ConcertEQBand.defaults).map { $0.sanitized(fallback: $1) } : ConcertEQBand.defaults
        settings.trim = ConcertEQBand.bounded(trim, to: Self.trimRange, fallback: 0)
        return settings
    }

    var isFlat: Bool { trim == 0 && !bands.contains { $0.enabled && $0.gain != 0 } }
}

@MainActor final class ConcertOutputEQ {
    let unit = AVAudioUnitEQ(numberOfBands: 4)

    init() {
        unit.bands.forEach { $0.filterType = .parametric; $0.bypass = true }
        unit.bypass = true
    }

    func apply(_ proposed: ConcertEQSettings) {
        let settings = proposed.sanitized
        if !settings.enabled || settings.isFlat { unit.bypass = true }
        for (parameter, band) in zip(unit.bands, settings.bands) {
            let inactive = !band.enabled || band.gain == 0
            if inactive && !parameter.bypass { parameter.bypass = true }
            if parameter.frequency != Float(band.frequency) { parameter.frequency = Float(band.frequency) }
            if parameter.bandwidth != Float(band.bandwidth) { parameter.bandwidth = Float(band.bandwidth) }
            if parameter.gain != Float(band.gain) { parameter.gain = Float(band.gain) }
            if !inactive && parameter.bypass { parameter.bypass = false }
        }
        // No automatic attenuation: changes sound and measure as requested.
        // The operator may set an explicit trim, or use the existing Mac master.
        if unit.globalGain != Float(settings.trim) { unit.globalGain = Float(settings.trim) }
        if settings.enabled && !settings.isFlat { unit.bypass = false }
    }

    /// The unit returns dB (inclusive of global gain), not a linear amplitude.
    /// The SDK requires a full buffer with a negative-frequency sentinel.
    func response(at frequencies: [Double]) -> [Double]? {
        let capacity = Int(kNumberOfResponseFrequencies)
        guard !frequencies.isEmpty, frequencies.count < capacity else { return nil }
        var bins = Array(repeating: AudioUnitFrequencyResponseBin(mFrequency: -1, mMagnitude: 0), count: capacity)
        for (i, frequency) in frequencies.enumerated() { bins[i].mFrequency = frequency }
        var byteCount = UInt32(capacity * MemoryLayout<AudioUnitFrequencyResponseBin>.stride)
        let status = bins.withUnsafeMutableBytes { buffer in
            AudioUnitGetProperty(unit.audioUnit, kAudioUnitProperty_FrequencyResponse,
                                 kAudioUnitScope_Global, 0, buffer.baseAddress!, &byteCount)
        }
        guard status == noErr, Int(byteCount) >= frequencies.count * MemoryLayout<AudioUnitFrequencyResponseBin>.stride else { return nil }
        let result = bins.prefix(frequencies.count).map(\.mMagnitude)
        return result.allSatisfy { $0.isFinite && $0 > -100 } ? result : nil
    }

    func connect(_ player: AVAudioPlayerNode, in engine: AVAudioEngine, format: AVAudioFormat) {
        engine.attach(unit)
        engine.connect(player, to: unit, format: format)
        engine.connect(unit, to: engine.mainMixerNode, format: format)
    }
}
