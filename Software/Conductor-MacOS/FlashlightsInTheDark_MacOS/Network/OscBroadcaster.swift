//
//  OscBroadcaster.swift
//  FlashlightsInTheDark
//

import Foundation
import NIOCore
#if os(Linux) || os(Android)
import Glibc
#else
import Darwin
#endif
import NIOPosix
import OSCKit
import SystemConfiguration
#if canImport(Network)
import Network
#endif

struct SlotInfo: Codable {
    let ip: String
    let udid: String
    let name: String
}

public struct CueSendMetricsSnapshot: Sendable {
    public struct InterfaceHealth: Sendable {
        public let interfaceName: String
        public let successCount: Int
        public let failureCount: Int
    }

    public let totalPacketsSent: Int
    public let totalPacketsFailed: Int
    public let packetsPerSecond: Double
    public let packetsPerCue: [String: Int]
    public let interfaceHealth: [InterfaceHealth]
}

public struct ConcertHelloSnapshot: Sendable {
    public let showSessionId: String
    public let protocolVersion: Int32
    public let expectedDeviceCount: Int
    public let isArmed: Bool
}

public struct ClientSyncReply: Sendable {
    public let slot: Int
    public let requestId: String
    public let conductorSentAtMs: Int64
    public let clientReceivedAtMs: Int64
    public let clientSentAtMs: Int64
    public let deviceId: String?
}

private struct BroadcastTarget: Sendable {
    let interfaceName: String
    let address: SocketAddress
    let ipAddress: String
}

private struct InterfaceCounters: Sendable {
    var success: Int = 0
    var failure: Int = 0
}

private struct ClientHello {
    let slot: Int
    let deviceId: String?
    let protocolVersion: Int?
    let showSessionId: String?
    let readiness: ClientReadiness?
}

#if canImport(Network)
final class InterfaceChangeMonitor {
    private let monitor: NWPathMonitor
    private let queue: DispatchQueue

    init(onChange: @escaping (NWPath) -> Void) {
        self.monitor = NWPathMonitor()
        self.queue = DispatchQueue(label: "ai.keex.flashlights.osc.interface-monitor")
        monitor.pathUpdateHandler = onChange
        monitor.start(queue: queue)
    }

    func cancel() {
        monitor.cancel()
    }
}
extension InterfaceChangeMonitor: @unchecked Sendable {}
#endif

public actor OscBroadcaster {
    let slotInfos: [Int: SlotInfo]

    private(set) var channel: Channel
    let port: Int
    private var broadcastTargets: [BroadcastTarget]
    private let eventLoopGroup: MultiThreadedEventLoopGroup
    private let ownsEventLoopGroup: Bool
    fileprivate let diagnostics: NetworkDiagnostics?

    private var helloHandler: ((Int, String, String?) -> Void)?
    private var ackHandler: ((ClientCueAck) -> Void)?
    private var readinessHandler: ((ClientReadiness) -> Void)?
    private var outputStatusHandler: ((PhoneOutputStatus) -> Void)?
    private var tapHandler: (() -> Void)?
    private var syncReplyHandler: ((ClientSyncReply, String, Double, Double?) -> Void)?

    private var clockTask: Task<Void, Never>?
    private var clockRequests: [String: Int64] = [:]
    private var clockFilters: [Int: ClockOffsetFilter] = [:]

    func startClockProbes() {
        clockTask?.cancel()
        clockRequests.removeAll()
        clockFilters.removeAll()
        clockTask = Task { [weak self] in
            while !Task.isCancelled {
                for gap: UInt64 in [180_000_000, 180_000_000, 640_000_000] {
                    guard !Task.isCancelled else { return }
                    await self?.sendClockProbe()
                    do { try await Task.sleep(nanoseconds: gap) } catch { return }
                }
            }
        }
    }

    func stopClockProbes() {
        clockTask?.cancel(); clockTask = nil
        clockRequests.removeAll(); clockFilters.removeAll()
    }

    func sendClockProbe() async {
        let slots = dynamicIPs.keys.sorted()
        // Each phone gets a separately timestamped probe so fleet send time is
        // not counted as that phone's round trip.
        for slot in slots {
            guard !Task.isCancelled else { return }
            let now = Int64((Date().timeIntervalSince1970 * 1000).rounded())
            clockRequests = clockRequests.filter { now - $0.value < 5_000 }
            let id = UUID().uuidString
            clockRequests[id] = now
            let message = OSCMessage(OSCAddressPattern(OscAddress.sync.rawValue), values: ["request", id, now])
            try? await sendUnicast(message, toSlot: slot)
        }
    }

    private var dynamicIPs: [Int: String] = [:]
    private var dynamicDeviceIds: [Int: String] = [:]

    private var showSessionId: String = UUID().uuidString
    private var protocolVersion: Int32 = ConcertProtocol.version
    private var expectedDeviceCount: Int = ConcertProtocol.expectedDeviceCount
    private var nextSequence: Int64 = 1
    private var isArmed: Bool = false
    private var panicLatched = false
    private var showHash = ""
    private var benchDeviceIds: [Int: String]?
    private var sentCues: [String: CueIdentity] = [:]

    private let defaultCueSendAttempts: Int = 3
    private let resendIntervalNs: UInt64 = 30_000_000

    private var packetTimestamps: [Date] = []
    private var packetsPerCue: [String: Int] = [:]
    private var totalPacketsSent: Int = 0
    private var totalPacketsFailed: Int = 0
    private var interfaceCounters: [String: InterfaceCounters] = [:]
    private var performanceInterface = ""

    fileprivate func reportSocketIssue(channelID: ObjectIdentifier, message: String) async {
        // A normal rebind closes the replaced socket. Only the current socket
        // can represent an active transport failure.
        guard ObjectIdentifier(channel) == channelID else { return }
        await diagnostics?.record(.broadcasterInterfaceFailed, message: message)
    }

    public nonisolated static var availablePerformanceInterfaces: [String] {
        Array(Set(gatherBroadcastTargets(port: 9000).map(\.interfaceName))).filter { $0 != "global" }.sorted()
    }

    /// Pins outbound IPv4 traffic to the operator-selected interface. Never
    /// silently switches to another network if that interface disappears.
    public func selectPerformanceInterface(_ name: String) async throws {
        guard !isArmed else { throw NSError(domain: "FlashlightsNetwork", code: 1,
            userInfo: [NSLocalizedDescriptionKey: "Disarm before changing networks."]) }
        let index = name.isEmpty ? 0 : if_nametoindex(name)
        guard name.isEmpty || (index > 0 && Self.availablePerformanceInterfaces.contains(name)) else {
            throw NSError(domain: "FlashlightsNetwork", code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Selected interface is unavailable. Reconnect it or explicitly select another network."])
        }
        let candidate = try await Self.makeChannel(on: port, group: eventLoopGroup)
        do {
            try await candidate.setOption(ChannelOptions.socket(IPPROTO_IP, IP_BOUND_IF), value: Int32(index)).get()
            try await candidate.pipeline.addHandler(HelloDatagramHandler(owner: self))
        } catch {
            try? await candidate.close()
            throw error
        }
        let previous = channel
        channel = candidate
        performanceInterface = name
        UserDefaults.standard.set(name, forKey: "performanceNetworkInterface")
        broadcastTargets = Self.gatherBroadcastTargets(port: port).filter { name.isEmpty || $0.interfaceName == name }
        try? await previous.close()
        await diagnostics?.record(.broadcasterInterfaceRefresh, message: "Performance network: \(name.isEmpty ? "automatic" : name)")
    }

#if canImport(Network)
    private var interfaceMonitor: InterfaceChangeMonitor?
    private var lastPathSignature: String?
#endif

    public init(
        port: Int = 9000,
        routingFile: URL = Bundle.main.url(forResource: "flash_ip+udid_map", withExtension: "json")!,
        diagnostics: NetworkDiagnostics? = nil,
        eventLoopGroup: MultiThreadedEventLoopGroup? = nil
    ) async throws {
        let resolvedGroup: MultiThreadedEventLoopGroup
        if let eventLoopGroup {
            resolvedGroup = eventLoopGroup
            self.ownsEventLoopGroup = false
        } else {
            resolvedGroup = MultiThreadedEventLoopGroup(numberOfThreads: 1)
            self.ownsEventLoopGroup = true
        }

        self.port = port
        self.eventLoopGroup = resolvedGroup
        self.diagnostics = diagnostics

        if
            let data = try? Data(contentsOf: routingFile),
            let dict = try? JSONDecoder().decode([String: SlotInfo].self, from: data)
        {
            self.slotInfos = Dictionary(uniqueKeysWithValues: dict.compactMap { key, info in
                guard let slot = Int(key) else { return nil }
                return (slot, info)
            })
        } else {
            self.slotInfos = [:]
        }

        let boundChannel = try await OscBroadcaster.makeChannel(on: port, group: resolvedGroup)
        self.channel = boundChannel
        self.broadcastTargets = OscBroadcaster.gatherBroadcastTargets(port: port)

        let savedInterface = UserDefaults.standard.string(forKey: "performanceNetworkInterface") ?? ""
        if !savedInterface.isEmpty {
            let index = if_nametoindex(savedInterface)
            if index > 0 {
                try await boundChannel.setOption(ChannelOptions.socket(IPPROTO_IP, IP_BOUND_IF), value: Int32(index)).get()
            }
            self.performanceInterface = savedInterface
            self.broadcastTargets = self.broadcastTargets.filter { $0.interfaceName == savedInterface }
        }

        try await self.channel.pipeline.addHandler(HelloDatagramHandler(owner: self))

        await diagnostics?.record(
            .broadcasterStarted,
            message: "Bound UDP broadcaster on 0.0.0.0:\(port)"
        )
        await diagnostics?.record(
            .broadcasterInterfaceRefresh,
            message: "Initial broadcast targets: \(describeBroadcastTargets(self.broadcastTargets))"
        )

#if canImport(Network)
        self.interfaceMonitor = InterfaceChangeMonitor { [weak actor = self] path in
            Task {
                await actor?.handleNetworkPathUpdate(path)
            }
        }
#endif
    }

    // MARK: - Concert state

    public func configureConcert(
        showSessionId: String,
        protocolVersion: Int32 = ConcertProtocol.version,
        expectedDeviceCount: Int = ConcertProtocol.expectedDeviceCount,
        showHash: String = "",
        benchDeviceIds: [Int: String]? = nil
    ) {
        if self.showSessionId != showSessionId {
            panicLatched = false
            isArmed = false
            dynamicIPs.removeAll()
            dynamicDeviceIds.removeAll()
            sentCues.removeAll()
        }
        self.showSessionId = showSessionId
        self.showHash = showHash
        self.benchDeviceIds = benchDeviceIds
        self.protocolVersion = protocolVersion
        self.expectedDeviceCount = expectedDeviceCount
        self.nextSequence = 1
        self.packetsPerCue.removeAll()
        self.packetTimestamps.removeAll()
        self.totalPacketsSent = 0
        self.totalPacketsFailed = 0
    }

    public func setArmed(_ armed: Bool) {
        let validRoster = benchDeviceIds.map { BenchRoster(deviceIdsBySlot: $0) != nil } ?? true
        isArmed = armed && !panicLatched && validRoster
    }

    public func concertSnapshot() -> ConcertHelloSnapshot {
        ConcertHelloSnapshot(
            showSessionId: showSessionId,
            protocolVersion: protocolVersion,
            expectedDeviceCount: expectedDeviceCount,
            isArmed: isArmed
        )
    }

    public func metricsSnapshot() -> CueSendMetricsSnapshot {
        let now = Date()
        packetTimestamps.removeAll { now.timeIntervalSince($0) > 1 }
        let pps = Double(packetTimestamps.count)

        let interfaceHealth = interfaceCounters
            .map { name, counters in
                CueSendMetricsSnapshot.InterfaceHealth(
                    interfaceName: name,
                    successCount: counters.success,
                    failureCount: counters.failure
                )
            }
            .sorted { $0.interfaceName < $1.interfaceName }

        return CueSendMetricsSnapshot(
            totalPacketsSent: totalPacketsSent,
            totalPacketsFailed: totalPacketsFailed,
            packetsPerSecond: pps,
            packetsPerCue: packetsPerCue,
            interfaceHealth: interfaceHealth
        )
    }

    // MARK: - Lifecycle

    public func start() async throws {
        await diagnostics?.record(.broadcasterAnnounced, message: "Starting network stack")
        try await broadcastConductorHello()
        await diagnostics?.record(.broadcasterDiscover, message: "Initial discover sweep")
        try await discoverKnownDevices()
    }

    public func refreshNetworkInterfaces(reason: String = "manual request") async {
        await refreshBindings(reason: reason)
    }

    // MARK: - Public sending API

    /// Explicit broadcast path for discovery and panic-only traffic.
    public func send(_ osc: OSCMessage) async throws {
        try await sendBroadcast(osc, cueId: nil, routeLabel: "broadcast")
    }

    public func sendUnicast(_ osc: OSCMessage, toSlot slot: Int) async throws {
        guard let ip = resolveIP(forSlot: slot) else {
            throw NSError(
                domain: "OscBroadcaster",
                code: 404,
                userInfo: [NSLocalizedDescriptionKey: "No known endpoint for slot \(slot)"]
            )
        }
        try await sendUnicast(osc, toIP: ip, slot: slot, cueId: nil, routeLabel: "unicast")
    }

    public func sendUnicast(_ osc: OSCMessage, toIP ip: String) async throws {
        try await sendUnicast(osc, toIP: ip, slot: nil, cueId: nil, routeLabel: "direct")
    }

    /// Authoritative routing path for sloted cues: unicast only.
    public func send(_ osc: OSCMessage, toSlot slot: Int) async throws {
        try await sendUnicast(osc, toSlot: slot)
    }

    public func sendCue(
        address: OscAddress,
        slot: Int32,
        payload: [any OSCValue],
        allowWhenDisarmed: Bool = false,
        maxAttempts: Int? = nil,
        identity: CueIdentity? = nil
    ) async throws {
        let safetyCommand = address == .audioStop || address == .flashOff
        if !safetyCommand, let benchDeviceIds {
            guard let roster = BenchRoster(deviceIdsBySlot: benchDeviceIds),
                  address == .prepare || address == .eventTrigger,
                  roster.contains(slot: Int(slot), deviceId: dynamicDeviceIds[Int(slot)]) else {
                throw NSError(domain: "OscBroadcaster", code: 403,
                    userInfo: [NSLocalizedDescriptionKey: "Not an explicitly selected bench phone"])
            }
        }
        let preparing = address == .prepare && !panicLatched
        guard (isArmed && !panicLatched) || safetyCommand || preparing else {
            throw NSError(
                domain: "OscBroadcaster",
                code: 403,
                userInfo: [NSLocalizedDescriptionKey: "Concert mode is not armed"]
            )
        }

        let attempts = max(1, maxAttempts ?? defaultCueSendAttempts)

        let meta = identity ?? reserveCueIdentity(slot: Int(slot))
        guard meta.slot == Int(slot), meta.sessionId == showSessionId else { throw CancellationError() }
        sentCues[meta.cueId] = meta
        if sentCues.count > 8192 {
            let cutoff = Int64(Date().timeIntervalSince1970 * 1000) - 180_000
            sentCues = sentCues.filter { $0.value.sentAtMs >= cutoff }
        }
        var values: [any OSCValue] = [
            slot,
            protocolVersion,
            showSessionId,
            meta.sequence,
            meta.cueId,
            Int64(meta.sentAtMs)
        ]
        values.append(contentsOf: payload)

        let message = OSCMessage(OSCAddressPattern(address.rawValue), values: values)
        let slotNumber = Int(slot)

        await diagnostics?.record(
            .cueRouteSelected,
            slot: slotNumber,
            message: "Cue \(address.rawValue) via unicast",
            route: "unicast",
            cueId: meta.cueId
        )

        guard let ip = resolveIP(forSlot: slotNumber) else {
            await diagnostics?.record(
                .sendFailed,
                slot: slotNumber,
                message: "No endpoint known for slot \(slotNumber)",
                cueId: meta.cueId
            )
            throw NSError(
                domain: "OscBroadcaster",
                code: 404,
                userInfo: [NSLocalizedDescriptionKey: "No known endpoint for slot \(slotNumber)"]
            )
        }

        for attempt in 1...attempts {
            try Task.checkCancellation()
            guard meta.sessionId == showSessionId,
                  safetyCommand || (!panicLatched && (isArmed || preparing)) else { throw CancellationError() }
            if !safetyCommand, let benchDeviceIds {
                guard benchDeviceIds[Int(slot)] == dynamicDeviceIds[Int(slot)],
                      benchDeviceIds[Int(slot)] != nil else { throw CancellationError() }
            }
            do {
                try await sendUnicast(
                    message,
                    toIP: ip,
                    slot: slotNumber,
                    cueId: meta.cueId,
                    routeLabel: "unicast"
                )
            } catch {
                if attempt == attempts {
                    throw error
                }
            }
            if attempt < attempts {
                try await Task.sleep(nanoseconds: resendIntervalNs)
            }
        }
    }

    public func broadcastSync(requestId: String, timestampMs: Int64) async throws {
        let message = OSCMessage(
            OSCAddressPattern(OscAddress.sync.rawValue),
            values: ["request", requestId, timestampMs]
        )
        // Once discovered, probe phones directly: some rehearsal access points
        // buffer broadcast traffic even while unicast discovery replies work.
        let slots = dynamicIPs.keys.sorted()
        if slots.isEmpty {
            try await sendBroadcast(message, cueId: nil, routeLabel: "broadcast-sync")
        } else {
            for slot in slots {
                do { try await sendUnicast(message, toSlot: slot) }
                catch {
                    await diagnostics?.record(.sendFailed, slot: slot,
                        message: "Clock probe failed: \(error.localizedDescription)")
                }
            }
        }
    }

    public func sendSyncCalibration(
        toSlot slot: Int,
        requestId: String,
        offsetMs: Int64,
        rttMs: Int64,
        conductorNowMs: Int64
    ) async throws {
        let message = OSCMessage(
            OSCAddressPattern(OscAddress.sync.rawValue),
            values: ["calibration", requestId, offsetMs, rttMs, conductorNowMs]
        )
        try await sendUnicast(message, toSlot: slot)
    }

    public func broadcastConductorHello() async throws {
        let message = OSCMessage(
            OSCAddressPattern("/hello"),
            values: [
                "conductor",
                protocolVersion,
                showSessionId,
                Int32(expectedDeviceCount),
                Int64(Date().timeIntervalSince1970 * 1000),
                RehearsalProtocol.capability,
                showHash,
                Int32(RehearsalProtocol.epoch)
            ]
        )
        try await sendBroadcast(message, cueId: nil, routeLabel: "broadcast")
        await diagnostics?.record(
            .broadcasterAnnounced,
            message: "Broadcast conductor /hello"
        )
    }

    public func broadcastPanicAllStop() async throws {
        isArmed = false
        panicLatched = true
        let stoppedSession = showSessionId
        let meta = nextCueMeta()
        let message = OSCMessage(
            OSCAddressPattern(OscAddress.panicAllStop.rawValue),
            values: [
                Int32(0),
                protocolVersion,
                showSessionId,
                Int64(meta.seq),
                meta.cueId,
                Int64(meta.sentAtMs)
            ]
        )

        await diagnostics?.record(
            .cueRouteSelected,
            message: "Panic all-stop via broadcast",
            route: "broadcast",
            cueId: meta.cueId
        )

        // A lost broadcast must not leave one phone playing. Preserve identity
        // across all routes and retries; fresh-session recovery cancels this wave.
        var delivered = false
        for pass in 0..<3 {
            guard showSessionId == stoppedSession else { return }
            do {
                try await sendBroadcast(message, cueId: meta.cueId, routeLabel: "panic-broadcast")
                delivered = true
            } catch { }
            for (slot, ip) in dynamicIPs.sorted(by: { $0.key < $1.key }) {
                guard showSessionId == stoppedSession else { return }
                do {
                    try await sendUnicast(message, toIP: ip, slot: slot, cueId: meta.cueId, routeLabel: "panic-unicast")
                    delivered = true
                } catch { }
            }
            if pass < 2 { try await Task.sleep(nanoseconds: 50_000_000) }
        }
        if !delivered { throw NSError(domain: "OscBroadcaster", code: 503, userInfo: [NSLocalizedDescriptionKey: "No panic packet could be sent"]) }
    }

    public func discoverKnownDevices() async throws {
        let discover = OSCMessage(
            OSCAddressPattern("/discover"),
            values: [Int32(0)]
        )

        try await sendBroadcast(discover, cueId: nil, routeLabel: "broadcast")

        var targets = Set<String>()
        for (_, info) in slotInfos where !info.ip.isEmpty {
            targets.insert(info.ip)
        }
        for (_, ip) in dynamicIPs where !ip.isEmpty {
            targets.insert(ip)
        }

        for ip in targets {
            do {
                try await sendUnicast(discover, toIP: ip, slot: nil, cueId: nil, routeLabel: "direct")
            } catch {
                await diagnostics?.record(
                    .sendFailed,
                    ipAddress: ip,
                    message: "/discover unicast failed: \(error.localizedDescription)"
                )
            }
        }
    }

    public func requestHello(forSlot slot: Int) async {
        let discover = OSCMessage(
            OSCAddressPattern("/discover"),
            values: [Int32(slot)]
        )

        await diagnostics?.record(
            .slotAssignmentRequested,
            slot: slot,
            message: "Requested /hello refresh"
        )

        if let ip = resolveIP(forSlot: slot) {
            do {
                try await sendUnicast(discover, toIP: ip, slot: slot, cueId: nil, routeLabel: "unicast")
                return
            } catch {
                await diagnostics?.record(
                    .sendFailed,
                    slot: slot,
                    ipAddress: ip,
                    message: "/discover unicast failed: \(error.localizedDescription)"
                )
            }
        }

        do {
            try await sendBroadcast(discover, cueId: nil, routeLabel: "broadcast")
        } catch {
            await diagnostics?.record(
                .sendFailed,
                slot: slot,
                message: "/discover broadcast failed: \(error.localizedDescription)"
            )
        }
    }

    // MARK: - Handlers

    public func registerHelloHandler(_ handler: @escaping (Int, String, String?) -> Void) {
        helloHandler = handler
    }

    public func registerAckHandler(_ handler: @escaping (ClientCueAck) -> Void) {
        ackHandler = handler
    }

    public func registerReadinessHandler(_ handler: @escaping (ClientReadiness) -> Void) {
        readinessHandler = handler
    }

    func registerOutputStatusHandler(_ handler: @escaping (PhoneOutputStatus) -> Void) {
        outputStatusHandler = handler
    }

    func sendBeatTransport(slot: Int, deviceId: String, payload: String) async throws -> CueIdentity {
        guard !isArmed, !panicLatched, dynamicDeviceIds[slot] == deviceId,
              let ip = dynamicIPs[slot], payload.utf8.count < 8000 else { throw CancellationError() }
        let identity = reserveCueIdentity(slot: slot)
        sentCues[identity.cueId] = identity
        let message = OSCMessage(OSCAddressPattern("/rehearsal/transport"), values: [
            Int32(slot), protocolVersion, showSessionId, identity.sequence, identity.cueId,
            identity.sentAtMs, "beat-rehearsal-1", payload
        ])
        try await sendUnicast(message, toIP: ip, slot: slot, cueId: identity.cueId, routeLabel: "beat-rehearsal")
        return identity
    }

    func sendDiagnostic(slot: Int, deviceId: String, action: String, file: String = "") async throws -> CueIdentity {
        guard !isArmed, !panicLatched, dynamicDeviceIds[slot] == deviceId,
              let ip = dynamicIPs[slot], ["enter", "primer", "light"].contains(action) else { throw CancellationError() }
        let identity = reserveCueIdentity(slot: slot)
        sentCues[identity.cueId] = identity
        let message = OSCMessage(OSCAddressPattern("/test/control"), values: [
            Int32(slot), protocolVersion, showSessionId, identity.sequence, identity.cueId,
            identity.sentAtMs, "test-output-1", action, file
        ])
        try await sendUnicast(message, toIP: ip, slot: slot, cueId: identity.cueId, routeLabel: "isolated-test")
        return identity
    }

    fileprivate func receiveOutputStatus(_ bytes: [UInt8], ip: String) -> Bool {
        guard let (address, values) = parseAddressAndValues(bytes), address == "/output/status" else { return false }
        guard values.count == 10, let slot = values[0] as? Int,
              let device = values[1] as? String, let session = values[2] as? String,
              let version = values[3] as? Int, version == 1,
              let sequence = values[4] as? Int, sequence >= 0,
              let level = values[5] as? Double, level.isFinite, (0...1).contains(level),
              let status = values[6] as? String, ["unknown", "accepted", "failed"].contains(status),
              let audio = values[7] as? Int, [0, 1].contains(audio),
              let stopped = values[8] as? Int, [0, 1].contains(stopped),
              let epoch = values[9] as? Int, epoch == RehearsalProtocol.epoch,
              session == showSessionId, dynamicIPs[slot] == ip, dynamicDeviceIds[slot] == device else { return true }
        outputStatusHandler?(PhoneOutputStatus(slot: slot, deviceId: device, sessionId: session,
            sequence: sequence, torchLevel: level, torchStatus: status, audioActive: audio == 1,
            stopped: stopped == 1, receivedAt: Date()))
        return true
    }

    public func reserveCueIdentity(slot: Int) -> CueIdentity {
        let meta = nextCueMeta()
        return CueIdentity(slot: slot, cueId: meta.cueId, sequence: meta.seq, sessionId: showSessionId, sentAtMs: meta.sentAtMs)
    }

    public func registerTapHandler(_ handler: @escaping () -> Void) {
        tapHandler = handler
    }

    public func registerSyncReplyHandler(_ handler: @escaping (ClientSyncReply, String, Double, Double?) -> Void) {
        syncReplyHandler = handler
    }

    // MARK: - Private send internals

    private func resolveIP(forSlot slot: Int) -> String? {
        if let dynamic = dynamicIPs[slot], !dynamic.isEmpty {
            return dynamic
        }
        if let mapped = slotInfos[slot]?.ip, !mapped.isEmpty {
            return mapped
        }
        return nil
    }

    private func nextCueMeta() -> (cueId: String, seq: Int64, sentAtMs: Int64) {
        let seq = nextSequence
        nextSequence += 1
        let cueId = UUID().uuidString
        let sentAtMs = Int64(Date().timeIntervalSince1970 * 1000)
        return (cueId, seq, sentAtMs)
    }

    private func recordPacketSuccess(cueId: String?, interfaceName: String?) {
        totalPacketsSent += 1
        packetTimestamps.append(Date())
        packetTimestamps.removeAll { Date().timeIntervalSince($0) > 1 }

        if let cueId {
            packetsPerCue[cueId, default: 0] += 1
        }
        if let interfaceName {
            var counters = interfaceCounters[interfaceName, default: InterfaceCounters()]
            counters.success += 1
            interfaceCounters[interfaceName] = counters
        }
    }

    private func recordPacketFailure(interfaceName: String?) {
        totalPacketsFailed += 1
        if let interfaceName {
            var counters = interfaceCounters[interfaceName, default: InterfaceCounters()]
            counters.failure += 1
            interfaceCounters[interfaceName] = counters
        }
    }

    private func sendBroadcast(
        _ osc: OSCMessage,
        cueId: String?,
        routeLabel: String
    ) async throws {
        let data = try osc.rawData()
        var atLeastOneSuccess = false
        var lastError: Error?

        guard !broadcastTargets.isEmpty else {
            throw NSError(domain: "FlashlightsNetwork", code: 3,
                userInfo: [NSLocalizedDescriptionKey: "No broadcast route on the selected performance network."])
        }

        await diagnostics?.record(
            .sendQueued,
            message: "Broadcast \(osc.addressPattern.stringValue) -> \(broadcastTargets.count) interfaces",
            route: routeLabel,
            cueId: cueId
        )

        for target in broadcastTargets {
            var buffer = channel.allocator.buffer(capacity: data.count)
            buffer.writeBytes(data)
            let envelope = AddressedEnvelope(remoteAddress: target.address, data: buffer)

            do {
                try await channel.writeAndFlush(envelope)
                atLeastOneSuccess = true
                recordPacketSuccess(cueId: cueId, interfaceName: target.interfaceName)
                await diagnostics?.record(
                    .sendSucceeded,
                    ipAddress: target.ipAddress,
                    message: "Broadcast \(osc.addressPattern.stringValue) delivered",
                    route: routeLabel,
                    cueId: cueId,
                    interfaceName: target.interfaceName
                )
            } catch {
                lastError = error
                recordPacketFailure(interfaceName: target.interfaceName)
                await diagnostics?.record(
                    .sendFailed,
                    ipAddress: target.ipAddress,
                    message: "Broadcast \(osc.addressPattern.stringValue) failed: \(String(reflecting: error))",
                    route: routeLabel,
                    cueId: cueId,
                    interfaceName: target.interfaceName
                )
                // Continue best-effort: one interface failure must not abort others.
                continue
            }
        }

        if !atLeastOneSuccess, let lastError {
            throw lastError
        }
    }

    private func sendUnicast(
        _ osc: OSCMessage,
        toIP ip: String,
        slot: Int?,
        cueId: String?,
        routeLabel: String
    ) async throws {
        let data = try osc.rawData()
        var buffer = channel.allocator.buffer(capacity: data.count)
        buffer.writeBytes(data)

        let target = try SocketAddress(ipAddress: ip, port: port)
        let envelope = AddressedEnvelope(remoteAddress: target, data: buffer)

        await diagnostics?.record(
            .sendQueued,
            slot: slot,
            ipAddress: ip,
            message: "Unicast \(osc.addressPattern.stringValue)",
            route: routeLabel,
            cueId: cueId
        )

        do {
            try await channel.writeAndFlush(envelope)
            recordPacketSuccess(cueId: cueId, interfaceName: nil)
            await diagnostics?.record(
                .sendSucceeded,
                slot: slot,
                ipAddress: ip,
                message: "Unicast \(osc.addressPattern.stringValue) delivered",
                route: routeLabel,
                cueId: cueId
            )
        } catch {
            recordPacketFailure(interfaceName: nil)
            await diagnostics?.record(
                .sendFailed,
                slot: slot,
                ipAddress: ip,
                message: "Unicast \(osc.addressPattern.stringValue) failed: \(error.localizedDescription)",
                route: routeLabel,
                cueId: cueId
            )
            throw error
        }
    }

    // MARK: - Rebinding

    private static func makeChannel(on port: Int, group: MultiThreadedEventLoopGroup) async throws -> Channel {
        try await DatagramBootstrap(group: group)
            .channelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .channelOption(ChannelOptions.socket(SOL_SOCKET, SO_REUSEPORT), value: 1)
            .channelOption(ChannelOptions.socketOption(.so_broadcast), value: 1)
            .bind(host: "0.0.0.0", port: port)
            .get()
    }

    private func refreshBindings(reason: String) async {
        var candidate: Channel?
        do {
            await diagnostics?.record(
                .broadcasterInterfaceRefresh,
                message: "Refreshing UDP socket (\(reason))"
            )

            candidate = try await OscBroadcaster.makeChannel(on: port, group: eventLoopGroup)
            guard let newChannel = candidate else { return }
            if !performanceInterface.isEmpty {
                let index = if_nametoindex(performanceInterface)
                guard index > 0 else { throw NSError(domain: "FlashlightsNetwork", code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "Selected performance interface disconnected."]) }
                try await newChannel.setOption(ChannelOptions.socket(IPPROTO_IP, IP_BOUND_IF), value: Int32(index)).get()
            }
            try await newChannel.pipeline.addHandler(HelloDatagramHandler(owner: self))

            let oldChannel = channel
            channel = newChannel
            let previous = broadcastTargets
            broadcastTargets = OscBroadcaster.gatherBroadcastTargets(port: port)
                .filter { performanceInterface.isEmpty || $0.interfaceName == performanceInterface }

            do {
                try await oldChannel.close()
            } catch {
                await diagnostics?.record(
                    .broadcasterInterfaceFailed,
                    message: "Failed to close old channel during refresh: \(error.localizedDescription)"
                )
            }

            let oldDescription = describeBroadcastTargets(previous)
            let newDescription = describeBroadcastTargets(broadcastTargets)

            if oldDescription == newDescription {
                await diagnostics?.record(
                    .broadcasterInterfaceUnchanged,
                    message: "Broadcast targets unchanged: \(newDescription)"
                )
            } else {
                await diagnostics?.record(
                    .broadcasterInterfaceRefresh,
                    message: "Broadcast targets updated: \(oldDescription) -> \(newDescription)"
                )
            }

            do {
                try await broadcastConductorHello()
            } catch {
                await diagnostics?.record(
                    .sendFailed,
                    message: "Conductor hello after refresh failed: \(error.localizedDescription)"
                )
            }
        } catch {
            if let candidate {
                Task { try? await candidate.close() }
            }
            await diagnostics?.record(
                .broadcasterInterfaceFailed,
                message: "Refresh failed (\(reason)): \(error.localizedDescription)"
            )
        }
    }

    private func describeBroadcastTargets(_ targets: [BroadcastTarget]) -> String {
        guard !targets.isEmpty else { return "none" }
        return targets.map { "\($0.interfaceName):\($0.ipAddress)" }.joined(separator: ", ")
    }

#if canImport(Network)
    private func handleNetworkPathUpdate(_ path: NWPath) async {
        let interfaceSummary = path.availableInterfaces
            .map { describe(interface: $0) }
            .sorted()
            .joined(separator: ", ")
        let statusDescription = describe(pathStatus: path.status)
        let signature = "\(statusDescription)|\(interfaceSummary)"

        if lastPathSignature == signature {
            return
        }
        lastPathSignature = signature

        await diagnostics?.record(
            .broadcasterInterfaceMonitorUpdate,
            message: "network path \(statusDescription) [\(interfaceSummary)]"
        )
        await refreshBindings(reason: "network path \(statusDescription)")
    }

    private func describe(pathStatus: NWPath.Status) -> String {
        switch pathStatus {
        case .satisfied: return "satisfied"
        case .unsatisfied: return "unsatisfied"
        case .requiresConnection: return "requiresConnection"
        @unknown default: return "unknown"
        }
    }

    private func describe(interface: NWInterface) -> String {
        let typeDescription: String
        switch interface.type {
        case .wifi: typeDescription = "wifi"
        case .wiredEthernet: typeDescription = "ethernet"
        case .cellular: typeDescription = "cellular"
        case .loopback: typeDescription = "loopback"
        case .other: typeDescription = "other"
        @unknown default: typeDescription = "unknown"
        }
        return "\(typeDescription):\(interface.name)"
    }
#endif

    // MARK: - Deinit

    deinit {
#if canImport(Network)
        interfaceMonitor?.cancel()
#endif
        let ch = channel
        let ownsGroup = ownsEventLoopGroup
        let group = eventLoopGroup
        Task {
            try? await ch.close()
            if ownsGroup {
                group.shutdownGracefully { _ in }
            }
        }
    }

    // MARK: - Incoming emitters

    private var rehearsalSeatClaims: [String: (requested: String, assigned: String, session: String)] = [:]
    fileprivate func emitHello(_ hello: ClientHello, ip: String) async {
        if let announcedVersion = hello.protocolVersion,
           announcedVersion != Int(protocolVersion)
        {
            await diagnostics?.record(
                .protocolMismatch,
                slot: hello.slot,
                ipAddress: ip,
                message: "Client protocol mismatch: \(announcedVersion)"
            )
            return
        }

        if let session = hello.showSessionId,
           !session.isEmpty,
           session != showSessionId
        {
            await diagnostics?.record(
                .protocolMismatch,
                slot: hello.slot,
                ipAddress: ip,
                message: "Client session mismatch: \(session)"
            )
            return
        }

        dynamicIPs[hello.slot] = ip
        if hello.showSessionId == showSessionId, hello.readiness?.singerProfile.hasPrefix("{") == true {
            // Private roster is shared only with paired rehearsal clients, never bundled.
            let seats = await MainActor.run {
                let participation = ParticipationRegistry()
                return PremiereRosterStore().draft.seats.filter {
                    let status = participation.record(for: $0.id).status
                    return !$0.name.isEmpty && (status == .confirmed || status == .proven)
                }
            }
            rehearsalSeatClaims = rehearsalSeatClaims.filter { $0.value.session == showSessionId }
            if let device = hello.deviceId,
               let bytes = hello.readiness?.singerProfile.data(using: .utf8),
               let profile = try? JSONSerialization.jsonObject(with: bytes) as? [String: String],
               let requested = profile["seat"], let origin = seats.first(where: { $0.id == requested }) {
                if rehearsalSeatClaims[device]?.requested != requested {
                    rehearsalSeatClaims.removeValue(forKey: device)
                    let occupied = Set(rehearsalSeatClaims.values.map(\.assigned))
                    let candidates = seats.filter { $0.part == origin.part && !occupied.contains($0.id) }.sorted {
                        let a = abs($0.row - origin.row) + abs($0.column - origin.column)
                        let b = abs($1.row - origin.row) + abs($1.column - origin.column)
                        return a == b ? $0.id < $1.id : a < b
                    }
                    if let target = candidates.first {
                        rehearsalSeatClaims[device] = (requested, target.id, showSessionId)
                    }
                }
                let assigned = rehearsalSeatClaims[device]?.assigned ?? ""
                try? await sendUnicast(OSCMessage(OSCAddressPattern("/roster/claim"), values: [showSessionId, requested, assigned]), toIP: ip)
            }
            let rows = seats.map { ["id": $0.id, "name": $0.name, "part": $0.part] }
            if let data = try? JSONSerialization.data(withJSONObject: rows), data.count < 16000,
               let json = String(data: data, encoding: .utf8) {
                try? await sendUnicast(OSCMessage(OSCAddressPattern("/roster/list"), values: [showSessionId, json]), toIP: ip)
            }
        }
        if let deviceId = hello.deviceId, !deviceId.isEmpty {
            dynamicDeviceIds[hello.slot] = deviceId
        }

        await diagnostics?.record(
            .helloReceived,
            slot: hello.slot,
            ipAddress: ip,
            message: hello.deviceId
        )

        helloHandler?(hello.slot, ip, hello.deviceId)
        readinessHandler?(hello.readiness ?? ClientReadiness(
            slot: hello.slot, deviceId: hello.deviceId ?? "", sessionId: showSessionId,
            capability: "", showHash: "", status: "incompatible", epoch: -1,
            preparedEventId: -1, receivedAt: Date()))
    }

    func emitAck(_ ack: ClientCueAck, ip: String) async {
        guard ack.sessionId == showSessionId,
              dynamicIPs[ack.slot] == ip,
              dynamicDeviceIds[ack.slot] == ack.deviceId,
              let sent = sentCues[ack.cueId], ack.matches(sent) else { return }
        await diagnostics?.record(
            .ackReceived,
            slot: ack.slot,
            message: "\(ack.status): \(ack.cueId)",
            cueId: ack.cueId
        )
        ackHandler?(ack)
    }

    func emitTap() async {
        await diagnostics?.record(.tapReceived, message: "/tap received")
        tapHandler?()
    }

    func emitSyncReply(_ reply: ClientSyncReply, ip: String) async {
        let receivedAtMs = Date().timeIntervalSince1970 * 1000.0
        guard dynamicIPs[reply.slot] == ip, dynamicDeviceIds[reply.slot] == reply.deviceId,
              clockRequests.removeValue(forKey: reply.requestId) == reply.conductorSentAtMs else { return }
        let raw = RehearsalProtocol.calibration(t1: Double(reply.conductorSentAtMs),
            t2: Double(reply.clientReceivedAtMs), t3: Double(reply.clientSentAtMs), t4: receivedAtMs)
        var filtered: Double?
        if let raw {
            filtered = clockFilters[reply.slot, default: ClockOffsetFilter()].accept(
                offset: raw.offset, rtt: raw.rtt, at: receivedAtMs / 1000)
            if let filtered {
                // Calibration delivery never waits for UI/MainActor processing.
                try? await sendSyncCalibration(toSlot: reply.slot, requestId: reply.requestId,
                    offsetMs: Int64(filtered.rounded()), rttMs: Int64(raw.rtt.rounded()),
                    conductorNowMs: Int64(receivedAtMs.rounded()))
            }
        }
        syncReplyHandler?(reply, ip, receivedAtMs, filtered)
    }
}

// MARK: - Datagram parsing

extension OscBroadcaster {
    fileprivate func parseHello(_ bytes: [UInt8]) -> ClientHello? {
        guard let (address, values) = parseAddressAndValues(bytes), address == "/hello" else {
            return nil
        }
        guard let first = values.first as? Int else {
            // Conductor hello from another source or unknown payload.
            return nil
        }

        let deviceId = values.count > 1 ? values[1] as? String : nil
        let protocolVersion: Int?
        if values.count > 2 {
            protocolVersion = values[2] as? Int
        } else {
            protocolVersion = nil
        }
        let showSessionId = values.count > 3 ? values[3] as? String : nil
        let readiness: ClientReadiness?
        if values.count >= 10, let deviceId, let showSessionId,
           let capability = values[5] as? String, let hash = values[6] as? String,
           let status = values[7] as? String, let epoch = values[8] as? Int,
           let eventId = values[9] as? Int {
            readiness = ClientReadiness(slot: first, deviceId: deviceId, sessionId: showSessionId,
                                        capability: capability, showHash: hash, status: status,
                                        epoch: epoch, preparedEventId: eventId, receivedAt: Date(),
                                        diagnosticCapability: values.count > 10 ? values[10] as? String ?? "" : "",
                                        singerProfile: values.count > 11 ? String((values[11] as? String ?? "").prefix(1024)) : "")
        } else { readiness = nil }

        return ClientHello(
            slot: first,
            deviceId: deviceId,
            protocolVersion: protocolVersion,
            showSessionId: showSessionId,
            readiness: readiness
        )
    }

    fileprivate func parseAck(_ bytes: [UInt8]) -> ClientCueAck? {
        guard let (address, values) = parseAddressAndValues(bytes), address == "/ack" else {
            return nil
        }
        guard values.count >= 8,
              let slot = values[0] as? Int, let device = values[1] as? String,
              let cue = values[2] as? String, let seq = values[3] as? Int,
              let session = values[4] as? String, let version = values[5] as? Int,
              let status = values[6] as? String, let epoch = values[7] as? Int else { return nil }
        return ClientCueAck(slot: slot, deviceId: device, cueId: cue, sequence: Int64(seq),
                            sessionId: session, protocolVersion: version, status: status, epoch: epoch,
                            detail: values.count > 8 ? String((values[8] as? String ?? "").prefix(400)) : "")
    }

    fileprivate func parseTap(_ bytes: [UInt8]) -> Bool {
        guard let (address, _) = parseAddressAndValues(bytes) else { return false }
        return address == "/tap"
    }

    fileprivate func parseSyncReply(_ bytes: [UInt8]) -> ClientSyncReply? {
        guard let (address, values) = parseAddressAndValues(bytes), address == "/sync" else {
            return nil
        }
        guard values.count >= 6,
              let mode = values[0] as? String,
              mode == "reply",
              let slot = values[1] as? Int,
              let requestId = values[2] as? String,
              let conductorSentAtMs = values[3] as? Int,
              let clientReceivedAtMs = values[4] as? Int,
              let clientSentAtMs = values[5] as? Int
        else {
            return nil
        }
        let deviceId = values.count > 6 ? values[6] as? String : nil
        return ClientSyncReply(
            slot: slot,
            requestId: requestId,
            conductorSentAtMs: Int64(conductorSentAtMs),
            clientReceivedAtMs: Int64(clientReceivedAtMs),
            clientSentAtMs: Int64(clientSentAtMs),
            deviceId: deviceId
        )
    }

    private func parseAddressAndValues(_ bytes: [UInt8]) -> (String, [Any])? {
        guard let addrEnd = bytes.firstIndex(of: 0),
              let address = String(bytes: bytes[0..<addrEnd], encoding: .utf8)
        else {
            return nil
        }

        var index = (addrEnd + 4) & ~3
        guard index < bytes.count, bytes[index] == UInt8(ascii: ",") else {
            return (address, [])
        }
        guard let tagEnd = bytes[index...].firstIndex(of: 0),
              let tags = String(bytes: bytes[index..<tagEnd], encoding: .utf8)
        else {
            return nil
        }

        index = (tagEnd + 4) & ~3
        var values: [Any] = []

        func readInt32(at idx: Int) -> Int? {
            guard idx + 3 < bytes.count else { return nil }
            var value: Int32 = 0
            for b in bytes[idx..<(idx + 4)] {
                value = (value << 8) | Int32(b)
            }
            return Int(value)
        }

        func readInt64(at idx: Int) -> Int? {
            guard idx + 7 < bytes.count else { return nil }
            var value: Int64 = 0
            for b in bytes[idx..<(idx + 8)] {
                value = (value << 8) | Int64(b)
            }
            return Int(value)
        }

        func readString(at idx: Int) -> (String, Int)? {
            guard idx < bytes.count,
                  let end = bytes[idx...].firstIndex(of: 0),
                  let string = String(bytes: bytes[idx..<end], encoding: .utf8)
            else { return nil }
            let next = (end + 4) & ~3
            return (string, next)
        }

        func readFloat32(at idx: Int) -> Float? {
            guard idx + 3 < bytes.count else { return nil }
            let value = bytes[idx..<(idx + 4)].reduce(UInt32(0)) { partial, byte in
                (partial << 8) | UInt32(byte)
            }
            return Float(bitPattern: value)
        }

        func readFloat64(at idx: Int) -> Double? {
            guard idx + 7 < bytes.count else { return nil }
            let value = bytes[idx..<(idx + 8)].reduce(UInt64(0)) { partial, byte in
                (partial << 8) | UInt64(byte)
            }
            return Double(bitPattern: value)
        }

        var position = index
        for tag in tags.dropFirst() {
            switch tag {
            case "i":
                guard let v = readInt32(at: position) else { return nil }
                values.append(v)
                position += 4
            case "h":
                guard let v = readInt64(at: position) else { return nil }
                values.append(v)
                position += 8
            case "s":
                guard let (s, next) = readString(at: position) else { return nil }
                values.append(s)
                position = next
            case "f":
                guard let v = readFloat32(at: position) else { return nil }
                values.append(Double(v))
                position += 4
            case "d":
                guard let v = readFloat64(at: position) else { return nil }
                values.append(v)
                position += 8
            default:
                return nil
            }
        }

        return (address, values)
    }
}

final class HelloDatagramHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = AddressedEnvelope<ByteBuffer>

    unowned let owner: OscBroadcaster

    init(owner: OscBroadcaster) {
        self.owner = owner
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        let detail = String(reflecting: error)
        let channelID = ObjectIdentifier(context.channel)
        Task { await owner.reportSocketIssue(channelID: channelID, message: "UDP socket error: \(detail)") }
        context.fireErrorCaught(error)
    }

    func channelInactive(context: ChannelHandlerContext) {
        let channelID = ObjectIdentifier(context.channel)
        Task { await owner.reportSocketIssue(channelID: channelID, message: "UDP socket closed; choose the performance interface and start a fresh session.") }
        context.fireChannelInactive()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let envelope = unwrapInboundIn(data)
        var buffer = envelope.data

        guard let bytes = buffer.readBytes(length: buffer.readableBytes),
              let ip = envelope.remoteAddress.ipAddress
        else {
            return
        }

        Task {
            if await owner.receiveOutputStatus(bytes, ip: ip) { return }
            if let hello = await owner.parseHello(bytes) {
                await owner.emitHello(hello, ip: ip)
                return
            }
            if let ack = await owner.parseAck(bytes) {
                await owner.emitAck(ack, ip: ip)
                return
            }
            if let reply = await owner.parseSyncReply(bytes) {
                await owner.emitSyncReply(reply, ip: ip)
                return
            }
            if await owner.parseTap(bytes) {
                await owner.emitTap()
                return
            }
            await owner.diagnostics?.record(
                .unknownSender,
                ipAddress: ip,
                message: "Unknown inbound OSC datagram"
            )
        }
    }
}

// MARK: - Broadcast target discovery

extension OscBroadcaster {
    private static func gatherBroadcastTargets(port: Int) -> [BroadcastTarget] {
        var targets: [BroadcastTarget] = []
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?

        guard getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr else {
            if let fallback = try? SocketAddress(ipAddress: "255.255.255.255", port: port) {
                return [BroadcastTarget(interfaceName: "global", address: fallback, ipAddress: "255.255.255.255")]
            }
            return []
        }
        defer { freeifaddrs(first) }

        var pointer = first
        var seen = Set<String>()

        while true {
            let ifa = pointer.pointee
            let flags = Int32(ifa.ifa_flags)

            let isUp = flags & IFF_UP != 0
            let isLoopback = flags & IFF_LOOPBACK != 0
            let hasBroadcast = flags & IFF_BROADCAST != 0

            if isUp,
               !isLoopback,
               hasBroadcast,
               let addr = ifa.ifa_addr,
               let netmask = ifa.ifa_netmask,
               addr.pointee.sa_family == sa_family_t(AF_INET)
            {
                var ip = UnsafeRawPointer(addr).assumingMemoryBound(to: sockaddr_in.self).pointee
                let mask = UnsafeRawPointer(netmask).assumingMemoryBound(to: sockaddr_in.self).pointee
                let broadcast = in_addr(s_addr: ip.sin_addr.s_addr | ~mask.sin_addr.s_addr)
                ip.sin_addr = broadcast

                var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                inet_ntop(AF_INET, &ip.sin_addr, &buffer, socklen_t(INET_ADDRSTRLEN))
                let ipString = String(cString: buffer)

                if !ipString.isEmpty,
                   let socketAddress = try? SocketAddress(ipAddress: ipString, port: port)
                {
                    let interfaceName = String(cString: ifa.ifa_name)
                    let key = "\(interfaceName)|\(ipString)"
                    if !seen.contains(key) {
                        seen.insert(key)
                        targets.append(
                            BroadcastTarget(
                                interfaceName: interfaceName,
                                address: socketAddress,
                                ipAddress: ipString
                            )
                        )
                    }
                }
            }

            guard let next = pointer.pointee.ifa_next else { break }
            pointer = next
        }

        if targets.isEmpty,
           let fallback = try? SocketAddress(ipAddress: "255.255.255.255", port: port)
        {
            targets.append(BroadcastTarget(interfaceName: "global", address: fallback, ipAddress: "255.255.255.255"))
        }

        return targets
    }
}
