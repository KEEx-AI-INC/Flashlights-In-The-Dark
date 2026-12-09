import Foundation
import CryptoKit

enum SpatialLightLane: String, Codable, CaseIterable {
    case zone1 = "zone_1", zone2 = "zone_2", zone3 = "zone_3"
    case zone4 = "zone_4", zone5 = "zone_5", zone6 = "zone_6"
    var number: Int { Self.allCases.firstIndex(of: self)! + 1 }
    var label: String { "Light \(number)" }
    var location: String {
        switch self {
        case .zone1: return "Stage right"
        case .zone6: return "Stage left"
        default: return "Zone \(number)"
        }
    }
}

enum StageOrientation: String, Codable, CaseIterable {
    case unconfirmed, column1IsStageRight, column15IsStageRight
    var label: String {
        switch self {
        case .unconfirmed: return "Legacy · orientation unconfirmed"
        case .column1IsStageRight: return "Column 1 is performers’ stage right"
        case .column15IsStageRight: return "Column 15 is performers’ stage right"
        }
    }
    func lane(row: Int, column: Int, part: String) -> SpatialLightLane? {
        let assignedParts = ["soprano_l1", "soprano_l2", "alto_l1", "alto_l2", "tenor_l", "bass_l",
                             "soprano_shadow", "alto_shadow", "baritone_shadow"]
        guard self != .unconfirmed, (1...4).contains(row), (1...15).contains(column),
              assignedParts.contains(part) else { return nil }
        let rank = self == .column1IsStageRight ? column - 1 : 15 - column
        return SpatialLightLane.allCases[rank * 6 / 15]
    }
}

struct SpatialLightPlan: Decodable {
    static let version = "spatial-light-lanes-1"
    struct Lane: Decodable { let id: SpatialLightLane; let label: String; let frames: [[Double]] }
    let version: String
    let duration: Double
    let direction: String
    let lanes: [Lane]
    func validate() throws {
        guard version == Self.version, direction == "stage-right-to-stage-left",
              duration.isFinite, duration > 0, lanes.map(\.id) == SpatialLightLane.allCases,
              lanes.allSatisfy({ lane in
                  !lane.frames.isEmpty &&
                  lane.frames.allSatisfy { $0.count == 2 && $0[0].isFinite && $0[1].isFinite && (0...duration).contains($0[0]) && (0...1).contains($0[1]) } &&
                  lane.frames.first?[0] == 0 &&
                  zip(lane.frames, lane.frames.dropFirst()).allSatisfy { $0[0] < $1[0] } &&
                  lane.frames.last?[0] == duration && lane.frames.last?[1] == 0
              }) else { throw CocoaError(.fileReadCorruptFile) }
    }
    static func load(bundle: Bundle = .main) throws -> (plan: Self, hash: String) {
        guard let url = bundle.url(forResource: "spatial_light_lanes", withExtension: "json") else { throw CocoaError(.fileNoSuchFile) }
        let data = try Data(contentsOf: url)
        let plan = try JSONDecoder().decode(Self.self, from: data)
        try plan.validate()
        return (plan, SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
    }
    func level(lane: SpatialLightLane, at seconds: Double) -> Double {
        guard seconds >= 0, seconds < duration,
              let frames = lanes.first(where: { $0.id == lane })?.frames else { return 0 }
        return Self.level(frames: frames, at: seconds)
    }
    static func level(frames: [[Double]], at seconds: Double) -> Double {
        var low = 0, high = frames.count
        while low < high {
            let middle = (low + high) / 2
            if frames[middle][0] <= seconds { low = middle + 1 } else { high = middle }
        }
        return low > 0 ? frames[low - 1][1] : 0
    }
}

/// Separate private configuration: never rewrite a roster or a musical role.
struct SpatialLightingStore {
    struct Configuration: Codable { let version: String; let orientation: StageOrientation }
    let directory: URL
    init(directory: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
         .appendingPathComponent("FlashlightsPremierePrivate", isDirectory: true)) { self.directory = directory }
    func load() -> StageOrientation {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent("spatial-lighting.json")),
              let config = try? JSONDecoder().decode(Configuration.self, from: data),
              config.version == SpatialLightPlan.version else { return .unconfirmed }
        return config.orientation
    }
    func save(_ orientation: StageOrientation, defaults: UserDefaults = .standard) throws {
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        let backup = directory.appendingPathComponent("spatial-lighting-backup-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: backup, withIntermediateDirectories: false,
                                    attributes: [.posixPermissions: 0o700])
        for name in ["draft.json", "approved.json", "participation.json", "spatial-lighting.json"] {
            let source = directory.appendingPathComponent(name)
            if manager.fileExists(atPath: source.path) { try manager.copyItem(at: source, to: backup.appendingPathComponent(name)) }
        }
        let keys = ["seatPlaybackConfigurations", "phoneMixLevels", "phoneGroupLevels", "electronicsRouteOverrides"]
        let preferences = Dictionary(uniqueKeysWithValues: keys.compactMap { key in defaults.object(forKey: key).map { (key, $0) } })
        let preferenceData = try PropertyListSerialization.data(fromPropertyList: preferences, format: .binary, options: 0)
        try preferenceData.write(to: backup.appendingPathComponent("routing-preferences.plist"), options: .atomic)
        let data = try JSONEncoder().encode(Configuration(version: SpatialLightPlan.version, orientation: orientation))
        let target = directory.appendingPathComponent("spatial-lighting.json")
        let temporary = directory.appendingPathComponent(".spatial-lighting-\(UUID().uuidString).json")
        defer { try? manager.removeItem(at: temporary) }
        try data.write(to: temporary, options: .atomic)
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
        if manager.fileExists(atPath: target.path) {
            _ = try manager.replaceItemAt(target, withItemAt: temporary)
        } else {
            try manager.moveItem(at: temporary, to: target)
        }
    }
}

/// Additive beat-prepare fields; the existing musical `lane` is never changed.
enum SpatialLightRouting {
    /// Reserves and unconfirmed/unassigned seats remain inactive, even with a saved preference.
    static func resolvedLane(orientation: StageOrientation, row: Int, column: Int, part: String,
                             override: SpatialLightLane?) -> SpatialLightLane? {
        guard let automatic = orientation.lane(row: row, column: column, part: part) else { return nil }
        return override ?? automatic
    }
    static func fields(orientation: StageOrientation, row: Int, column: Int, part: String,
                       enabled: Bool, capability: String?, planHash: String?, laneOverride: SpatialLightLane? = nil) throws -> [String: Any] {
        guard orientation != .unconfirmed else { return [:] }
        let lane = enabled ? resolvedLane(orientation: orientation, row: row, column: column, part: part, override: laneOverride) : nil
        if capability != SpatialLightPlan.version {
            guard lane == nil else {
                throw NSError(domain: "Rehearsal", code: 1, userInfo: [NSLocalizedDescriptionKey: "Client update required for spatial light lanes."])
            }
            return ["lights": false]
        }
        guard let hash = planHash, hash.count == 64 else { throw CocoaError(.fileReadCorruptFile) }
        return ["lights": lane != nil, "lightRouting": SpatialLightPlan.version,
                "lightLane": lane?.rawValue ?? "off", "lightPlanHash": hash]
    }
}
