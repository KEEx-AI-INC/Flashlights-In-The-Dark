import AppKit
import Combine
import UniformTypeIdentifiers

struct PremiereSeat: Codable, Identifiable, Equatable {
    var id: String
    var row: Int
    var column: Int
    var name: String
    var part: String
    var endpoint: Int?
    var reviewed: Bool
    var phonePlatform: String?
    var phoneModel: String?
    /// Official seasonal choir part, independent of composition role and physical light lane.
    var choirVoicePart: String?
}

/// Additive metadata only: never infer an official part from a composition/audio role.
enum ChoirVoicePartMetadata {
    static let allowed: Set<String> = ["Soprano 1", "Soprano 2", "Alto 1", "Alto 2",
                                       "Tenor 1", "Tenor 2", "Bari/Bass 1", "Bass 2"]
    static func valid(_ value: String?) -> String? {
        guard let value, allowed.contains(value) else { return nil }
        return value
    }

    /// Preserve each document's own explicit value. Never copy unapproved draft fields into approval.
    /// Sidecars may use stable IDs; the existing seasonal sidecar uses unique given names.
    static func applyingDefaults(_ document: PremiereRosterDocument, defaults: [String: String]) -> PremiereRosterDocument {
        var result = document
        func givenName(_ seat: PremiereSeat) -> String {
            let first = seat.name.split(separator: " ").first.map(String.init) ?? ""
            return first == "Shanon" ? "Shannon" : first
        }
        let counts = Dictionary(grouping: document.seats.filter { !$0.name.isEmpty && $0.row <= 4 }, by: givenName)
        for index in result.seats.indices {
            let seat = result.seats[index]
            let first = givenName(seat)
            let fallback = valid(defaults[seat.id]) ?? valid(defaults[seat.name])
                ?? (counts[first]?.count == 1 ? valid(defaults[first]) : nil)
            result.seats[index].choirVoicePart = valid(seat.choirVoicePart) ?? fallback
        }
        return result
    }

    static func rosterData(_ seats: [PremiereSeat]) throws -> Data {
        let rows = seats.map { seat in
            var row = ["id": seat.id, "name": seat.name, "part": seat.part]
            if let official = valid(seat.choirVoicePart) { row["choirVoicePart"] = official }
            return row
        }
        return try JSONSerialization.data(withJSONObject: rows)
    }
}

struct PremiereRosterDocument: Codable, Equatable {
    var version = 1
    var seats: [PremiereSeat]

    static let anonymous: Self = Self(seats: (1...5).flatMap { row in
            (1...15).compactMap { column in
                return PremiereSeat(id: "r\(row)c\(column)", row: row, column: column,
                    name: row == 5 ? (column <= 3 ? "Controller’s Device \(column)" : "Hot Reserve \(column)") : (row == 1 && column == 13 ? "Unassigned choir seat" : ""), part: row == 5 ? "reserve" : "unreviewed", endpoint: nil, reviewed: false)
            }
        })

    /// Add only missing positions; preserve every saved identity and assignment.
    func expanded() -> Self {
        var result = self
        for seat in Self.anonymous.seats where !result.seats.contains(where: { $0.id == seat.id }) {
            result.seats.append(seat)
        }
        return result
    }

    func issues(endpoints: [RehearsalEndpoint], requireAssignments: Bool) -> [String] {
        var result: [String] = []
        let positions = seats.map { "\($0.row):\($0.column)" }
        if version != 1 || seats.count != 75 || Set(seats.map(\.id)).count != seats.count || Set(positions).count != seats.count {
            result.append("Expected 60 choir seats and 15 hot reserve seats.")
        }
        if seats.contains(where: { !(1...5).contains($0.row) || !(1...15).contains($0.column) }) {
            result.append("A seat is outside Clare's arrangement.")
        }
        if seats.contains(where: { $0.id != "r\($0.row)c\($0.column)" }) {
            result.append("Seat IDs must match their stable row and column positions.")
        }
        let assigned = seats.compactMap(\.endpoint)
        if Set(assigned).count != assigned.count { result.append("A phone is assigned to more than one seat.") }
        if assigned.contains(where: { !(1...DeviceAssignmentRegistry.capacity).contains($0) }) { result.append("Technical routes must be 1–75.") }
        if requireAssignments {
            if seats.contains(where: { !$0.reviewed }) { result.append("Review every singer name and part before approval.") }
            if Set(assigned) != Set(endpoints.map(\.slot)) || endpoints.count != 36 {
                result.append("Assign all 30 primary and six reserve endpoints explicitly.")
            }
        }
        return result
    }

    func routingWarnings(endpoints: [RehearsalEndpoint]) -> [String] {
        seats.compactMap { seat in
            guard let slot = seat.endpoint, let endpoint = endpoints.first(where: { $0.slot == slot }),
                  endpoint.role == "primary", seat.part != endpoint.audioLane else { return nil }
            return "\(seat.id): \(seat.part) carries phone \(slot), audio lane \(endpoint.audioLane ?? "unknown")"
        }
    }
}

/// Private application-support data; never an app bundle or source-control asset.
@MainActor final class PremiereRosterStore: ObservableObject {
    @Published var draft = PremiereRosterDocument.anonymous { didSet { cachedSeats = nil } }
    @Published private(set) var approved: PremiereRosterDocument? { didSet { cachedSeats = nil; cachedApproval = nil } }
    @Published var message = "Private roster draft — no phone assignments approved."
    private var cachedSeats: [String: PremiereSeat]?
    private var cachedApproval: (slots: [Int], valid: Bool)?
    var seatsByPosition: [String: PremiereSeat] {
        if let cachedSeats { return cachedSeats }
        let result = Dictionary((approved ?? draft).seats.map { ("\($0.row):\($0.column)", $0) }, uniquingKeysWith: { first, _ in first })
        cachedSeats = result
        return result
    }
    func hasValidApproval(endpoints: [RehearsalEndpoint]) -> Bool {
        // Approval validation depends on slot membership/count, not endpoint labels.
        let slots = endpoints.map(\.slot).sorted()
        if let cachedApproval, cachedApproval.slots == slots { return cachedApproval.valid }
        let valid = approved?.issues(endpoints: endpoints, requireAssignments: true).isEmpty == true
        cachedApproval = (slots, valid)
        return valid
    }
    private let directory: URL

    // Immutable disk snapshots are shared; editing copies remain private to each view.
    // Explicit saves invalidate immediately. External edits are detected at most one second later.
    struct Snapshot {
        let draft: PremiereRosterDocument
        let approved: PremiereRosterDocument?
        let namedSeats: [PremiereSeat]
        let namedByID: [String: PremiereSeat]
        let approvedBySlot: [Int: String]

        init(draft: PremiereRosterDocument, approved: PremiereRosterDocument?) {
            self.draft = draft
            self.approved = approved
            namedSeats = draft.seats.filter { !$0.name.isEmpty }
            namedByID = Dictionary(uniqueKeysWithValues: namedSeats.map { ($0.id, $0) })
            approvedBySlot = Dictionary(uniqueKeysWithValues: (approved?.seats ?? []).compactMap { seat in
                seat.endpoint.map { ($0, seat.id) }
            })
        }
    }

    private static let defaultDirectory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("FlashlightsPremierePrivate", isDirectory: true)
    private static var diskCache: (directory: URL, signature: String, snapshot: Snapshot)?
    private static var nextDiskCheck: TimeInterval = 0

    init(directory override: URL? = nil) {
        directory = override ?? Self.defaultDirectory
        let snapshot = Self.snapshot(directory: directory)
        draft = snapshot.draft
        approved = snapshot.approved
    }

    /// Read-only lookups share the disk snapshot and its indices. A saved edit
    /// invalidates the snapshot before the next admission or signature check.
    static func snapshot(directory override: URL? = nil) -> Snapshot {
        let directory = override ?? defaultDirectory
        let now = ProcessInfo.processInfo.systemUptime
        if let cache = diskCache, cache.directory == directory, now < nextDiskCheck {
            return cache.snapshot
        }
        let signature = ["draft.json", "approved.json", "fall-2026-voice-parts.json"].map { name in
            let values = try? directory.appendingPathComponent(name).resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            return "\(name):\(values?.contentModificationDate?.timeIntervalSince1970 ?? -1):\(values?.fileSize ?? -1)"
        }.joined(separator: "|")
        nextDiskCheck = now + 1
        if let cache = diskCache, cache.directory == directory, cache.signature == signature {
            return cache.snapshot
        }
        func load(_ name: String) -> PremiereRosterDocument? {
            guard let data = try? Data(contentsOf: directory.appendingPathComponent(name)),
                  let doc = try? JSONDecoder().decode(PremiereRosterDocument.self, from: data) else { return nil }
            let expanded = doc.expanded()
            return expanded.issues(endpoints: [], requireAssignments: false).isEmpty ? expanded : nil
        }
        let sidecar = (try? Data(contentsOf: directory.appendingPathComponent("fall-2026-voice-parts.json")))
            .flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
        let draft = ChoirVoicePartMetadata.applyingDefaults(load("draft.json") ?? .anonymous, defaults: sidecar)
        let approved = load("approved.json").map { ChoirVoicePartMetadata.applyingDefaults($0, defaults: sidecar) }
        let snapshot = Snapshot(draft: draft, approved: approved)
        diskCache = (directory, signature, snapshot)
        return snapshot
    }

    private func write(_ doc: PremiereRosterDocument, name: String) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let url = directory.appendingPathComponent(name)
        try JSONEncoder().encode(doc).write(to: url, options: .atomic)
        Self.diskCache = nil
        Self.nextDiskCheck = 0
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    func saveDraft() {
        do { try write(draft, name: "draft.json"); message = "Private draft saved. Active assignment unchanged." }
        catch { message = "Could not save roster: \(error.localizedDescription)" }
    }

    func importDraft() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        do {
            let doc = try JSONDecoder().decode(PremiereRosterDocument.self, from: Data(contentsOf: url)).expanded()
            let issues = doc.issues(endpoints: [], requireAssignments: false)
            guard issues.isEmpty else { message = issues.joined(separator: "\n"); return }
            draft = doc
            saveDraft()
        } catch { message = "Could not import roster: \(error.localizedDescription)" }
    }

    func approve(endpoints: [RehearsalEndpoint]) {
        let issues = draft.issues(endpoints: endpoints, requireAssignments: true)
        guard issues.isEmpty else { message = issues.joined(separator: "\n"); return }
        let alert = NSAlert()
        alert.messageText = "Activate this seating revision?"
        let warnings = draft.routingWarnings(endpoints: endpoints)
        alert.informativeText = "30 active and six reserve assignments will replace the previous local revision. Seating does not change musical routes.\n\n" +
            (warnings.isEmpty ? "Singer parts match their assigned audio lanes." : "Review these deliberate cross-part carriers:\n" + warnings.joined(separator: "\n"))
        alert.addButton(withTitle: "Activate reviewed assignments")
        alert.addButton(withTitle: "Keep draft")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        do {
            try write(draft, name: "approved.json")
            approved = draft
            message = "Seating assignments approved locally. Musical routes are unchanged."
        } catch { message = "Approval could not be saved: \(error.localizedDescription)" }
    }
}

/// Uses the same held/linear keyframe rule as the phone, not a separate animation.
enum StageLightLevel {
    static func value(_ frames: [EventLightKeyframe], elapsedMs: Double) -> Double {
        guard elapsedMs.isFinite, elapsedMs >= 0, let first = frames.first else { return 0 }
        if elapsedMs < first.atMs { return 0 }
        var previous = first
        for next in frames.dropFirst() {
            if elapsedMs < next.atMs {
                let value: Double
                if previous.interpolation == "step" || next.atMs <= previous.atMs { value = previous.level }
                else { value = previous.level + (next.level - previous.level) * ((elapsedMs - previous.atMs) / (next.atMs - previous.atMs)) }
                return min(1, max(0, value))
            }
            previous = next
        }
        return min(1, max(0, previous.level))
    }
}
