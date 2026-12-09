import Foundation

/// Local diagnostic evidence, never a transport clock or a physical output measurement.
/// Producers only append bounded values under a short lock. Encoding and all disk I/O
/// run on one utility queue; no Task-per-packet or unbounded dispatch backlog.
final class PerformanceSessionRecorder: @unchecked Sendable {
    static let shared = PerformanceSessionRecorder()
    struct Limits {
        var pending = 1024
        var segmentBytes = 4 * 1024 * 1024
        var segments = 16
        var sessions = 6
        var receiptPending = 2048
        var receiptBytes = 1024 * 1024
        var attempts = 64
        var windows = 1440
        var windowSeconds = 60.0
        var minimumFreeBytes: Int64 = 32 * 1024 * 1024
        var flushDelay = 0.1
    }
    struct Health {
        var written = 0, dropped = 0, queued = 0, rotations = 0
        var receiptDrops = 0, windowDrops = 0
        var error: String?
        var folder: URL
    }
    struct Beat { let seconds: Double; let measure: Int; let beat: Int; let meter: String }
    private struct Clock { var position = 0.0, anchor = 0.0, end = Double.greatestFiniteMagnitude; var running = false }
    private struct Event: Codable {
        let sequence: UInt64
        let wallUnixSeconds: Double
        let monotonicSeconds: Double
        let sessionElapsedSeconds: Double
        let session: String
        let run: String?
        let mode: String
        let kind: String
        let evidence: String
        var device: String?
        let slot: Int?
        let scoreSeconds: Double
        let measure: Int?
        let beat: Int?
        let meter: String?
        let fields: [String: String]
    }
    let sessionID = UUID().uuidString
    let root: URL
    let folder: URL
    private let limits: Limits
    private let uptime: @Sendable () -> Double
    private let start: Double
    private let lock = NSLock()
    private let writer = DispatchQueue(label: "ai.keex.flashlights.session-writer", qos: .utility)
    private var pending: [Event] = []
    private var scheduled = false
    private var pendingReceipts: [Event] = []
    private var modes: [String: String] = [:]
    private var attemptOrder: [String] = []
    private var currentWindow: SessionMinuteWindow?
    private var completedWindows: [SessionMinuteWindow] = []
    private var windowSequence = 0
    private var queueDrops = 0
    private var sampledNetworkTimes: [Int: [String: Double]] = [:]
    private var sampledNetworkRepeats = 0
    private var sequence: UInt64 = 0
    private var run: String?
    private var mode = "idle"
    private var clock = Clock()
    private var beats: [Beat] = []
    private var healthValue: Health
    // Writer-owned state below. Never accessed by an audio/OSC callback.
    private var handle: FileHandle?
    private var segment = 0, bytes = 0, rotations = 0, written = 0
    private var droppedIO = 0
    private var receiptSizes: [String: Int] = [:]
    private var receiptOrder: [String] = []
    private var lastWindowWrite = -Double.infinity
    private let exporter = DispatchQueue(label: "ai.keex.flashlights.session-export", qos: .utility)
    private var exporting = false
    private var aliases: [String: String] = [:]
    private var counts: [String: Int] = [:]
    private var runs: [String: [String: String]] = [:]
    private var deviceSummaries: [String: [String: String]] = [:]
    private var lastRTT: [String: Double] = [:]
    private var rttStats: [String: (n: Int, sum: Double, maximum: Double, deltaSum: Double)] = [:]
    private var lastSummary = 0.0, nextRetry = 0.0
    private var initialized = false

    init(root: URL? = nil, limits: Limits = Limits(), uptime: @escaping @Sendable () -> Double = { ProcessInfo.processInfo.systemUptime }) {
        self.uptime = uptime
        self.start = uptime()
        self.limits = limits
        self.root = root ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FlashlightsInTheDark/PerformanceSessions-v2", isDirectory: true)
        folder = self.root.appendingPathComponent("session-\(sessionID)", isDirectory: true)
        healthValue = Health(folder: folder)
        record("session.open", fields: ["schema": "flashlights-performance-session-2", "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "test", "build": Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "test"])
    }
    var health: Health {
        lock.lock(); defer { lock.unlock() }
        var value = healthValue; value.queued = pending.count; return value
    }
    func configureScore(_ value: [Beat]) { lock.lock(); beats = value; lock.unlock() }
    func setClock(position: Double, anchor: Double = 0, running: Bool = false, end: Double = .greatestFiniteMagnitude) {
        guard position.isFinite, anchor.isFinite, end.isFinite else { return }
        lock.lock(); clock = Clock(position: position, anchor: anchor, end: end, running: running); lock.unlock()
    }
    @discardableResult
    func beginAttempt(mode: String, fields: [String: String] = [:]) -> String {
        let id = UUID().uuidString
        enqueue("transport.start_attempt", evidence: "controller-observed", device: nil, slot: nil,
                fields: fields, attempt: id, newMode: mode, isReceipt: true)
        return id
    }

    /// Use the captured attempt ID for late or concurrent command completions.
    func receipt(_ kind: String, attempt: String? = nil, evidence: String = "controller-observed",
                 device: String? = nil, slot: Int? = nil, fields: [String: String] = [:]) {
        enqueue(kind, evidence: evidence, device: device, slot: slot, fields: fields,
                attempt: attempt, newMode: nil, isReceipt: true)
    }

    func record(_ kind: String, evidence: String = "controller-observed", device: String? = nil,
                slot: Int? = nil, fields: [String: String] = [:]) {
        let protect = Self.lifecycle.contains(kind)
        enqueue(kind, evidence: evidence, device: device, slot: slot, fields: fields,
                attempt: nil, newMode: nil, isReceipt: protect)
    }

    private static let sampledNetworkKinds: Set<String> = [
        "network.sendQueued", "network.sendSucceeded", "network.sendFailed", "network.helloReceived",
        "network.unknownSender", "network.broadcasterAnnounced", "network.slotAssignmentRequested",
        "network.cueRouteSelected", "network.ackReceived", "network.manualRefresh"
    ]
    private static let lifecycle: Set<String> = [
        "transport.scheduled", "transport.running_observed", "transport.pause", "transport.held",
        "transport.end", "transport.stop", "transport.stop_requested", "transport.emergency_stop",
        "transport.start_cancelled", "transport.start_not_completed",
        "ensemble.subset_selected", "ensemble.schedule_confirmed", "ensemble.start_time_reached",
        "ensemble.stop_requested", "ensemble.end"
    ]

    private func enqueue(_ kind: String, evidence: String, device: String?, slot: Int?,
                         fields: [String: String], attempt: String?, newMode: String?, isReceipt: Bool) {
        // Callers use controlled technical fields. Network payloads, addresses and free-form
        // network messages never enter this writer. Keep encoded values and queues bounded.
        var bounded: [String: String] = [:]
        for (key, value) in fields.prefix(32) {
            bounded[String(decoding: key.utf8.prefix(64), as: UTF8.self)] =
                String(decoding: value.utf8.prefix(256), as: UTF8.self)
        }
        let kind = String(kind.prefix(80))
        lock.lock()
        if let attempt, let newMode {
            run = attempt
            mode = String(newMode.prefix(64))
            modes[attempt] = mode
            attemptOrder.append(attempt)
            if attemptOrder.count > limits.attempts { modes.removeValue(forKey: attemptOrder.removeFirst()) }
        }
        sequence &+= 1
        let now = uptime()
        let wall = Date().timeIntervalSince1970
        let position = min(clock.end, clock.position + (clock.running ? max(0, now - clock.anchor) : 0))
        var low = 0, high = beats.count
        while low < high { let mid = (low + high) / 2; if beats[mid].seconds <= position { low = mid + 1 } else { high = mid } }
        let beat = low > 0 ? beats[low - 1] : nil
        let id = attempt ?? run
        let event = Event(sequence: sequence, wallUnixSeconds: wall, monotonicSeconds: now,
            sessionElapsedSeconds: now - start, session: sessionID, run: id, mode: id.flatMap { modes[$0] } ?? mode,
            kind: kind, evidence: String(evidence.prefix(80)), device: device.map { String($0.prefix(256)) }, slot: slot,
            scoreSeconds: position, measure: beat?.measure, beat: beat?.beat, meter: beat?.meter, fields: bounded)

        let interval = Int(max(0, now - start) / limits.windowSeconds)
        if currentWindow?.interval != interval {
            if let previous = currentWindow {
                if completedWindows.count == 8 { completedWindows.removeFirst(); healthValue.windowDrops += 1 }
                completedWindows.append(previous)
            }
            windowSequence += 1
            currentWindow = SessionMinuteWindow(interval: interval, sequence: windowSequence, firstWall: wall, firstUptime: now)
        }
        currentWindow?.observe(kind: kind, slot: slot, wall: wall, uptime: now, score: position, fields: bounded)
        // Repetitive datagrams contribute to the time window even when their detailed
        // row is sampled. Keep a first detailed observation per kind/slot per 5 seconds.
        let sampleSlot = slot.flatMap { (1...DeviceAssignmentRegistry.capacity).contains($0) ? $0 : nil } ?? 0
        let repetitive = Self.sampledNetworkKinds.contains(kind)
        let previous = repetitive ? sampledNetworkTimes[sampleSlot]?[kind] : nil
        if let previous, now - previous < 5 { sampledNetworkRepeats += 1 }
        else {
            if repetitive { sampledNetworkTimes[sampleSlot, default: [:]][kind] = now }
            if pending.count < limits.pending { pending.append(event) }
            else { queueDrops += 1; healthValue.dropped += 1 }
        }
        if isReceipt, let id {
            if modes[id] != nil && pendingReceipts.count < limits.receiptPending { pendingReceipts.append(event) }
            else { healthValue.receiptDrops += 1 }
        }
        let enqueue = !scheduled
        scheduled = true
        lock.unlock()
        if enqueue { writer.asyncAfter(deadline: .now() + limits.flushDelay) { [weak self] in self?.drain() } }
    }
    /// Completion occurs on the writer queue. Callers must never wait synchronously on the UI/audio path.
    func flush(completion: @escaping @Sendable () -> Void = {}) {
        writer.async { [self] in drain(forceSummary: true); completion() }
    }
    func close(completion: @escaping @Sendable () -> Void = {}) {
        record("session.close")
        flush(completion: completion)
    }
    func export(to destination: URL, completion: @escaping @Sendable (String?) -> Void) {
        lock.lock()
        guard !exporting else { lock.unlock(); completion("A session export is already in progress."); return }
        exporting = true
        lock.unlock()
        writer.async { [self] in
            drain(forceSummary: true)
            // Stage a consistent local copy. A slow external drive never owns the writer.
            // A single fixed staging folder per session also bounds interrupted exports.
            let staged = root.appendingPathComponent("export-\(sessionID)")
            do {
                if FileManager.default.fileExists(atPath: staged.path) { try FileManager.default.removeItem(at: staged) }
                try FileManager.default.copyItem(at: folder, to: staged)
            } catch {
                try? FileManager.default.removeItem(at: staged)
                finishExport()
                completion("Export staging failed (\((error as NSError).domain):\((error as NSError).code)).")
                return
            }
            exporter.async { [self] in
                defer { try? FileManager.default.removeItem(at: staged); finishExport() }
                do { try FileManager.default.copyItem(at: staged, to: destination); completion(nil) }
                catch { completion("Export failed (\((error as NSError).domain):\((error as NSError).code)).") }
            }
        }
    }
    private func finishExport() {
        lock.lock(); exporting = false; lock.unlock()
    }
    func closeAndFlush(timeout: Double = 2) async -> Bool {
        record("session.close")
        return await withCheckedContinuation { continuation in
            let gate = SessionFlushGate(continuation)
            flush { gate.finish(true) }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) { gate.finish(false) }
        }
    }
    private func prepare() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if limits.minimumFreeBytes > 0 {
            let free = (try fm.attributesOfFileSystem(forPath: root.path)[.systemFreeSize] as? NSNumber)?.int64Value ?? 0
            guard free >= limits.minimumFreeBytes else { throw NSError(domain: "SessionRecorder", code: 1) }
        }
        if !initialized {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            for name in ["attempts", "timeline"] {
                try fm.createDirectory(at: folder.appendingPathComponent(name), withIntermediateDirectories: true,
                                       attributes: [.posixPermissions: 0o700])
            }
            let old = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.creationDateKey, .isDirectoryKey])
                .filter { $0.lastPathComponent.hasPrefix("session-") && $0.lastPathComponent != folder.lastPathComponent && (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
                .sorted { ((try? $0.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast) > ((try? $1.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast) }
            for url in old.dropFirst(max(0, limits.sessions - 1)) {
                try fm.removeItem(at: url)
                let previousStage = root.appendingPathComponent("export-" + url.lastPathComponent.dropFirst("session-".count))
                if fm.fileExists(atPath: previousStage.path) { try fm.removeItem(at: previousStage) }
            }
            initialized = true
        }
        if handle == nil { try rotate() }
    }
    private func rotate() throws {
        try handle?.synchronize(); try handle?.close()
        let url = folder.appendingPathComponent(String(format: "events-%02d.jsonl", segment % max(1, limits.segments)))
        try Data().write(to: url, options: .atomic)
        handle = try FileHandle(forWritingTo: url)
        bytes = 0; if segment > 0 { rotations += 1 }; segment += 1
    }
    private func alias(_ raw: String) -> String {
        if let existing = aliases[raw] { return existing }
        guard aliases.count < 512 else { return "device-overflow" }
        let label = String(format: "D%03d", aliases.count + 1); aliases[raw] = label; return label
    }
    private func drain(forceSummary: Bool = false) {
        let now = uptime()
        lock.lock()
        let batch = pending
        pending = []
        let receipts = pendingReceipts
        pendingReceipts = []
        var windows = completedWindows
        completedWindows = []
        if forceSummary || now - lastWindowWrite >= 2, let currentWindow {
            windows.append(currentWindow)
            lastWindowWrite = now
        }
        scheduled = false
        lock.unlock()
        guard !batch.isEmpty || !receipts.isEmpty || !windows.isEmpty || forceSummary else { return }
        var receiptCompleted = 0
        var windowCompleted = 0
        var completed = 0
        do {
            guard now >= nextRetry else { throw NSError(domain: "SessionRecorder", code: 2) }
            try prepare()
            let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
            // One open handle and sync per touched attempt per batch. A late Stop
            // completion for A can arrive after B begins; both append to their own UUID.
            var receiptHandles: [String: FileHandle] = [:]
            defer { for file in receiptHandles.values { try? file.close() } }
            for var event in receipts {
                if let raw = event.device { event.device = alias(raw) }
                try writeReceipt(event, encoder: encoder, handles: &receiptHandles)
                receiptCompleted += 1
            }
            for file in receiptHandles.values { try file.synchronize() }
            for window in windows {
                let data = try encoder.encode(window)
                guard data.count <= 640 * 1024 else { throw NSError(domain: "TimelineBudget", code: 1) }
                let url = folder.appendingPathComponent("timeline/minute-\(window.sequence % limits.windows).json")
                try data.write(to: url, options: .atomic)
                windowCompleted += 1
            }
            for var event in batch {
                if let raw = event.device { event.device = alias(raw) }
                let data = try encoder.encode(event) + Data([10])
                if bytes + data.count > limits.segmentBytes { try rotate() }
                try handle?.write(contentsOf: data); bytes += data.count; written += 1; completed += 1
                if counts.count < 256 || counts[event.kind] != nil { counts[event.kind, default: 0] += 1 }
                if let run = event.run, runs.count < 128 || runs[run] != nil {
                    var summary = runs[run] ?? ["mode":event.mode,"firstWallUnixSeconds":String(event.wallUnixSeconds)]
                    summary["lastEvent"] = event.kind
                    if event.kind.hasPrefix("transport.") || event.kind.hasPrefix("ensemble.") { summary["lastTransportEvent"] = event.kind }
                    summary["lastScoreSeconds"] = String(event.scoreSeconds)
                    summary["lastWallUnixSeconds"] = String(event.wallUnixSeconds)
                    summary["events"] = String((Int(summary["events"] ?? "0") ?? 0) + 1)
                    runs[run] = summary
                }
                if let device = event.device {
                    var info = deviceSummaries[device] ?? [:]
                    for (key,value) in event.fields where (key.hasPrefix("metadata.") || key.hasPrefix("assignment.")) && (info[key] != nil || info.count < 96) { info[key] = value }
                    let countKey = "eventCount." + event.kind
                    if info.count < 96 || info[countKey] != nil { info[countKey] = String((Int(info[countKey] ?? "0") ?? 0) + 1) }
                    for key in ["clockAgeSeconds", "clockOffsetMs", "clockUncertaintyMs", "heartbeatAgeSeconds", "torchStatus", "torchLevel", "audioActive", "stopped", "ackObservedDelayMs", "lateRelativeToCommandTimeout"] {
                        if let value = event.fields[key] { info["latest." + key] = value }
                    }
                    info["lastEvent"] = event.kind; info["lastSlot"] = event.slot.map(String.init) ?? "unavailable"
                    deviceSummaries[device] = info
                    if let rtt = event.fields["rttMs"].flatMap(Double.init), rtt.isFinite, rtt >= 0 {
                        var stats = rttStats[device] ?? (0,0,0,0)
                        if let last = lastRTT[device] { stats.deltaSum += abs(rtt-last) }
                        stats.n += 1; stats.sum += rtt; stats.maximum = max(stats.maximum,rtt)
                        lastRTT[device] = rtt; rttStats[device] = stats
                    }
                }
            }
            if forceSummary || now - lastSummary >= 2 {
                try handle?.synchronize()
                try writeSummary(); lastSummary = now
            }
            lock.lock(); healthValue.error = nil; healthValue.written = written; healthValue.rotations = rotations; lock.unlock()
        } catch {
            // A failed or partial batch may be missing: never report complete diagnostics.
            droppedIO += batch.count - completed
            lock.lock(); healthValue.dropped += batch.count - completed
            healthValue.receiptDrops += receipts.count - receiptCompleted
            healthValue.windowDrops += windows.count - windowCompleted
            healthValue.error = "Recording incomplete: disk unavailable/full or write failed (\((error as NSError).domain):\((error as NSError).code)). Retry in 5 seconds."
            lock.unlock()
            if now >= nextRetry { nextRetry = now + 5 }
            try? handle?.close(); handle = nil
        }
    }
    private func writeReceipt(_ event: Event, encoder: JSONEncoder, handles: inout [String: FileHandle]) throws {
        guard let run = event.run else { return }
        let directory = folder.appendingPathComponent("attempts")
        let url = directory.appendingPathComponent("\(run).jsonl")
        if event.kind == "transport.start_attempt", receiptSizes[run] == nil {
            if receiptOrder.count >= limits.attempts {
                let old = receiptOrder[0]
                if let finished = handles.removeValue(forKey: old) { try finished.synchronize(); try finished.close() }
                try FileManager.default.removeItem(at: directory.appendingPathComponent("\(old).jsonl"))
                receiptOrder.removeFirst()
                receiptSizes.removeValue(forKey: old)
            }
            try Data().write(to: url, options: .atomic)
            receiptOrder.append(run)
            receiptSizes[run] = 0
        }
        let data = try encoder.encode(event) + Data([10])
        guard let size = receiptSizes[run], size + data.count <= limits.receiptBytes else {
            lock.lock(); healthValue.receiptDrops += 1; lock.unlock()
            return
        }
        let file: FileHandle
        if let open = handles[run] { file = open }
        else {
            file = try FileHandle(forWritingTo: url)
            handles[run] = file
            try file.seekToEnd()
        }
        try file.write(contentsOf: data)
        receiptSizes[run] = size + data.count
    }

    private func writeSummary() throws {
        var devices = deviceSummaries
        for (device, s) in rttStats {
            devices[device, default: [:]]["clockRTT.samples"] = String(s.n)
            devices[device, default: [:]]["clockRTT.meanMs"] = String(s.sum / Double(s.n))
            devices[device, default: [:]]["clockRTT.maxMs"] = String(s.maximum)
            devices[device, default: [:]]["clockRTT.meanSuccessiveAbsoluteDeltaMs"] = s.n > 1 ? String(s.deltaSum / Double(s.n-1)) : "unavailable: fewer than two samples"
        }
        lock.lock()
        let rawDropped = queueDrops + droppedIO
        let sampled = sampledNetworkRepeats
        let receiptDrops = healthValue.receiptDrops
        let windowDrops = healthValue.windowDrops
        lock.unlock()
        let value: [String: Any] = ["schema":"flashlights-performance-session-2","session":sessionID,
            "updatedAtUnixSeconds":Date().timeIntervalSince1970,"eventsWritten":written,"eventsDropped":rawDropped,"repeatedNetworkRowsSampledOut":sampled,
            "attemptReceiptDrops":receiptDrops,"timelineWriteDrops":windowDrops,
            "attemptsRetained":receiptOrder,"maxAttempts":limits.attempts,"maxBytesPerReceipt":limits.receiptBytes,
            "timelineWindowSeconds":limits.windowSeconds,"maxTimelineWindows":limits.windows,
            "rotations":rotations,"retainedSegments":limits.segments,"segmentByteLimit":limits.segmentBytes,
            "eventCounts":counts,"runs":runs,"devices":devices,
            "limitations":["Controller-observed and device-reported evidence only; no physical sound/light onset measurement.",
                "Clock RTT is network calibration round trip, not audio latency. Jitter is mean absolute successive RTT change.",
                "ACK observation delay includes device work and controller polling; it is not wire RTT.",
                "Clock uncertainty and physical output latency unavailable unless explicitly reported; no inferred specs.",
                "events-*.jsonl is recent packet detail. timeline contains per-minute slot observations across rotation; attempts contains independent Play receipts. Raw event drops, timeline write drops and receipt drops are reported separately.",
                "Incremental JSONL survives process crashes except unflushed tail; last partial line can be ignored. A session without session.close may be interrupted.",
                "Summaries retain at most 128 runs and 512 pseudonymous devices; see the retained timeline and individual attempt receipts for coverage."]]
        let data = try JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted,.sortedKeys])
        try data.write(to: folder.appendingPathComponent("summary.json"), options: .atomic)
    }
}

/// A minute covers at most 75 technical slots plus unassigned traffic. All ingress updates
/// these counters before detailed-event queue admission. A flood can increase counts
/// but cannot consume additional files or push a different slot out of the window.
private struct SessionMinuteWindow: Codable {
    let interval: Int
    let sequence: Int
    let firstWall: Double
    let firstUptime: Double
    var lastWall = 0.0
    var lastUptime = 0.0
    var observations = 0
    var counts: [String: Int] = [:]
    var slots: [Int: Slot] = [:]

    struct Slot: Codable {
        var observations = 0
        var firstScore: Double?
        var lastScore = 0.0
        var counts: [String: Int] = [:]
        var last: [String: String] = [:]
        struct Sample: Codable {
            let uptime: Double
            let kind: String
            let fields: [String: String]
        }
        var samples: [String: Sample] = [:]
        var minimumRTTMs: Double?
        var maximumRTTMs: Double?
        var audioActiveReports = 0
        var positiveTorchReports = 0
        var simultaneousAudioAndPositiveTorchReports = 0

        mutating func observe(kind: String, uptime: Double, score: Double, fields: [String: String]) {
            observations += 1
            if firstScore == nil { firstScore = score }
            lastScore = score
            // Fixed wire categories and bounded application event kinds. Preserve a total
            // even if unexpected code begins producing many distinct kinds.
            let key = counts[kind] != nil || counts.count < 55 ? kind : "other"
            counts[key, default: 0] += 1
            for name in ["phase", "online", "selected", "clockAgeSeconds", "clockRTTMs", "calibrationEligible",
                         "metadata.clockReady", "metadata.beatStarted", "assignment.row", "assignment.column",
                         "audioActive", "torchStatus", "torchLevel", "stopped", "networkIssue"] {
                if let value = fields[name] { last[name] = String(value.prefix(40)) }
            }
            if let rtt = fields["rttMs"].flatMap(Double.init), rtt.isFinite {
                minimumRTTMs = min(minimumRTTMs ?? rtt, rtt)
                maximumRTTMs = max(maximumRTTMs ?? rtt, rtt)
            }
            // Independent detailed samples, retained for every occupied minute even after
            // the raw event journal wraps. Preserve repeat counts and explicit categories.
            let keys: [String]
            switch kind {
            case "command.sent": keys = ["action", "cue", "timeoutSeconds", "transmission"]
            case "command.acceptance_observed", "command.rejected": keys = ["action", "cue", "status", "rejectionCategory"]
            case "command.ack_timeout": keys = ["action", "cue", "timeoutSeconds", "transmissions"]
            case "device.preparation_error": keys = ["domain", "code"]
            case "device.state", "device.disconnected", "device.reconnected": keys = ["phase", "selected", "online"]
            case "device.output_report": keys = ["audioActive", "torchLevel", "torchStatus", "stopped"]
            case "clock.sample": keys = ["rttMs", "filteredOffsetMs", "calibrationEligible"]
            case "network.sendFailed": keys = ["route", "networkIssue"]
            case "network.helloReceived", "device.assignment_conflict": keys = ["reason"]
            default: keys = []
            }
            if !keys.isEmpty {
                var values: [String: String] = [:]
                for key in keys { if let value = fields[key] { values[key] = String(value.prefix(64)) } }
                samples[kind] = Sample(uptime: uptime, kind: kind, fields: values)
            }
            let audio = fields["audioActive"] == "true"
            let torch = (fields["torchLevel"].flatMap(Double.init) ?? 0) > 0
            if audio { audioActiveReports += 1 }
            if torch { positiveTorchReports += 1 }
            if audio && torch { simultaneousAudioAndPositiveTorchReports += 1 }
        }
    }

    mutating func observe(kind: String, slot: Int?, wall: Double, uptime: Double, score: Double, fields: [String: String]) {
        lastWall = wall
        lastUptime = uptime
        observations += 1
        let key = counts[kind] != nil || counts.count < 96 ? kind : "other"
        counts[key, default: 0] += 1
        let number = slot.flatMap { (1...DeviceAssignmentRegistry.capacity).contains($0) ? $0 : nil } ?? 0
        slots[number, default: Slot()].observe(kind: key, uptime: uptime, score: score, fields: fields)
    }
}

private final class SessionFlushGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Bool, Never>?
    init(_ continuation: CheckedContinuation<Bool, Never>) { self.continuation = continuation }
    func finish(_ result: Bool) {
        lock.lock(); let value = continuation; continuation = nil; lock.unlock()
        value?.resume(returning: result)
    }
}
