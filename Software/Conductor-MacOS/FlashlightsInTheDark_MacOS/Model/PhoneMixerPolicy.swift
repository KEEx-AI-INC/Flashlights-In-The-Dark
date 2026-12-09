import Foundation

enum MixerAudibility {
    static func allows(_ component: String, muted: Set<String>, soloed: Set<String>) -> Bool {
        !muted.contains(component) && (soloed.isEmpty || soloed.contains(component))
    }
}

/// Shared fixed-playback / Live Tap gain calculation. No persistence, audio or network side effects.
enum PhoneMixerPolicy {
    /// Only the existing admitted wire capability is supported. Unknown/new boost
    /// capabilities fail closed; legacy phones never receive >unity assignments.
    static func maximumGain(advertisedVersion: String?, supportedVersion: String) -> Double? {
        guard advertisedVersion == supportedVersion else { return nil }
        return FlockMixerLevels.maximumGain
    }
    static let channels = ["master", "electronics", "primers", "cantamus", "metronome", "reference"]
    static func defaultLevel(_ key: String) -> Double {
        ["master", "electronics", "primers"].contains(key) ? 1 : 0
    }
    static func levels(saved: [String: Double], muted: Set<String>, soloed: Set<String>,
                       seat: SeatPlaybackConfiguration, region: (String) -> Double) -> FlockMixerLevels {
        func component(_ key: String) -> Double {
            MixerAudibility.allows(key, muted: muted, soloed: soloed)
                ? (saved[key] ?? defaultLevel(key)) * region(key) : 0
        }
        return .init(master: (saved["master"] ?? 1) * seat.master,
                     electronics: component("electronics") * seat.electronics,
                     primers: component("primers") * seat.primers,
                     cantamus: component("cantamus"), metronome: component("metronome"),
                     reference: component("reference"), strings: 0)
    }
    /// Diagnostic only: a zero master or zero gain on every line silences
    /// the phone independently of content. Never infer physical output here.
    static func definitelySilent(_ levels: FlockMixerLevels) -> Bool {
        levels.master == 0 ||
            [levels.electronics, levels.primers, levels.cantamus,
             levels.metronome, levels.reference, levels.strings].allSatisfy { $0 == 0 }
    }

    static func liveTap(_ levels: FlockMixerLevels, primersEnabled: Bool) -> FlockMixerLevels {
        .init(master: levels.master, electronics: levels.electronics,
              primers: primersEnabled ? levels.primers : 0, cantamus: levels.cantamus,
              metronome: levels.metronome, reference: levels.reference, strings: 0)
    }
    static func canEditLiveTap(stopped: Bool, preparing: Bool, stopping: Bool,
                               localPrepared: Bool, peerActive: Bool, changingSession: Bool) -> Bool {
        stopped && !preparing && !stopping && !localPrepared && !peerActive && !changingSession
    }
}
