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
}

struct PremiereRosterDocument: Codable, Equatable {
    var version = 1
    var seats: [PremiereSeat]

    static var anonymous: Self {
        Self(seats: (1...4).flatMap { row in
            (1...15).compactMap { column in
                guard !(row == 1 && column == 13) else { return nil }
                return PremiereSeat(id: "r\(row)c\(column)", row: row, column: column,
                    name: "", part: "unreviewed", endpoint: nil, reviewed: false)
            }
        })
    }

    func issues(endpoints: [RehearsalEndpoint], requireAssignments: Bool) -> [String] {
        var result: [String] = []
        let positions = seats.map { "\($0.row):\($0.column)" }
        if version != 1 || seats.count != 59 || Set(seats.map(\.id)).count != seats.count || Set(positions).count != seats.count {
            result.append("Expected 59 unique seats from Clare's four-row arrangement.")
        }
        if seats.contains(where: { !(1...4).contains($0.row) || !(1...15).contains($0.column) || ($0.row == 1 && $0.column == 13) }) {
            result.append("A seat is outside Clare's arrangement.")
        }
        if seats.contains(where: { $0.id != "r\($0.row)c\($0.column)" }) {
            result.append("Seat IDs must match their stable row and column positions.")
        }
        let assigned = seats.compactMap(\.endpoint)
        if Set(assigned).count != assigned.count { result.append("A phone is assigned to more than one seat.") }
        if assigned.contains(where: { !(1...36).contains($0) }) { result.append("Phone numbers must be 1–36.") }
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
    @Published var draft = PremiereRosterDocument.anonymous
    @Published private(set) var approved: PremiereRosterDocument?
    @Published var message = "Private roster draft — no phone assignments approved."
    private let directory: URL

    init() {
        directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FlashlightsPremierePrivate", isDirectory: true)
        if let data = try? Data(contentsOf: directory.appendingPathComponent("draft.json")),
           let doc = try? JSONDecoder().decode(PremiereRosterDocument.self, from: data),
           doc.issues(endpoints: [], requireAssignments: false).isEmpty { draft = doc }
        if let data = try? Data(contentsOf: directory.appendingPathComponent("approved.json")),
           let doc = try? JSONDecoder().decode(PremiereRosterDocument.self, from: data),
           doc.issues(endpoints: [], requireAssignments: false).isEmpty { approved = doc }
    }

    private func write(_ doc: PremiereRosterDocument, name: String) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let url = directory.appendingPathComponent(name)
        try JSONEncoder().encode(doc).write(to: url, options: .atomic)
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
            let doc = try JSONDecoder().decode(PremiereRosterDocument.self, from: Data(contentsOf: url))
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
