import Foundation
import AVFoundation

/// Frozen, per-track digital gain for the existing explicitly routed AVAudioPlayer path.
/// AVAudioPlayer.volume is attenuation-only (0...1). Above unity, multiply decoded
/// Float32 samples once during silent preparation; leave native player gain at 1.
/// No limiter/normalizer, no OS volume or route change, no new playback engine.
final class MacPreparedGainAsset {
    static let maximumGain: Float = 2
    let url: URL
    let nativeGain: Float
    let requestedGain: Float
    private let ownedDirectory: URL?
    private init(url: URL, nativeGain: Float, requestedGain: Float, ownedDirectory: URL?) {
        self.url = url; self.nativeGain = nativeGain; self.requestedGain = requestedGain
        self.ownedDirectory = ownedDirectory
    }
    deinit { if let ownedDirectory { try? FileManager.default.removeItem(at: ownedDirectory) } }

    static func prepare(source: URL, gain: Float,
                        temporaryRoot: URL = FileManager.default.temporaryDirectory,
                        permitted: () -> Bool) throws -> MacPreparedGainAsset {
        guard gain.isFinite, (0...maximumGain).contains(gain) else {
            throw NSError(domain: "MacGain", code: 1, userInfo: [NSLocalizedDescriptionKey: "Mac music gain must be between 0% and 200%."])
        }
        guard permitted() else { throw CancellationError() }
        // Preserve the original compressed/PCM path and every existing sub-unity level.
        guard gain > 1 else { return .init(url: source, nativeGain: gain, requestedGain: gain, ownedDirectory: nil) }
        let directory = temporaryRoot.appendingPathComponent("Flashlights-gain-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var committed = false
        defer { if !committed { try? FileManager.default.removeItem(at: directory) } }
        let outputURL = directory.appendingPathComponent("prepared.caf")
        let input = try AVAudioFile(forReading: source, commonFormat: .pcmFormatFloat32, interleaved: false)
        let format = input.processingFormat
        guard format.sampleRate.isFinite, format.sampleRate > 0, format.channelCount > 0,
              format.channelCount <= 64, input.length > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_384) else {
            throw NSError(domain: "MacGain", code: 2, userInfo: [NSLocalizedDescriptionKey: "Cannot decode the pinned music asset for boost."])
        }
        // Float CAF preserves above-full-scale samples instead of clipping them prematurely.
        // The eventual mix/hardware can clip, as the operator-facing warning states.
        do {
            var fileSettings = format.settings
            fileSettings[AVLinearPCMIsNonInterleaved] = false
            let output = try AVAudioFile(forWriting: outputURL, settings: fileSettings,
                                         commonFormat: .pcmFormatFloat32, interleaved: false)
            var frames: AVAudioFramePosition = 0
            while frames < input.length {
                guard permitted() else { throw CancellationError() }
                try input.read(into: buffer, frameCount: AVAudioFrameCount(min(16_384, input.length - frames)))
                guard buffer.frameLength > 0, let channels = buffer.floatChannelData else {
                    throw NSError(domain: "MacGain", code: 3)
                }
                for channel in 0..<Int(format.channelCount) {
                    for frame in 0..<Int(buffer.frameLength) {
                        let value = channels[channel][frame] * gain
                        guard value.isFinite else { throw NSError(domain: "MacGain", code: 4) }
                        channels[channel][frame] = value
                    }
                }
                try output.write(from: buffer)
                frames += AVAudioFramePosition(buffer.frameLength)
            }
            guard frames == input.length, permitted() else { throw CancellationError() }
        } // Close/finalize the file before AVAudioPlayer opens it.
        let readback = try AVAudioFile(forReading: outputURL)
        guard readback.length == input.length, readback.processingFormat.sampleRate == format.sampleRate,
              readback.processingFormat.channelCount == format.channelCount, permitted() else {
            throw NSError(domain: "MacGain", code: 5, userInfo: [NSLocalizedDescriptionKey: "Boost preparation changed audio timing or format."])
        }
        committed = true
        return .init(url: outputURL, nativeGain: 1, requestedGain: gain, ownedDirectory: directory)
    }
}
