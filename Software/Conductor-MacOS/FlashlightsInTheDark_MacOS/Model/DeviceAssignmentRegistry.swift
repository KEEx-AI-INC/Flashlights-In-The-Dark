import Foundation

/// Technical routes belong to persistent installations, never singer names or seats.
/// Reservations survive disconnects. A replacement explicitly revokes the old device.
struct DeviceAssignmentRegistry: Codable {
    static let capacity = 75
    static func acknowledges(session: String, currentSession: String, slot: Int, reservedSlot: Int, token: String, expectedToken: String) -> Bool {
        !token.isEmpty && token == expectedToken && session == currentSession && slot == reservedSlot
    }
    var slots: [String: Int] = [:]
    var revoked: Set<String> = []
    mutating func reserve(_ device: String) -> Int? {
        guard !device.isEmpty, !revoked.contains(device) else { return nil }
        if let slot = slots[device] { return slot }
        guard let slot = (1...Self.capacity).first(where: { !slots.values.contains($0) }) else { return nil }
        slots[device] = slot
        return slot
    }
    mutating func transfer(to device: String, slot: Int) {
        guard !device.isEmpty, (1...Self.capacity).contains(slot) else { return }
        for old in slots.keys.filter({ slots[$0] == slot && $0 != device }) {
            slots.removeValue(forKey: old)
            revoked.insert(old)
        }
        revoked.remove(device)
        slots[device] = slot
    }
}

struct DiscoveredPhone: Identifiable, Sendable {
    var id: String { deviceID }
    let deviceID: String
    let ip: String
    let slot: Int
    let status: String
    let receivedAt: Date
    var singerName: String = ""
    var reportedDifferentSession = false
}

/// Direct, current-session observations for one persistent installation. Addresses
/// are volatile local routing data. Callers still verify the assignment token,
/// capability, seat, clock and command receipt separately.
struct EndpointPresence {
    enum Change: Equatable {
        case first, same, reappeared, migrated, conflict, outOfOrder
    }

    private struct Observation {
        let ip: String
        let at: Date
    }

    private static let freshness: TimeInterval = 6
    private var latest: Observation?
    private var other: Observation?
    private var resolvingConflict = false
    private(set) var admittedIP: String?

    func hasConflict(at now: Date) -> Bool {
        guard let other else { return false }
        // The other observation is always the older of the two. On a backwards
        // wall-clock adjustment keep the conflict until a new eligible observation.
        return now.timeIntervalSince(other.at) < Self.freshness
    }

    mutating func observe(ip: String, at now: Date) -> Change {
        guard !ip.isEmpty else { return .outOfOrder }
        if let latest, now < latest.at { return .outOfOrder }
        let previous = latest
        if latest?.ip != ip { other = latest }
        latest = Observation(ip: ip, at: now)
        if hasConflict(at: now) {
            resolvingConflict = true
            return .conflict
        }
        other = nil
        let wasConflicted = resolvingConflict
        resolvingConflict = false
        let incumbent = admittedIP
        admittedIP = ip
        guard let incumbent else { return .first }
        guard incumbent == ip else { return .migrated }
        if wasConflicted || previous.map({ now.timeIntervalSince($0.at) >= Self.freshness }) == true {
            return .reappeared
        }
        return .same
    }
}

/// Operator-confirmed musical ownership. Technical route reservations and
/// current phone proof remain independent. Persist in private local preferences.
struct FixedSeatOwnership: Codable {
    private struct Selection: Codable {
        var owner: String
        var slot: Int
        var displaced: [Int: String]
    }
    private struct SlotHint: Codable {
        let seat: String
        let device: String
    }
    private var selections: [String: Selection] = [:]
    private var slotHints: [Int: SlotHint] = [:]
    private enum CodingKeys: CodingKey { case selections, slotHints }

    init() {}

    private static func valid(slot: Int) -> Bool {
        (1...DeviceAssignmentRegistry.capacity).contains(slot)
    }
    private static func valid(device: String) -> Bool {
        !device.isEmpty && device.utf8.count <= 256
    }
    private static let validSeats = Set((1...5).flatMap { row in (1...15).map { "r\(row)c\($0)" } })

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let decisions = try values.decode([String: Selection].self, forKey: .selections)
        let hints = try values.decode([Int: SlotHint].self, forKey: .slotHints)
        guard decisions.count <= Self.validSeats.count, hints.count <= DeviceAssignmentRegistry.capacity,
              decisions.allSatisfy({ seat, pick in
                  Self.validSeats.contains(seat) && Self.valid(slot: pick.slot) && Self.valid(device: pick.owner) &&
                    pick.displaced.count <= DeviceAssignmentRegistry.capacity &&
                    pick.displaced.allSatisfy { Self.valid(slot: $0.key) && Self.valid(device: $0.value) && $0.value != pick.owner }
              }),
              hints.allSatisfy({ slot, hint in
                  Self.valid(slot: slot) && decisions[hint.seat]?.displaced[slot] == hint.device
              }) else {
            throw DecodingError.dataCorruptedError(forKey: .selections, in: values, debugDescription: "Invalid musical ownership record")
        }
        selections = decisions
        slotHints = hints
    }

    var hasChoices: Bool { !selections.isEmpty }

    /// Both the announced musical seat and the conductor's effective assignment
    /// must respect the explicit choice. A missing phone uses its saved slot hint.
    func excludes(slot: Int, device: String?, reported: String?, effective: String?) -> Bool {
        guard hasChoices else { return false }
        if let device {
            for seat in [reported,effective].compactMap({ $0 }) where !seat.isEmpty {
                if let owner = owner(for:seat), owner != device { return true }
                if isDisplaced(slot:slot, device:device, seat:seat) { return true }
            }
        }
        return isDisplaced(slot:slot, device:device, seat:reported)
    }

    func owner(for seat: String) -> String? { selections[seat]?.owner }

    func isDisplaced(slot: Int, device: String?, seat: String?) -> Bool {
        if let device, !device.isEmpty, let seat, !seat.isEmpty {
            return selections[seat]?.displaced.values.contains(device) == true
        }
        // With missing discovery data, use only the most recent deliberate
        // disposition of this technical slot. A known different field defeats it.
        guard let hint = slotHints[slot] else { return false }
        if let device, !device.isEmpty, device != hint.device { return false }
        if let seat, !seat.isEmpty, seat != hint.seat { return false }
        return true
    }

    mutating func choose(seat: String, device: String, slot: Int, otherSlots: [Int: String]) {
        guard Self.validSeats.contains(seat), Self.valid(device: device), Self.valid(slot: slot) else { return }
        var displaced = selections[seat]?.displaced ?? [:]
        if let previous = selections[seat], previous.owner != device {
            displaced[previous.slot] = previous.owner
            slotHints[previous.slot] = SlotHint(seat: seat, device: previous.owner)
        }
        for (otherSlot, otherDevice) in otherSlots where Self.valid(slot: otherSlot) &&
                Self.valid(device: otherDevice) && otherDevice != device {
            displaced[otherSlot] = otherDevice
            slotHints[otherSlot] = SlotHint(seat: seat, device: otherDevice)
        }
        displaced = displaced.filter { $0.value != device }
        slotHints = slotHints.filter { $0.value.seat != seat || $0.value.device != device }
        // A different historical musical seat can still remember this owner or
        // its displaced identities. The slot fallback represents the latest choice.
        slotHints.removeValue(forKey: slot)
        selections[seat] = Selection(owner: device, slot: slot, displaced: displaced)
    }
}
