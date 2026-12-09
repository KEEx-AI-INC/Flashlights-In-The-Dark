import Foundation
import Combine
import OSLog
import AppKit

/// Control authority is separate from a decorated/localized status message.
/// Only the current request may suppress its own silent setup STOP.
enum LiveTapStopCause: Equatable {
    case ordinary
    case preparationReset(UUID)
}

/// Owns only explicitly prepared, currently admitted participants. No automatic
/// audible join/replay. Silent preparation may replace a failed connection within
/// its original deadline; an active Mac remains independent of remote failures.
@MainActor final class LiveTapFlockCoordinator: ObservableObject {
    @Published private(set) var status = "Local output only. Prepare the admitted flock explicitly to include phones."
    @Published private(set) var preparing = false
    @Published private(set) var sessions: [Int: FlockPhoneSession] = [:]
    @Published private(set) var readyCount = 0
    private weak var console: ConsoleState?
    private weak var local: LocalPracticeState?
    private var generation = UUID()
    private var peerRefresh: (id: UUID, timer: Timer)?
    private var task: Task<Void, Never>?
    private var stopping = false
    private var preparationTimeout: Task<Void, Never>?
    private var openingPreparationRequest: UUID?
    private var preparationSessionID: UUID?
    private var preparationRoster: Set<Int>?
    private let preparationTimeoutSeconds: Double
    init(preparationTimeoutSeconds: Double = 30) {
        precondition(preparationTimeoutSeconds > 0 && preparationTimeoutSeconds.isFinite)
        self.preparationTimeoutSeconds = preparationTimeoutSeconds
    }
    @Published private(set) var localRehearsal = false
    private let stopLog = Logger(subsystem: "KEEx.AI.FlashlightsInTheDark", category: "LiveTapStop")
    private var displayedPeerStatuses: [Int: String] = [:]
    private var selectedInterface = ""
    private var boundAddress = "0.0.0.0"
    var engaged: Bool { !sessions.isEmpty }
    struct Readiness {
        let required: Set<Int>
        let qualified: Set<Int>
        let blockers: [String]
        let permitted: Bool
    }
    func readiness(at time: Double, duringPreparation: Bool = false) -> Readiness {
        guard let console else { return .init(required: [], qualified: [], blockers: ["Controller unavailable"], permitted: false) }
        let required = (preparationRoster ?? Set(console.liveTapStartingSlots)).union(sessions.keys)
        var qualified = Set<Int>(), blockers: [String] = []
        for slot in required.sorted() {
            guard let peer = sessions[slot] else { blockers.append("Phone \(slot): not connected/prepared"); continue }
            guard UUID(uuidString: console.showSessionId) == peer.offer.sessionID,
                  let current = try? console.liveTapAssignment(slot: slot), current == peer.assignment else {
                blockers.append("Phone \(slot): current session or admission needs verification"); continue
            }
            guard peer.performanceReady(at: time) else {
                blockers.append("Phone \(slot): \(peer.prepared && !peer.stopped ? "clock qualification expired" : peer.status)"); continue
            }
            qualified.insert(slot)
        }
        let stopped = stopping || console.panicLatched || console.isChangingSession
        if stopped { blockers.insert("STOP active; prepare a fresh performance", at: 0) }
        if required.isEmpty { blockers.append("No included phones are prepared") }
        return .init(required: required, qualified: qualified, blockers: blockers,
                     permitted: LiveTapStartReadinessGate.permits(required: required, qualified: qualified, stopped: stopped, preparing: preparing && !duringPreparation))
    }
    var allReady: Bool { readiness(at: local?.now ?? ProcessInfo.processInfo.systemUptime).permitted }

    var canEditPhoneMix: Bool {
        guard let local, let console else { return false }
        return PhoneMixerPolicy.canEditLiveTap(stopped: local.core.phase == .stopped,
            preparing: preparing || local.preparing || local.jointPreparationPending,
            stopping: local.stopping, localPrepared: local.local.prepared,
            peerActive: sessions.values.contains { !$0.stopped }, changingSession: console.isChangingSession)
    }

    func attach(console: ConsoleState, local: LocalPracticeState) {
        self.console = console; self.local = local
        console.liveTapMixEditAllowed = { [weak self] in self?.canEditPhoneMix == true }
        local.networkControl = { [weak self] core, output, time in self?.control(core: core, output: output, at: time) ?? true }
        local.networkStop = { [weak self] cause, reason, _ in
            guard let self else { return }
            if case let .preparationReset(request) = cause,
               request == self.generation, request == self.openingPreparationRequest,
               self.preparing, self.sessions.isEmpty, self.local?.core.phase == .stopped {
                return
            }
            self.stop(reason)
        }
    }

    private func startPeerRefreshIfNeeded() {
        guard peerRefresh == nil else { return }
        let id = UUID()
        let timer = Timer(timeInterval: 0.100, repeats: true) { [weak self] tick in
            guard self != nil else {
                tick.invalidate()
                return
            }
            Task { @MainActor [weak self] in
                guard let self, self.peerRefresh?.id == id else { return }
                self.refresh()
            }
        }
        peerRefresh = (id, timer)
        RunLoop.main.add(timer, forMode: .common)
    }

    /// One explicit operator action owns discovery/admission, phone native READY,
    /// and silent Mac preparation. It never starts count-in or musical output.
    func prepare() {
        guard let console, let local else { status = "Controller unavailable"; return }
        guard local.core.phase == .stopped, !local.preparing, !local.stopping, !preparing else {
            status = "Stop and wait for native confirmation before preparing."; return
        }
        guard local.canPrepare else { status = "Choose an available Mac stereo output in Mix before preparing."; return }
        guard !console.isChangingSession else { status = "Network session change in progress; wait for completion."; return }
        disconnect(); localRehearsal = false
        let request = UUID(); generation = request; preparing = true; local.jointPreparationPending = true
        status = "Discovering included phones and qualifying assignment/clock…"
        let timeout = preparationTimeoutSeconds
        preparationTimeout = Task { @MainActor [weak self] in
            do { try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000)) } catch { return }
            guard let self, self.generation == request, self.preparing else { return }
            self.fail("Preparation timed out after \(timeout)s. " + self.status + " No playback started.")
        }
        task = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                self.openingPreparationRequest = request
                let sessionReady = await console.ensureLiveTapPreparationSession(request: request)
                guard self.generation == request else { return }
                self.preparationSessionID = UUID(uuidString: console.showSessionId)
                self.openingPreparationRequest = nil
                guard sessionReady, let sessionID = UUID(uuidString: console.showSessionId) else {
                    self.fail("Network session could not start. " + console.latestNetworkFailure); return
                }
                while local.stopping {
                    try Task.checkCancellation()
                    guard self.generation == request else { return }
                    self.status = "Waiting for native STOP confirmation before preparation…"
                    try await Task.sleep(nanoseconds: 100_000_000)
                }
                var assignments: [FlockAssignment] = []
                // Discovery and clock warm-up are retried inside this one request.
                // STOP, a new session or the deadline cancels it, not restarts it.
                while assignments.isEmpty {
                    try Task.checkCancellation()
                    guard self.generation == request, UUID(uuidString: console.showSessionId) == sessionID,
                          !console.panicLatched, !console.isChangingSession else { throw CancellationError() }
                    let slots = console.liveTapStartingSlots
                    if slots.isEmpty {
                        self.status = "No included phone discovered yet. Keep the named phone open; waiting up to 30s."
                    } else {
                        do { assignments = try slots.map { try console.liveTapAssignment(slot: $0) } }
                        catch { self.status = "Waiting for admission: " + error.localizedDescription }
                    }
                    if assignments.isEmpty { try await Task.sleep(nanoseconds: 200_000_000) }
                }
                guard let address = FlockTCPTransport.localIPv4(interface: console.selectedPerformanceInterface) else {
                    throw NSError(domain: "LiveTap", code: 1, userInfo: [NSLocalizedDescriptionKey: "Selected performance interface has no IPv4 address"])
                }
                self.selectedInterface = console.selectedPerformanceInterface; self.boundAddress = address
                @MainActor func admit(_ assignment: FlockAssignment) async throws {
                    try Task.checkCancellation()
                    guard self.generation == request else { throw CancellationError() }
                    let slot = assignment.identity.slot
                    let offer = FlockAdmissionOffer(sessionID: sessionID, offerID: UUID(), identity: assignment.identity,
                        port: FlockWireContract.port + UInt16(slot), contentManifestSHA256: assignment.contentManifestSHA256)
                    try offer.validate()
                    let peer = FlockPhoneSession(offer: offer, assignment: assignment)
                    peer.bindAddress = address
                    self.installPeer(peer, slot: slot)
                    local.phonesEngaged = true; local.core.cancelLocator()
                    peer.listen()
                    for _ in 0..<100 {
                        try Task.checkCancellation()
                        guard self.generation == request else { throw CancellationError() }
                        if peer.listenerReady || peer.stopped { break }
                        try await Task.sleep(nanoseconds: 20_000_000)
                    }
                    guard peer.listenerReady, !peer.stopped else { throw NSError(domain: "LiveTap", code: 1, userInfo: [NSLocalizedDescriptionKey: "Phone listener could not start"]) }
                    try await console.sendLiveTapOffer(offer)
                }
                for assignment in assignments { try await admit(assignment) }
                var lastRetryAt = local.now
                while !self.readiness(at: local.now, duringPreparation: true).permitted {
                    // A fresh invitation can recover silent preparation. It never
                    // renews the request deadline, starts sound, or follows STOP.
                    if local.now - lastRetryAt >= 0.5 {
                        lastRetryAt = local.now
                        for slot in self.sessions.keys.sorted() {
                            guard self.sessions[slot]?.stopped == true else { continue }
                            let assignment = try console.liveTapAssignment(slot: slot)
                            self.sessions[slot]?.disconnect()
                            try await admit(assignment)
                        }
                    }
                    // A phone appearing during qualification joins this same
                    // bounded request. Never fabricate readiness for it.
                    for slot in console.liveTapStartingSlots where self.sessions[slot] == nil {
                        if let assignment = try? console.liveTapAssignment(slot: slot) { try await admit(assignment) }
                    }
                    try Task.checkCancellation()
                    guard self.generation == request else { throw CancellationError() }
                    if self.readiness(at: local.now, duringPreparation: true).permitted { break }
                    self.status = "Waiting for native phone readiness: " + self.readiness(at: local.now, duringPreparation: true).blockers.joined(separator: " · ")
                    try await Task.sleep(nanoseconds: 100_000_000)
                }
                guard self.generation == request else { return }
                self.preparationRoster = Set(self.sessions.keys)
                self.status = "\(self.sessions.count) included phones ready; preparing Mac silently. Later arrivals stay silent until next Prepare."
                local.prepare { [weak self] in
                    guard let self, self.generation == request, self.preparing else { return false }
                    return self.readiness(at: local.now, duringPreparation: true).permitted
                }
                while local.preparing {
                    try Task.checkCancellation()
                    guard self.generation == request else { return }
                    try await Task.sleep(nanoseconds: 100_000_000)
                }
                guard self.generation == request else { return }
                guard local.core.phase == .armed, self.readiness(at: local.now, duringPreparation: true).permitted else {
                    self.fail("Preparation failed: " + local.error); return
                }
                self.preparing = false; local.completeJointPreparation()
                self.preparationTimeout?.cancel(); self.preparationTimeout = nil
                self.status = "Mac + \(self.sessions.count) included phones READY. Later arrivals stay silent until next Prepare. First deliberate Space starts count 1."
            } catch {
                guard self.generation == request else { return }
                self.fail("Preparation refused: " + error.localizedDescription)
            }
        }
    }
    func prepareLocalRehearsal() {
        guard let local, local.core.phase == .stopped, !local.preparing, !local.stopping, !preparing else { return }
        disconnect(); localRehearsal = true
        status = "Explicit Mac-only rehearsal. Phones excluded; Space remains deliberate."
        local.prepare()
    }
    func productionSessionChanged(_ id: String) {
        if preparationSessionID == UUID(uuidString: id) { preparationSessionID = nil; return }
        if preparing && openingPreparationRequest == generation { return }
        if local?.core.active == true { isolatePhones("Production session changed; Mac continues") }
        else { local?.stop("Production session changed") }
    }
    func transportInvalidated() {
        guard !localRehearsal else { return }
        if preparing && sessions.isEmpty {
            status = "Discovery route recovering; waiting for fresh identity and clock…"
            return
        }
        if engaged {
            if local?.core.active == true { status = "Discovery reconnecting · Mac and admitted phone audio continue" }
            else { fail("Discovery route changed; prepare a fresh run.") }
        }
    }
    private func control(core: LocalPracticeController, output: LocalPracticeOutput, at time: Double) -> Bool {
        if localRehearsal && sessions.isEmpty { return true }
        // Silent local ARM is allowed while phones verify/ARM. Only the first
        // genuine Space and subsequent sounding commands need joint readiness.
        if !core.active && !output.begin && output.start == nil && output.rate == nil && output.locator == nil && !output.tail && output.jointTail == nil { return true }
        // Once the Mac is sounding, a remote fault cannot revoke local playback.
        // Each receiver retains its own clock, lease and native-output guards.
        if core.active {
            for (slot, peer) in sessions where !peer.stopped {
                if !peer.control(core: core, output: output, at: time) {
                    phoneFailed(slot: slot, reason: peer.status)
                }
            }
            return true
        }
        let admission = readiness(at: time)
        guard admission.permitted else {
            fail("Performance not ready: " + admission.blockers.joined(separator: " · ")); return false
        }
        for peer in sessions.values {
            guard peer.control(core: core, output: output, at: time) else { fail(peer.status); return false }
        }
        return true
    }
    private func refresh() {
        guard !sessions.isEmpty, let console, let local else { return }
        if !stopping {
            guard console.selectedPerformanceInterface == selectedInterface,
                  FlockTCPTransport.localIPv4(interface: selectedInterface) == boundAddress else {
                if local.core.active {
                    status = "Network interrupted · Mac and running phones continue while reconnecting"
                } else { fail("Selected performance network changed or disappeared. Prepare a fresh run.") }
                return
            }
            for (slot, peer) in sessions {
                guard UUID(uuidString: console.showSessionId) == peer.offer.sessionID else {
                    fail("Production session changed. Prepare a fresh run."); return
                }
                do {
                    let current = try console.liveTapAssignment(slot: slot)
                    guard current == peer.assignment else {
                        fail("Admitted assignment or mix changed. Prepare a fresh run."); return
                    }
                } catch {
                    if preparing { status = "Waiting for admission: " + error.localizedDescription; continue }
                    if local.core.active {
                        // The admitted assignment is pinned for this run. A missing
                        // discovery reply does not revoke already-playing sound.
                        peer.refresh(core: local.core, at: local.now)
                        continue
                    }
                    fail("Admission revalidation: " + error.localizedDescription); return
                }
                peer.refresh(core: local.core, at: local.now)
            }
        }
        let count = sessions.values.filter { $0.performanceReady(at: local.now) }.count
        if readyCount != count { readyCount = count }
        let statuses = sessions.mapValues { $0.status }
        if displayedPeerStatuses != statuses {
            displayedPeerStatuses = statuses
            objectWillChange.send()
        }
    }
    func stop(_ reason: String = "Operator STOP") {
        guard !stopping else { return }
        stopLog.notice("STOP at=\(ProcessInfo.processInfo.systemUptime, privacy: .public) active=\(NSApp.isActive, privacy: .public) keyWindow=\(NSApp.keyWindow != nil, privacy: .public) reason=\(reason, privacy: .public)")
        let wasPreparing = preparing
        stopping = true; preparing = false; local?.jointPreparationPending = false
        preparationTimeout?.cancel(); preparationTimeout = nil
        task?.cancel(); task = nil; generation = UUID()
        openingPreparationRequest = nil; preparationSessionID = nil
        for peer in sessions.values { peer.stop(reason) }
        readyCount = 0
        if engaged || wasPreparing {
            status = "Preparation/playback stopped: " + reason + " Fresh preparation required; acoustic silence is not measured."
        }
    }
    private func fail(_ reason: String) {
        guard !stopping else { return } // Preserve the first terminal cause; later disconnects cannot replace it.
        NSLog("LIVE_TAP_MAC_FAILURE at=%.6f %@", ProcessInfo.processInfo.systemUptime, reason)
        if local?.core.active == true {
            isolatePhones(reason)
            return
        }
        stop(reason); status = reason
        local?.stop(reason)
    }
    /// Scope asynchronous peer failures to the exact invitation and request.
    func installPeer(_ peer: FlockPhoneSession, slot: Int) {
        let request = generation
        sessions[slot] = peer
        startPeerRefreshIfNeeded()
        peer.onJointStop = { [weak self, weak peer] in
            guard let self, let peer, self.generation == request,
                  self.sessions[slot] === peer else { return }
            self.phoneFailed(slot: slot, reason: peer.status)
        }
    }
    /// A failed receiver is silent while the independent Mac timeline continues.
    private func phoneFailed(slot: Int, reason: String) {
        guard !stopping else { return }
        if preparing {
            status = "Phone \(slot) connection interrupted; retrying silent preparation within the original deadline. " + reason
            return
        }
        if local?.core.active == true {
            sessions[slot]?.stop(reason)
            status = "Phone \(slot) unavailable; Mac continues. " + reason
            readyCount = sessions.values.filter { $0.performanceReady(at: local?.now ?? 0) }.count
        } else { fail(reason) }
    }
    private func isolatePhones(_ reason: String) {
        for peer in sessions.values { peer.stop(reason) }
        readyCount = 0
        status = "Mac continues; phones unavailable. " + reason
        // Keep joint timing mode until the run ends: changing it mid-run would
        // alter the already-committed trajectory and final-tail contract.
    }
    func disconnect() {
        stop("Explicit disconnect")
        peerRefresh?.timer.invalidate()
        peerRefresh = nil
        for peer in sessions.values { peer.disconnect() }
        sessions.removeAll(); preparationRoster = nil; local?.phonesEngaged = false; readyCount = 0; stopping = false
        status = "Local output only. No phones joined."
    }
}

/// Shared presentation/Space predicate; no implicit empty-flock fallback.
enum LiveTapStartReadinessGate {
    static func permits(required: Set<Int>, qualified: Set<Int>, stopped: Bool, preparing: Bool) -> Bool {
        !stopped && !preparing && !required.isEmpty && required == qualified
    }
}
