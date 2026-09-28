import Foundation
import CryptoKit

/// Monday's matched v2 extension. Old clients can discover but cannot pass preflight.
enum RehearsalProtocol {
    static let capability = "release-v36-rehearsal-1"
    static let epoch = 0

    /// Offset added to a client's local clock to obtain conductor time.
    static func calibration(t1: Double, t2: Double, t3: Double, t4: Double) -> (offset: Double, rtt: Double)? {
        let rtt = (t4 - t1) - (t3 - t2)
        guard [t1, t2, t3, t4].allSatisfy(\.isFinite), t4 >= t1, t3 >= t2,
              rtt >= 0, rtt <= 250 else { return nil }
        return (-((t2 - t1) + (t3 - t4)) / 2, rtt)
    }
}

public struct CueIdentity: Sendable, Equatable {
    public let slot: Int
    public let cueId: String
    public let sequence: Int64
    public let sessionId: String
    public let sentAtMs: Int64
}

public struct ClientCueAck: Sendable {
    public let slot: Int
    public let deviceId: String
    public let cueId: String
    public let sequence: Int64
    public let sessionId: String
    public let protocolVersion: Int
    public let status: String
    public let epoch: Int

    public var detail: String = ""
    var successful: Bool { ["accepted", "duplicate", "scheduled", "stopped"].contains(status) }
    var terminal: Bool { successful || ["failed", "rejected"].contains(status) }
    func matches(_ cue: CueIdentity) -> Bool {
        slot == cue.slot && cueId == cue.cueId && sequence == cue.sequence &&
        sessionId == cue.sessionId && protocolVersion == Int(ConcertProtocol.version) && epoch == RehearsalProtocol.epoch
    }
}

/// An explicit physical bench roster, never a replacement for production's 36 slots.
struct BenchRoster: Equatable, Sendable {
    let deviceIdsBySlot: [Int: String]
    var slots: [Int] { deviceIdsBySlot.keys.sorted() }

    init?(deviceIdsBySlot: [Int: String]) {
        guard [2, 6].contains(deviceIdsBySlot.count),
              deviceIdsBySlot.keys.allSatisfy({ (1...36).contains($0) }),
              deviceIdsBySlot.values.allSatisfy({ !$0.isEmpty }),
              Set(deviceIdsBySlot.values).count == deviceIdsBySlot.count else { return nil }
        self.deviceIdsBySlot = deviceIdsBySlot
    }

    static func capture(slots: [Int], clients: [Int: ClientReadiness],
                        session: String, hash: String, conflicts: Set<Int>, now: Date = Date()) -> BenchRoster? {
        guard [2, 6].contains(slots.count), Set(slots).count == slots.count, !hash.isEmpty else { return nil }
        var identities: [Int: String] = [:]
        for slot in slots {
            guard !conflicts.contains(slot), let client = clients[slot],
                  client.slot == slot, client.sessionId == session, client.showHash == hash,
                  client.capability == RehearsalProtocol.capability, client.epoch == RehearsalProtocol.epoch,
                  now.timeIntervalSince(client.receivedAt) >= 0,
                  now.timeIntervalSince(client.receivedAt) <= 18 else { return nil }
            identities[slot] = client.deviceId
        }
        return BenchRoster(deviceIdsBySlot: identities)
    }

    func contains(slot: Int, deviceId: String?) -> Bool {
        guard let expected = deviceIdsBySlot[slot] else { return false }
        return deviceId == expected
    }
}

public struct ClientReadiness: Sendable {
    public let slot: Int
    public let deviceId: String
    public let sessionId: String
    public let capability: String
    public let showHash: String
    public let status: String
    public let epoch: Int
    public let preparedEventId: Int
    public let receivedAt: Date
    public var diagnosticCapability: String = ""
    public var singerProfile: String = ""

    func isReady(session: String, hash: String, event: Int?, now: Date = Date()) -> Bool {
        !hash.isEmpty && !deviceId.isEmpty && sessionId == session && showHash == hash &&
        capability == RehearsalProtocol.capability && status == "ready" && epoch == RehearsalProtocol.epoch &&
        now.timeIntervalSince(receivedAt) <= 18 && (event == nil || preparedEventId == event)
    }
}

public struct RehearsalEndpoint: Decodable, Identifiable {
    public let slot: Int
    public let endpointId: String
    public let role: String
    public let audioLane: String?
    public var id: Int { slot }
}

struct RehearsalShowMetadata: Decodable {
    let releaseCapability: String
    let showHash: String
    let runtimeReady: Bool
    let profileId: String
    let requiredAudioAssets: [String]
    let audioAssetHashes: [String: String]
    let endpoints: [RehearsalEndpoint]

    var valid: Bool {
        releaseCapability == RehearsalProtocol.capability && profileId == "v36_rehearsal" &&
        showHash.count == 64 && showHash.allSatisfy(\.isHexDigit) &&
        Set(endpoints.map(\.slot)) == Set(1...36) && endpoints.count == 36 &&
        endpoints.filter { $0.role == "primary" }.count == 30 &&
        endpoints.filter { $0.role == "reserve" }.count == 6
    }
    var canPerform: Bool {
        valid && runtimeReady && !requiredAudioAssets.isEmpty &&
        requiredAudioAssets.allSatisfy { audioAssetHashes[$0]?.count == 64 }
    }

    static func load() -> RehearsalShowMetadata? {
        let fallback = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("Software/Conductor-MacOS/FlashlightsInTheDark_MacOS/Resources/event_recipes.json")
        let url = Bundle.main.url(forResource: "event_recipes", withExtension: "json") ?? fallback
        guard let data = try? Data(contentsOf: url) else { return nil }
        return decodeVerified(data)
    }

    /// Generator contract: compact sorted JSON. Hash the original lexical form,
    /// avoiding float reserialization differences between Swift and Dart.
    static func decodeVerified(_ data: Data) -> RehearsalShowMetadata? {
        guard let value = try? JSONDecoder().decode(Self.self, from: data), value.valid,
              let text = String(data: data, encoding: .utf8) else { return nil }
        let field = ",\"showHash\":\"\(value.showHash)\""
        let fragments = text.trimmingCharacters(in: .newlines).components(separatedBy: field)
        guard fragments.count == 2 else { return nil }
        let digest = SHA256.hash(data: Data(fragments.joined().utf8)).map { String(format: "%02x", $0) }.joined()
        return digest == value.showHash ? value : nil
    }
}

/// Filters only genuinely usable recent observations; rejected probes never
/// refresh an old calibration. A sustained real clock change still propagates.
struct ClockOffsetFilter {
    private var samples: [(time: Double, offset: Double)] = []
    mutating func accept(offset: Double, rtt: Double, at time: Double) -> Double? {
        guard offset.isFinite, time.isFinite, rtt.isFinite, rtt >= 0, rtt <= 100 else { return nil }
        samples.removeAll { time - $0.time > 3 || time < $0.time }
        samples.append((time, offset))
        samples = Array(samples.suffix(5))
        let offsets = samples.map(\.offset).sorted()
        return offsets[(offsets.count - 1) / 2]
    }
}
