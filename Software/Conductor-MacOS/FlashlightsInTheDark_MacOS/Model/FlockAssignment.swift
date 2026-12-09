import Foundation

/// Runtime identity comes from the existing admitted OSC assignment, never a name
/// entered into this transport or an anonymous discovery packet.
struct FlockPhoneIdentity: Codable, Equatable {
    let deviceID: String
    let seatID: String
    let slot: Int
    func validate() throws {
        guard !deviceID.isEmpty, deviceID.utf8.count <= 128,
              !seatID.isEmpty, seatID.utf8.count <= 64,
              (1...75).contains(slot),
              deviceID.unicodeScalars.allSatisfy({ !$0.properties.isWhitespace && !CharacterSet.controlCharacters.contains($0) }),
              seatID.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) || "_-".unicodeScalars.contains($0) }) else {
            throw FlockTimelineError.invalid("Invalid admitted phone identity")
        }
    }
}

struct FlockMixerLevels: Codable, Equatable {
    // Current released wire capability, including iPhone31, is attenuation-only.
    // A future boost receiver needs a new negotiated capability before this may change.
    static let maximumGain:Double = 1
    let master: Double
    let electronics: Double
    let primers: Double
    let cantamus: Double
    let metronome: Double
    let reference: Double
    let strings: Double
    func validate() throws {
        guard [master,electronics,primers,cantamus,metronome,reference,strings].allSatisfy({ $0.isFinite && (0...Self.maximumGain).contains($0) }) else {
            throw FlockTimelineError.invalid("Mixer levels must be finite and bounded")
        }
    }
}

struct FlockAssignment: Codable, Equatable {
    let identity: FlockPhoneIdentity
    let primerLane: String
    let primerBank: String
    let electronicsRoute: String
    let contentManifestSHA256: String
    let mix: FlockMixerLevels
    let lightsEnabled: Bool
    var lightRouting: String = "off"
    var lightLane: String? = nil
    var lightPlanHash: String? = nil
    var audioOffsetMs: Double = 0
    var lightOffsetMs: Double = 0
    var rehearsalGain: Double? = nil
    var gainCapability: String? = nil
    static let boostCapability = "flock-prepared-gain-2x-v1"

    static let lanes: Set<String> = ["soprano_l1","soprano_l2","alto_l1","alto_l2","tenor_l","bass_l","soprano_shadow","alto_shadow","baritone_shadow"]
    func validate() throws {
        try identity.validate(); try mix.validate()
        let boost = rehearsalGain ?? 1
        guard boost.isFinite, (0...2).contains(boost),
              (gainCapability == nil && boost == 1) || gainCapability == Self.boostCapability else {
            throw FlockTimelineError.invalid("Unsupported rehearsal gain capability")
        }
        guard mix.strings == 0 else { throw FlockTimelineError.invalid("No verified strings resource exists for this release") }
        // Nonzero seat offsets are explicitly refused in this first integrated
        // mode; unchanged fixed-tempo mode remains available. Never ignore them.
        guard audioOffsetMs == 0, lightOffsetMs == 0 else { throw FlockTimelineError.invalid("Live Tap seat timing offsets are not yet qualified") }
        if lightsEnabled {
            switch lightRouting {
            case "legacy-seat":
                guard lightLane == nil, lightPlanHash == FlockTimelineContract.beatTransportSHA256 else { throw FlockTimelineError.invalid("Invalid legacy seat light binding") }
            case "spatial-light-lanes-1":
                guard let lane = lightLane, ["zone_1", "zone_2", "zone_3", "zone_4", "zone_5", "zone_6"].contains(lane),
                      lightPlanHash == FlockTimelineContract.spatialLightPlanSHA256 else { throw FlockTimelineError.invalid("Invalid spatial light binding") }
            default: throw FlockTimelineError.invalid("Unsupported light routing")
            }
        } else if lightRouting != "off" || lightLane != nil || lightPlanHash != nil { throw FlockTimelineError.invalid("Disabled lights carry an active route") }
        guard Self.lanes.contains(primerLane), ["normal","dry"].contains(primerBank),
              ["left","stereo","right","off"].contains(electronicsRoute),
              contentManifestSHA256 == FlockTimelineContract.contentManifestSHA256,
              contentManifestSHA256 != String(repeating:"0",count:64) else {
            throw FlockTimelineError.invalid("Unverified lane, bank, route or generated content")
        }
    }
}

/// Offered only inside a validated existing /rehearsal/transport OSC envelope.
/// The phone uses the trusted datagram sender as host; packet text cannot redirect
/// it to an arbitrary destination. This ephemeral token is not persistent access.
struct FlockAdmissionOffer: Codable, Equatable {
    let sessionID: UUID
    let offerID: UUID
    let identity: FlockPhoneIdentity
    let port: UInt16
    let contentManifestSHA256: String
    func validate() throws {
        try identity.validate()
        guard port >= 1024, contentManifestSHA256 == FlockTimelineContract.contentManifestSHA256,
              contentManifestSHA256 != String(repeating:"0",count:64) else { throw FlockTimelineError.invalid("Invalid release offer") }
    }
}
