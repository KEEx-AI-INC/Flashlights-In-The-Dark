import Foundation

/// Live Tap release protocol. Invitation is carried by existing admitted OSC state; TCP is not authenticated against a hostile LAN.
/// TCP framing is uint32 big-endian length followed by one bounded UTF-8 JSON message.
enum FlockWireContract {
    static let version = "flock-live-tap-wire-1.2.1"
    static let maximumFrameBytes = 16_384
    static let maximumQueuedFrames = 8
    static let minimumSchedulingLeadSeconds = 0.050
    static let port: UInt16 = 49_191
}

enum FlockPeerRole: String, Codable { case controller, receiver }
struct FlockHello: Codable, Equatable {
    let peerID: UUID
    let role: FlockPeerRole
    var identity: FlockPhoneIdentity? = nil
    var offerToken: UUID? = nil
    var contentManifestSHA256 = FlockTimelineContract.contentManifestSHA256
    var manifestSHA256 = FlockTimelineContract.manifestSHA256
    var purpose = FlockTimelineContract.nativeBenchPurpose
    var minimumRate = FlockTimelineContract.minimumRate
    var maximumRate = FlockTimelineContract.maximumRate
}
struct FlockClockPing: Codable, Equatable {
    let id: UUID
    let receiverSentSeconds: Double
}
struct FlockClockPong: Codable, Equatable {
    let id: UUID
    let receiverSentSeconds: Double
    let hostReceivedSeconds: Double
    let hostSentSeconds: Double
}
struct FlockPrepare: Codable, Equatable {
    let sessionID: UUID
    let runID: UUID
    let epoch: UInt64
    var assignment: FlockAssignment? = nil
}
struct FlockReady: Codable, Equatable {
    let sessionID: UUID
    let runID: UUID
    let epoch: UInt64
    let prepared: Bool
    let receiverMinusHostSeconds: Double
    let clockUncertaintySeconds: Double
    let clockMeasuredAtReceiverSeconds: Double
    let nativeBridgeUncertaintySeconds: Double
    let detail: String
    var assignment: FlockAssignment? = nil
}
struct FlockStop: Codable, Equatable {
    /// Nil IDs mean immediate STOP of this explicit Live Tap connection, never production.
    var sessionID: UUID? = nil
    var runID: UUID? = nil
    var epoch: UInt64? = nil
    let reason: String
}
struct FlockReceipt: Codable, Equatable {
    let state: String
    let receiverSeconds: Double
    var sessionID: UUID? = nil
    var runID: UUID? = nil
    var epoch: UInt64? = nil
    var deviceID: String? = nil
    var sequence: UInt64? = nil
    var revision: UInt64? = nil
    var sourceSeconds: Double? = nil
    var predictedSourceSeconds: Double? = nil
    var applicationDeltaSeconds: Double? = nil
    var nativeBridgeUncertaintySeconds: Double? = nil
    var outputLatencySeconds: Double? = nil
    let stopped: Bool
    let detail: String
}
enum FlockWireKind: String, Codable { case hello, clockPing, clockPong, prepare, ready, trajectory, stop, receipt }
struct FlockWireMessage: Codable, Equatable {
    var version = FlockWireContract.version
    let kind: FlockWireKind
    var hello: FlockHello? = nil
    var clockPing: FlockClockPing? = nil
    var clockPong: FlockClockPong? = nil
    var prepare: FlockPrepare? = nil
    var ready: FlockReady? = nil
    var trajectory: FlockTimelineEnvelope? = nil
    var stop: FlockStop? = nil
    var receipt: FlockReceipt? = nil

    func validate() throws {
        guard version == FlockWireContract.version else { throw FlockTimelineError.invalid("Incompatible Live Tap wire version") }
        let present: [FlockWireKind] = [hello == nil ? nil : .hello, clockPing == nil ? nil : .clockPing,
            clockPong == nil ? nil : .clockPong, prepare == nil ? nil : .prepare, ready == nil ? nil : .ready,
            trajectory == nil ? nil : .trajectory, stop == nil ? nil : .stop, receipt == nil ? nil : .receipt].compactMap { $0 }
        guard present == [kind] else { throw FlockTimelineError.invalid("Wire tag and payload disagree") }
        func nonnegative(_ values: [Double]) -> Bool { values.allSatisfy { $0.isFinite && $0 >= 0 } }
        func textOK(_ text: String) -> Bool { !text.isEmpty && text.utf8.count <= 256 }
        if let h = hello {
            guard h.manifestSHA256 == FlockTimelineContract.manifestSHA256,
                  h.purpose == FlockTimelineContract.nativeBenchPurpose,
                  h.contentManifestSHA256 == FlockTimelineContract.contentManifestSHA256,
                  h.minimumRate == FlockTimelineContract.minimumRate,
                  h.maximumRate == FlockTimelineContract.maximumRate else { throw FlockTimelineError.invalid("Incompatible Live Tap capability") }
        }
        if let h = hello {
            guard let identity = h.identity, h.offerToken != nil else { throw FlockTimelineError.invalid("Both peers must echo the admitted identity and offer") }
            try identity.validate()
        }
        if let p = clockPing, !nonnegative([p.receiverSentSeconds]) { throw FlockTimelineError.invalid("Invalid ping timestamp") }
        if let p = clockPong {
            guard nonnegative([p.receiverSentSeconds, p.hostReceivedSeconds, p.hostSentSeconds]),
                  p.hostSentSeconds >= p.hostReceivedSeconds else { throw FlockTimelineError.invalid("Invalid pong timestamps") }
        }
        if let p = prepare {
            guard p.epoch > 0, let assignment = p.assignment else { throw FlockTimelineError.invalid("Scoped assignment required") }
            try assignment.validate()
        }
        if let r = ready {
            guard r.epoch > 0, r.receiverMinusHostSeconds.isFinite,
                  nonnegative([r.clockUncertaintySeconds, r.clockMeasuredAtReceiverSeconds, r.nativeBridgeUncertaintySeconds]),
                  r.clockUncertaintySeconds <= FlockTimelineContract.maximumClockUncertainty,
                  r.nativeBridgeUncertaintySeconds <= 0.020, textOK(r.detail) else { throw FlockTimelineError.invalid("Invalid readiness evidence") }
        }
        if let r = ready {
            guard let assignment = r.assignment else { throw FlockTimelineError.invalid("Ready must echo exact assignment") }
            try assignment.validate()
        }
        if let t = trajectory { try t.validate(expectedPurpose: FlockTimelineContract.nativeBenchPurpose) }
        if let s = stop {
            let ids = [s.sessionID != nil, s.runID != nil, s.epoch != nil]
            guard (ids.allSatisfy { $0 } || ids.allSatisfy { !$0 }), s.epoch != 0, textOK(s.reason) else { throw FlockTimelineError.invalid("Invalid STOP identity") }
        }
        if let r = receipt {
            if let id = r.deviceID, id.isEmpty || id.utf8.count > 128 { throw FlockTimelineError.invalid("Invalid receipt device identity") }
            let identities = [r.sessionID != nil, r.runID != nil, r.epoch != nil]
            guard textOK(r.state), textOK(r.detail), nonnegative([r.receiverSeconds]),
                  (identities.allSatisfy { $0 } || identities.allSatisfy { !$0 }), r.epoch != 0,
                  [r.sourceSeconds, r.predictedSourceSeconds, r.applicationDeltaSeconds,
                   r.nativeBridgeUncertaintySeconds, r.outputLatencySeconds].compactMap({ $0 }).allSatisfy(\.isFinite),
                  r.nativeBridgeUncertaintySeconds.map({ $0 >= 0 }) ?? true,
                  r.outputLatencySeconds.map({ $0 >= 0 }) ?? true else { throw FlockTimelineError.invalid("Invalid renderer receipt") }
        }
    }

    func framed() throws -> Data {
        try validate()
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let json = try encoder.encode(self)
        guard !json.isEmpty, json.count <= FlockWireContract.maximumFrameBytes else { throw FlockTimelineError.invalid("Wire frame exceeds bound") }
        let n = UInt32(json.count)
        var result = Data([UInt8((n >> 24) & 255), UInt8((n >> 16) & 255), UInt8((n >> 8) & 255), UInt8(n & 255)])
        result.append(json); return result
    }
}

/// Incremental stream parser. Consume incoming chunks promptly; do not buffer frames elsewhere.
/// Any framing/JSON error latches this parser closed. A new socket needs a new parser/handshake.
struct FlockFrameDecoder {
    private var buffer = Data()
    private(set) var failed = false
    mutating func append(_ bytes: Data) throws -> [FlockWireMessage] {
        guard !failed else { throw FlockTimelineError.invalid("Wire parser is closed") }
        do {
            // NWConnection receive is bounded by the caller to this size. Prevent one
            // oversized receive or a stream of incomplete packets from growing memory.
            guard bytes.count <= FlockWireContract.maximumFrameBytes + 4 else { throw FlockTimelineError.invalid("Receive chunk exceeds bound") }
            buffer.append(bytes)
            var messages: [FlockWireMessage] = []
            while buffer.count >= 4 {
                let count = buffer.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
                guard count > 0, count <= FlockWireContract.maximumFrameBytes else { throw FlockTimelineError.invalid("Invalid frame length") }
                guard buffer.count >= count + 4 else { break }
                let body = Data(buffer.dropFirst(4).prefix(count))
                let message = try JSONDecoder().decode(FlockWireMessage.self, from: body)
                try message.validate(); messages.append(message)
                buffer.removeFirst(count + 4)
                guard messages.count <= 64 else { throw FlockTimelineError.invalid("Too many frames in one receive") }
            }
            guard buffer.count <= FlockWireContract.maximumFrameBytes + 4 else { throw FlockTimelineError.invalid("Incomplete frame exceeds bound") }
            return messages
        } catch { buffer.removeAll(keepingCapacity: false); failed = true; throw error }
    }
}

/// A four-timestamp bound, not an assumption that the two network paths are symmetric.
/// receiver-minus-host lies between t0-t1 and t3-t2, if each transit delay is nonnegative.
enum FlockClockProbe {
    static func calibration(ping: FlockClockPing, pong: FlockClockPong, receivedAtReceiverSeconds t3: Double) throws -> FlockClockCalibration {
        let t0 = ping.receiverSentSeconds, t1 = pong.hostReceivedSeconds, t2 = pong.hostSentSeconds
        guard ping.id == pong.id, pong.receiverSentSeconds == t0,
              [t0, t1, t2, t3].allSatisfy({ $0.isFinite && $0 >= 0 }),
              t3 >= t0, t2 >= t1, t3 - t0 <= 0.250 else { throw FlockTimelineError.invalid("Invalid, mismatched or stale clock exchange") }
        let low = t0 - t1, high = t3 - t2
        guard high >= low else { throw FlockTimelineError.invalid("Impossible negative network transit time") }
        // Include a conservative 100 microsecond numerical/clock-read allowance.
        let uncertainty = (high - low) / 2 + 0.0001
        guard uncertainty <= FlockTimelineContract.maximumClockUncertainty else { throw FlockTimelineError.invalid("Clock uncertainty exceeds Live Tap bound") }
        return .init(receiverMinusHostSeconds: (low + high) / 2, uncertaintySeconds: uncertainty, measuredAtReceiverSeconds: t3)
    }
}

/// Only a valid clock ping has an immediate response. All other messages remain
/// on the owner path for identity, assignment and playback validation.
enum FlockImmediateClockReply {
    static func reply(_ bytes: Data, receivedAt: Double) -> Data? {
        guard let message = try? JSONDecoder().decode(FlockWireMessage.self, from: bytes),
              (try? message.validate()) != nil, message.kind == .clockPing,
              let ping = message.clockPing else { return nil }
        let response = FlockWireMessage(kind: .clockPong, clockPong: .init(id: ping.id,
            receiverSentSeconds: ping.receiverSentSeconds, hostReceivedSeconds: receivedAt,
            hostSentSeconds: ProcessInfo.processInfo.systemUptime))
        return try? JSONEncoder().encode(response)
    }
}
