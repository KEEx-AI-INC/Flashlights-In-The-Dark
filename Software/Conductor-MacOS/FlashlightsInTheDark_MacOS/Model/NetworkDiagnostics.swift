import Foundation

/// Categorises key networking events for post-rehearsal diagnostics.
public enum NetworkEventKind: String, Codable, Sendable {
    case deviceStateChanged
    case broadcasterStarted
    case broadcasterAnnounced
    case broadcasterDiscover
    case broadcasterInterfaceRefresh
    case broadcasterInterfaceUnchanged
    case broadcasterInterfaceFailed
    case broadcasterInterfaceMonitorUpdate
    case sendQueued
    case sendSucceeded
    case sendFailed
    case helloReceived
    case ackReceived
    case tapReceived
    case heartbeatLost
    case heartbeatRecovered
    case manualRefresh
    case manualExport
    case slotAssignmentAdjusted
    case slotAssignmentRequested
    case unknownSender
    case protocolMismatch
    case cueDroppedDuplicate
    case cueDroppedOutOfOrder
    case cueRouteSelected
}

/// A single network event captured during a rehearsal session.
public struct NetworkLogEvent: Codable, Sendable {
    public let timestamp: Date
    public let kind: NetworkEventKind
    public let slot: Int?
    public let ipAddress: String?
    public let message: String?
    public let route: String?
    public let cueId: String?
    public let interfaceName: String?

    public init(
        timestamp: Date = Date(),
        kind: NetworkEventKind,
        slot: Int? = nil,
        ipAddress: String? = nil,
        message: String? = nil,
        route: String? = nil,
        cueId: String? = nil,
        interfaceName: String? = nil
    ) {
        self.timestamp = timestamp
        self.kind = kind
        self.slot = slot
        self.ipAddress = ipAddress
        self.message = message
        self.route = route
        self.cueId = cueId
        self.interfaceName = interfaceName
    }
}

/// Aggregated snapshot of all recorded diagnostics.
public struct NetworkDiagnosticsSnapshot: Codable, Sendable {
    public struct SlotSummary: Codable, Sendable {
        public let slot: Int
        public let helloCount: Int
        public let ackCount: Int
        public let sendFailureCount: Int
        public let lastHello: Date?
        public let lastAck: Date?
    }

    public struct InterfaceSummary: Codable, Sendable {
        public let name: String
        public let sendSuccessCount: Int
        public let sendFailureCount: Int
    }

    public let generatedAt: Date
    public let events: [NetworkLogEvent]
    public let slotSummaries: [SlotSummary]
    public let interfaceSummaries: [InterfaceSummary]
    public let totalEvents: Int
    public let uniqueSlots: [Int]
    public let totalSendQueued: Int
    public let totalSendSucceeded: Int
    public let totalSendFailed: Int
    public let unknownSenderCount: Int
    public let cueDroppedDuplicateCount: Int
    public let cueDroppedOutOfOrderCount: Int
    public let protocolMismatchCount: Int
    public let packetsPerSecond: Double
}

/// Actor that captures networking diagnostics and can export the session.
public actor NetworkDiagnostics {
    private let maxEvents: Int
    private let recorder: PerformanceSessionRecorder
    private var cursor = 0
    public var persistenceError: String? { recorder.health.error }

    private var events: [NetworkLogEvent] = []
    private var helloCount: [Int: Int] = [:]
    private var ackCount: [Int: Int] = [:]
    private var sendFailureCount: [Int: Int] = [:]
    private var lastHello: [Int: Date] = [:]
    private var lastAck: [Int: Date] = [:]
    private var interfaceSendSuccess: [String: Int] = [:]
    private var interfaceSendFailure: [String: Int] = [:]

    public init(maxEvents: Int = 4000, journalDirectory: URL? = nil) {
        self.recorder = journalDirectory.map { PerformanceSessionRecorder(root: $0) } ?? .shared
        self.maxEvents = max(1, maxEvents)
    }

    public func record(
        _ kind: NetworkEventKind,
        slot: Int? = nil,
        ipAddress: String? = nil,
        message: String? = nil,
        route: String? = nil,
        cueId: String? = nil,
        interfaceName: String? = nil
    ) {
        var fields: [String: String] = [:]
        if let route, ["direct", "broadcast", "broadcast-sync", "unicast"].contains(route) { fields["route"] = route }
        if let cueId, UUID(uuidString: cueId) != nil { fields["cue"] = cueId }
        let issue = Self.issue(kind: kind, message: message)
        if let issue { fields["networkIssue"] = issue }
        recorder.record("network." + kind.rawValue, slot: slot, fields: fields)
        let event = NetworkLogEvent(
            timestamp: Date(),
            kind: kind,
            slot: slot,
            ipAddress: ipAddress.map { String($0.prefix(64)) },
            message: message.map { String($0.prefix(256)) },
            route: route.map { String($0.prefix(40)) },
            cueId: cueId.map { String($0.prefix(64)) },
            interfaceName: interfaceName.map { String($0.prefix(32)) }
        )

        if events.count >= maxEvents {
            events[cursor] = event
            cursor = (cursor + 1) % maxEvents
        } else { events.append(event) }

        if let slot, (1...DeviceAssignmentRegistry.capacity).contains(slot) {
            switch kind {
            case .helloReceived:
                helloCount[slot, default: 0] += 1
                lastHello[slot] = event.timestamp
            case .ackReceived:
                ackCount[slot, default: 0] += 1
                lastAck[slot] = event.timestamp
            case .sendFailed:
                sendFailureCount[slot, default: 0] += 1
            default:
                break
            }
        }

        if let interfaceName = event.interfaceName,
           interfaceSendSuccess[interfaceName] != nil || interfaceSendFailure[interfaceName] != nil ||
           interfaceSendSuccess.count + interfaceSendFailure.count < 64 {
            switch kind {
            case .sendSucceeded:
                interfaceSendSuccess[interfaceName, default: 0] += 1
            case .sendFailed:
                interfaceSendFailure[interfaceName, default: 0] += 1
            default:
                break
            }
        }
    }

    public func snapshot() -> NetworkDiagnosticsSnapshot {
        let ordered = cursor == 0 ? events : Array(events[cursor...] + events[..<cursor])
        let slots = Set(helloCount.keys)
            .union(ackCount.keys)
            .union(sendFailureCount.keys)
            .sorted()

        let summaries = slots.map { slot -> NetworkDiagnosticsSnapshot.SlotSummary in
            NetworkDiagnosticsSnapshot.SlotSummary(
                slot: slot,
                helloCount: helloCount[slot, default: 0],
                ackCount: ackCount[slot, default: 0],
                sendFailureCount: sendFailureCount[slot, default: 0],
                lastHello: lastHello[slot],
                lastAck: lastAck[slot]
            )
        }

        let interfaceNames = Set(interfaceSendSuccess.keys).union(interfaceSendFailure.keys).sorted()
        let interfaces = interfaceNames.map { name in
            NetworkDiagnosticsSnapshot.InterfaceSummary(
                name: name,
                sendSuccessCount: interfaceSendSuccess[name, default: 0],
                sendFailureCount: interfaceSendFailure[name, default: 0]
            )
        }

        let totalQueued = events.reduce(into: 0) { count, event in
            if event.kind == .sendQueued { count += 1 }
        }
        let totalSucceeded = events.reduce(into: 0) { count, event in
            if event.kind == .sendSucceeded { count += 1 }
        }
        let totalFailed = events.reduce(into: 0) { count, event in
            if event.kind == .sendFailed { count += 1 }
        }
        let unknownSenderCount = events.reduce(into: 0) { count, event in
            if event.kind == .unknownSender { count += 1 }
        }
        let duplicateDrops = events.reduce(into: 0) { count, event in
            if event.kind == .cueDroppedDuplicate { count += 1 }
        }
        let outOfOrderDrops = events.reduce(into: 0) { count, event in
            if event.kind == .cueDroppedOutOfOrder { count += 1 }
        }
        let protocolMismatches = events.reduce(into: 0) { count, event in
            if event.kind == .protocolMismatch { count += 1 }
        }

        let now = Date()
        let packetsThisSecond = events.reduce(into: 0) { count, event in
            if (event.kind == .sendSucceeded || event.kind == .sendFailed),
               now.timeIntervalSince(event.timestamp) <= 1 {
                count += 1
            }
        }

        return NetworkDiagnosticsSnapshot(
            generatedAt: now,
            events: ordered,
            slotSummaries: summaries,
            interfaceSummaries: interfaces,
            totalEvents: events.count,
            uniqueSlots: summaries.map(\.slot),
            totalSendQueued: totalQueued,
            totalSendSucceeded: totalSucceeded,
            totalSendFailed: totalFailed,
            unknownSenderCount: unknownSenderCount,
            cueDroppedDuplicateCount: duplicateDrops,
            cueDroppedOutOfOrderCount: outOfOrderDrops,
            protocolMismatchCount: protocolMismatches,
            packetsPerSecond: Double(packetsThisSecond)
        )
    }

    private static func issue(kind: NetworkEventKind, message: String?) -> String? {
        guard kind == .sendFailed || kind == .broadcasterInterfaceFailed || kind == .protocolMismatch else { return nil }
        let text = message?.lowercased() ?? ""
        if text.contains("no endpoint") { return "missing-endpoint" }
        if text.contains("socket") { return "socket-error" }
        if text.contains("session mismatch") { return "session-mismatch" }
        if kind == .protocolMismatch { return "protocol-mismatch" }
        return kind == .broadcasterInterfaceFailed ? "interface-failure" : "send-failure"
    }

    /// Both operator export controls deliver the protected receipts and time coverage.
    /// Free-form messages and network addresses are kept out of the exported recent view.
    public func export(to directory: URL? = nil) async throws -> URL {
        let recent = snapshot()
        let recorder = self.recorder
        let directory = directory ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FlashlightsLogs", isDirectory: true)
        return try await Task.detached(priority: .utility) {
            let fm = FileManager.default
            try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let folder = directory.appendingPathComponent("session-export-\(UUID().uuidString)")
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                recorder.export(to: folder) { message in
                    if let message {
                        continuation.resume(throwing: NSError(domain: "NetworkDiagnostics", code: 2,
                            userInfo: [NSLocalizedDescriptionKey: message]))
                    } else { continuation.resume() }
                }
            }
            let redacted = recent.events.map { row in
                NetworkLogEvent(timestamp: row.timestamp, kind: row.kind, slot: row.slot,
                                message: Self.issue(kind: row.kind, message: row.message),
                                route: row.route.flatMap { ["direct", "broadcast", "broadcast-sync", "unicast"].contains($0) ? $0 : nil },
                                cueId: row.cueId.flatMap { UUID(uuidString: $0)?.uuidString })
            }
            let interfaces = recent.interfaceSummaries.enumerated().map { index, value in
                NetworkDiagnosticsSnapshot.InterfaceSummary(name: "interface-\(index + 1)",
                    sendSuccessCount: value.sendSuccessCount, sendFailureCount: value.sendFailureCount)
            }
            let snapshot = NetworkDiagnosticsSnapshot(generatedAt: recent.generatedAt, events: redacted,
                slotSummaries: recent.slotSummaries, interfaceSummaries: interfaces, totalEvents: recent.totalEvents,
                uniqueSlots: recent.uniqueSlots, totalSendQueued: recent.totalSendQueued,
                totalSendSucceeded: recent.totalSendSucceeded, totalSendFailed: recent.totalSendFailed,
                unknownSenderCount: recent.unknownSenderCount, cueDroppedDuplicateCount: recent.cueDroppedDuplicateCount,
                cueDroppedOutOfOrderCount: recent.cueDroppedOutOfOrderCount, protocolMismatchCount: recent.protocolMismatchCount,
                packetsPerSecond: recent.packetsPerSecond)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.sortedKeys]
            try encoder.encode(snapshot).write(to: folder.appendingPathComponent("network-recent.json"), options: .atomic)
            return folder
        }.value
    }
}
