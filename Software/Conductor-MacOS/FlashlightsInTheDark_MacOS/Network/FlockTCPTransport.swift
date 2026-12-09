import Foundation
import Network
import Darwin
import OSLog

struct FlockTCPFraming {
    static let maximumBytes = 16_384
    private(set) var buffer = Data()
    mutating func append(_ bytes: Data) throws -> [Data] {
        buffer.append(bytes)
        var frames: [Data] = []
        while buffer.count >= 4 {
            let length = buffer.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
            guard length > 0, length <= Self.maximumBytes else { throw FrameError.invalidLength }
            guard buffer.count >= length + 4 else { break }
            frames.append(Data(buffer.dropFirst(4).prefix(length)))
            buffer.removeFirst(length + 4)
        }
        guard buffer.count <= Self.maximumBytes + 4 else { throw FrameError.invalidLength }
        return frames
    }
    static func encode(_ bytes: Data) throws -> Data {
        guard !bytes.isEmpty, bytes.count <= maximumBytes else { throw FrameError.invalidLength }
        var length = UInt32(bytes.count).bigEndian
        var framed = withUnsafeBytes(of: &length) { Data($0) }
        framed.append(bytes); return framed
    }
    enum FrameError: Error { case invalidLength }
}

/// One connection per admitted phone. The coordinator owns a distinct listener and offer token for every slot.
/// All network state is queue-confined. Disconnect and malformed input fail closed.
final class FlockTCPTransport: @unchecked Sendable {
    /// Read-only binding lookup. Respect an explicitly selected production
    /// interface and never silently fall back when it is unavailable.
    static func localIPv4(interface: String) -> String? {
        if interface.isEmpty { return "0.0.0.0" }
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return nil }
        defer { freeifaddrs(first) }
        var cursor = first
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }
            guard String(cString: current.pointee.ifa_name) == interface,
                  let address = current.pointee.ifa_addr, Int32(address.pointee.sa_family) == AF_INET else { continue }
            var ipv4 = UnsafeRawPointer(address).assumingMemoryBound(to: sockaddr_in.self).pointee.sin_addr
            var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &ipv4, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil else { return nil }
            return String(cString: buffer)
        }
        return nil
    }
    private let queue = DispatchQueue(label: "flashlights.flock.tcp", qos: .userInteractive)
    private var listener: NWListener?
    private var connection: NWConnection?
    private var generation: UInt64 = 0
    private var eventEpoch = UUID()
    private var framing = FlockTCPFraming()
    private var pending: [(bytes: Data, probe: Int)] = []
    private var heartbeat: DispatchSourceTimer?
    private var lastHeartbeat = 0.0
    private var probeOrdinal = 0
    private var sending = false
    private var terminal = false
    private let timingLog = Logger(subsystem: "KEEx.AI.FlashlightsInTheDark", category: "LiveTapTCP")
    private var traceCount = 0
    private var receiveOrdinal = 0
    private var receiveTraceCount = 0
    private var receiveTerminalCount = 0
    private var receiveTruncationReported = false
    private func traceReceive(_ event: String, ordinal: Int, bytes: Int = 0, buffered: Int = 0, frames: Int = 0, errorKind: Int = 0) {
        if event == "terminal" {
            guard receiveTerminalCount < 16 else { return }; receiveTerminalCount += 1
        } else {
            guard receiveTraceCount < 8192 else {
                if !receiveTruncationReported {
                    receiveTruncationReported = true
                    timingLog.notice("receiveEvent=normal-budget-truncated")
                }
                return
            }
            receiveTraceCount += 1
        }
        timingLog.notice("at=\(ProcessInfo.processInfo.systemUptime, privacy: .public) receiveEvent=\(event, privacy: .public) ordinal=\(ordinal, privacy: .public) bytes=\(bytes, privacy: .public) buffered=\(buffered, privacy: .public) frames=\(frames, privacy: .public) errorKind=\(errorKind, privacy: .public)")
    }
    private func trace(_ event: String, probe: Int = 0) {
        guard traceCount < 1024 else { return }; traceCount += 1
        timingLog.notice("at=\(ProcessInfo.processInfo.systemUptime, privacy: .public) event=\(event, privacy: .public) probe=\(probe, privacy: .public) queued=\(self.pending.count, privacy: .public)")
    }
    private var immediateReply: (@Sendable (Data, Double) -> Data?)?
    var onFrame: (@Sendable (Data, Double, UUID) -> Void)?
    var onStatus: (@Sendable (String, UUID) -> Void)?
    var onFailure: (@Sendable (String, UUID) -> Void)?

    func listen(host: String = "127.0.0.1", port: UInt16, eventEpoch: UUID = UUID()) {
        queue.async { [self] in
            closeLocked()
            self.eventEpoch = eventEpoch
            guard let port = NWEndpoint.Port(rawValue: port), host == "127.0.0.1" || IPv4Address(host) != nil else {
                onFailure?("Listener requires an explicit IPv4 address and valid port", eventEpoch); return
            }
            let epoch = generation
            do {
                let tcp = NWProtocolTCP.Options(); tcp.noDelay = true
                let parameters = NWParameters(tls: nil, tcp: tcp)
                parameters.requiredLocalEndpoint = .hostPort(host: .init(host), port: port)
                let service = try NWListener(using: parameters)
                listener = service
                service.stateUpdateHandler = { [weak self] state in
                    guard let self, self.generation == epoch else { return }
                    switch state {
                    case .ready: self.onStatus?("Listening on \(host):\(port.rawValue); no peer verified", eventEpoch)
                    case .failed(let error): self.fail("Listener failed: \(error.localizedDescription)")
                    default: break
                    }
                }
                service.newConnectionHandler = { [weak self] peer in
                    guard let self, self.generation == epoch, self.connection == nil else { peer.cancel(); return }
                    self.startPeer(peer, epoch: epoch, eventEpoch: eventEpoch)

                }
                service.start(queue: queue)
            } catch { fail("Listener creation failed: \(error.localizedDescription)") }
        }
    }

    /// Explicit USB-forwarded bench route only. Never changes normal listener behavior.
    func connectLoopback(port: UInt16, eventEpoch: UUID = UUID()) {
        queue.async { [self] in
            closeLocked(); self.eventEpoch = eventEpoch
            guard let port = NWEndpoint.Port(rawValue: port) else { fail("Invalid loopback connector port"); return }
            let tcp = NWProtocolTCP.Options(); tcp.noDelay = true
            let peer = NWConnection(host: "127.0.0.1", port: port, using: NWParameters(tls: nil, tcp: tcp))
            startPeer(peer, epoch: generation, eventEpoch: eventEpoch)
        }
    }
    private func startPeer(_ peer: NWConnection, epoch: UInt64, eventEpoch: UUID) {
        connection = peer
        peer.stateUpdateHandler = { [weak self, weak peer] state in
            guard let self, let peer, self.generation == epoch, self.connection === peer else { return }
            switch state {
            case .ready:
                self.startHeartbeat()
                self.onStatus?("TCP peer connected; capability and clock not yet verified", eventEpoch); self.receive(peer, epoch: epoch)
            case .failed(let error): self.fail("Peer failed: \(error.localizedDescription)")
            case .waiting(let error): self.fail("Peer unavailable: \(error.localizedDescription)")
            case .cancelled: self.fail("Peer disconnected")
            default: break
            }
        }
        peer.start(queue: queue)
    }

    private func startHeartbeat() {
        lastHeartbeat = ProcessInfo.processInfo.systemUptime
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: .seconds(1))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let now = ProcessInfo.processInfo.systemUptime
            self.trace("queue-heartbeat-gap=\(now - self.lastHeartbeat)")
            self.lastHeartbeat = now
        }
        heartbeat = timer; timer.resume()
    }

    /// Owner enables only after exact peer identity/token verification. The
    /// capability belongs to this connection epoch and is revoked by STOP/close.
    func enableImmediateReplies(eventEpoch: UUID, handler: @escaping @Sendable (Data, Double) -> Data?) {
        queue.async { [self] in
            guard self.eventEpoch == eventEpoch, connection != nil, !terminal else { return }
            immediateReply = handler; trace("clock-capability-enabled")
        }
    }

    /// Immutable control bytes enqueue at revision creation, not from diagnostic polling.
    /// STOP discards unsent ordinary frames and prevents subsequent ordinary submissions.
    func send(_ bytes: Data, stop: Bool = false, diagnosticProbe: Int = 0) {
        queue.async { [self] in
            guard connection != nil else { fail("No connected bench peer"); return }
            if terminal && !stop { return }
            do {
                let framed = try FlockTCPFraming.encode(bytes)
                if stop { trace("terminal-stop"); terminal = true; immediateReply = nil; pending.removeAll() }
                guard pending.count < 8 else { fail("Bounded TCP queue overflow"); return }
                trace("enqueue", probe: diagnosticProbe); pending.append((framed, diagnosticProbe)); drain()
            } catch { fail("Invalid outgoing frame size") }
        }
    }
    func close() { queue.async { [self] in closeLocked() } }
    private func closeLocked() {
        generation &+= 1
        heartbeat?.cancel(); heartbeat = nil
        listener?.stateUpdateHandler = nil; listener?.newConnectionHandler = nil
        listener?.cancel(); listener = nil
        connection?.stateUpdateHandler = nil; connection?.cancel(); connection = nil
        pending.removeAll(); sending = false; terminal = false; immediateReply = nil; framing = FlockTCPFraming()
    }
    private func fail(_ reason: String) { let epoch = eventEpoch; closeLocked(); onFailure?(reason, epoch) }
    private func drain() {
        guard !sending, !pending.isEmpty, let peer = connection else { return }
        sending = true
        let item = pending.removeFirst(), epoch = generation
        trace("send-begin", probe: item.probe)
        peer.send(content: item.bytes, completion: .contentProcessed { [weak self] error in
            guard let self, self.generation == epoch else { return }
            self.sending = false; self.trace("send-locally-processed", probe: item.probe)
            if let error { self.fail("TCP send failed: \(error.localizedDescription)"); return }
            self.drain()
        })
    }
    private func receive(_ peer: NWConnection, epoch: UInt64) {
        receiveOrdinal += 1; let ordinal = receiveOrdinal
        traceReceive("armed", ordinal: ordinal, buffered: framing.buffer.count)
        peer.receive(minimumIncompleteLength: 1, maximumLength: 16_388) { [weak self, weak peer] bytes, _, complete, error in
            guard let self, let peer, self.generation == epoch, self.connection === peer else { return }
            let now = ProcessInfo.processInfo.systemUptime
            if let error { self.fail("TCP receive failed: \(error.localizedDescription)"); self.traceReceive("terminal", ordinal: ordinal, errorKind: 1); return }
            if complete { self.fail("Peer disconnected; STOP required"); self.traceReceive("terminal", ordinal: ordinal, errorKind: 2); return }
            self.traceReceive("callback", ordinal: ordinal, bytes: bytes?.count ?? 0, buffered: self.framing.buffer.count)
            do {
                if let bytes {
                    let frames = try self.framing.append(bytes)
                    self.traceReceive("framed", ordinal: ordinal, bytes: bytes.count, buffered: self.framing.buffer.count, frames: frames.count)
                    for frame in frames {
                    if !self.terminal, let reply = self.immediateReply?(frame, now) {
                        self.probeOrdinal += 1
                        self.trace("clock-ping-reply", probe: self.probeOrdinal); self.send(reply, diagnosticProbe: self.probeOrdinal) // Same bounded queue and terminal STOP gate.
                    } else { self.trace("owner-frame"); self.onFrame?(frame, now, self.eventEpoch) }
                } }
            } catch { self.fail("Malformed TCP length frame"); return }
            self.receive(peer, epoch: epoch)
        }
    }
}
