import Foundation
import Combine

/// Human-maintained recruitment evidence, deliberately independent of live
/// readiness, endpoint assignments and permission to transmit a cue.
enum ParticipationStatus: String, Codable, CaseIterable, Identifiable {
    case unrecorded, prospective, confirmed, proven
    var id: String { rawValue }
    var label: String {
        switch self {
        case .unrecorded: return "Not recorded"
        case .prospective: return "Prospective registrant"
        case .confirmed: return "Registered participant"
        case .proven: return "Registered & proven"
        }
    }
    var explanation: String {
        switch self {
        case .unrecorded: return "Participation has not been recorded."
        case .prospective: return "We suspect this person will be willing to participate."
        case .confirmed: return "This person has confirmed participation with their device."
        case .proven: return "This device has been witnessed working effectively for the production."
        }
    }
}

struct ParticipationRecord: Codable, Equatable {
    var status: ParticipationStatus = .unrecorded
    var setupNote: String = ""
    var evidence: String = ""
}

struct SuppliedPhone: Codable, Equatable, Identifiable {
    var id: String
    var label: String
    var record: ParticipationRecord
}

struct ParticipationDocument: Codable, Equatable {
    var version = 1
    var seats: [String: ParticipationRecord] = [:]
    var suppliedPhones: [SuppliedPhone] = []

    /// The evidence captured for the current premiere round.  These are stable
    /// seat IDs, rather than routing or device assignments, so they remain
    /// valid when a phone is moved or replaced.
    static var premiereBaseline: Self {
        let registered = [
            "r1c9", "r1c11", "r1c12", "r2c4", "r2c9", "r2c11", "r2c12", "r2c13", "r2c14", "r2c15",
            "r3c1", "r3c5", "r3c8", "r3c9", "r3c10", "r3c11", "r3c12", "r3c14", "r3c15",
            "r4c3", "r4c5", "r4c8", "r4c9", "r4c10", "r4c11", "r4c13", "r4c14"
        ]
        var records = Dictionary(uniqueKeysWithValues: registered.map { ($0, ParticipationRecord(status: .confirmed)) })
        records["r3c5"]?.setupNote = "Android reported; confirm participation and test device."
        records["r3c9"]?.setupNote = "Android reported; confirm participation and test device."
        records["r4c10"]?.setupNote = "Reported the app downloaded; identify and test device."
        records["r4c8"]?.setupNote = "Assigned Light Chorus; reported no app access. Provision current build."
        for id in registered { records[id] = ParticipationRecord(status: .confirmed) }
        return Self(
            seats: records,
            suppliedPhones: [
                SuppliedPhone(id: "composer-phone-1", label: "Phone 1", record: ParticipationRecord(status: .proven, evidence: "Composer-supplied chorus phone; witnessed working.")),
                SuppliedPhone(id: "composer-phone-2", label: "Phone 2", record: ParticipationRecord(status: .proven, evidence: "Composer-supplied chorus phone; witnessed working."))
            ]
        )
    }

    var isValid: Bool {
        let seatIDs = Set(PremiereRosterDocument.anonymous.seats.map(\.id))
        return version == 1 && Set(seats.keys).isSubset(of: seatIDs) &&
            Set(suppliedPhones.map(\.id)).count == suppliedPhones.count &&
            suppliedPhones.allSatisfy { !$0.id.isEmpty && !$0.label.isEmpty }
    }
}

@MainActor final class ParticipationRegistry: ObservableObject {
    @Published var document = ParticipationDocument.premiereBaseline
    @Published private(set) var message = ""
    private let directory: URL

    init(directory: URL? = nil) {
        self.directory = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FlashlightsPremierePrivate", isDirectory: true)
        let file = self.directory.appendingPathComponent("participation.json")
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        do {
            let decoded = try JSONDecoder().decode(ParticipationDocument.self, from: Data(contentsOf: file))
            guard decoded.isValid else { throw CocoaError(.fileReadCorruptFile) }
            // Apply this explicit roster revision to the named seats while
            // retaining setup notes and evidence already entered locally.
            var merged = decoded
            for (seatID, baselineRecord) in ParticipationDocument.premiereBaseline.seats {
                var record = merged.seats[seatID] ?? baselineRecord
                // Preserve the operator's current status, including proven or removed.
                if record.setupNote.isEmpty { record.setupNote = baselineRecord.setupNote }
                merged.seats[seatID] = record
            }
            if merged.suppliedPhones.isEmpty {
                merged.suppliedPhones = ParticipationDocument.premiereBaseline.suppliedPhones
            }
            document = merged
            if merged != decoded { save() }
        } catch { message = "Participation file could not be read. Do not overwrite it until reviewed: \(error.localizedDescription)" }
    }

    func record(for seatID: String) -> ParticipationRecord { document.seats[seatID] ?? ParticipationRecord() }

    var prospectiveCount: Int { document.seats.values.filter { $0.status == .prospective }.count }
    var registeredCount: Int { document.seats.values.filter { $0.status == .confirmed }.count }
    var provenCount: Int {
        document.seats.values.filter { $0.status == .proven }.count +
        document.suppliedPhones.filter { $0.record.status == .proven }.count
    }

    func save() {
        guard document.isValid else { message = "Invalid participation record; not saved."; return }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            let url = directory.appendingPathComponent("participation.json")
            try JSONEncoder().encode(document).write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            message = "Participation saved privately. Assignments and live readiness are unchanged."
        } catch { message = "Participation could not be saved: \(error.localizedDescription)" }
    }
}
