import Foundation
import CryptoKit
import Combine
import SwiftUI
import AppKit
import CoreAudio
import UniformTypeIdentifiers
import NIOPosix
//import Network   // auto-discovery removed
import Darwin           // for POSIXError & EHOSTDOWN
import OSCKit
import OSLog

/// Possible device statuses for build/run lifecycle
public enum DeviceStatus: String, Sendable {
    case clean = "Clean"
    case buildReady = "Build Ready"
    case buildFailed = "Build Failed"
    case runFailed = "Run Failed"
    case live = "Live"
    case lostConnection = "Lost Connection"
}
extension DeviceStatus {
    var color: Color {
        switch self {
        case .clean: return .secondary
        case .buildReady: return .blue
        case .buildFailed, .runFailed: return .red
        case .live: return .mint
        case .lostConnection: return .orange
        }
    }

}

public enum TriggerCueDeliveryState: String {
    case acked
    case pending
    case unavailable
}

public struct TriggerCueSlotStatus: Identifiable {
    public let slot: Int
    public let staff: LightStaff?
    public let seatNumber: Int?
    public let sentAt: Date
    public let lastAckAt: Date?
    public let lastHelloAt: Date?
    public let failureReason: String?

    public var id: Int { slot }

    public var state: TriggerCueDeliveryState {
        if let lastAckAt, lastAckAt >= sentAt {
            return .acked
        }
        if failureReason != nil {
            return .unavailable
        }
        return .pending
    }

    public var latencyMs: Int? {
        guard let lastAckAt, lastAckAt >= sentAt else { return nil }
        return Int((lastAckAt.timeIntervalSince(sentAt) * 1000).rounded())
    }

    public var staffLabel: String {
        staff?.label ?? "Unmapped"
    }

    public var seatLabel: String {
        if let seatNumber {
            return "Seat \(seatNumber)"
        }
        return "Slot \(slot)"
    }
}

public struct TriggerCueSnapshot {
    public let eventId: Int
    public let measureText: String
    public let beatText: String
    public let componentMode: EventTrigger.ComponentMode
    public let sentAt: Date
    public let slotStatuses: [TriggerCueSlotStatus]

    public var targetedCount: Int { slotStatuses.count }
    public var ackedCount: Int { slotStatuses.filter { $0.state == .acked }.count }
    public var pendingCount: Int { slotStatuses.filter { $0.state == .pending }.count }
    public var unavailableCount: Int { slotStatuses.filter { $0.state == .unavailable }.count }

    public var headline: String {
        "TP\(eventId) • M\(measureText) • \(beatText)"
    }

    public var componentSummary: String {
        switch componentMode {
        case .all:
            return "Audio + Lights"
        case .audioOnly:
            return "Audio only"
        case .lightingOnly:
            return "Lights only"
        }
    }

    public var deliverySummary: String {
        "\(ackedCount)/\(targetedCount) acked"
    }

    public func statuses(for staff: LightStaff) -> [TriggerCueSlotStatus] {
        slotStatuses
            .filter { $0.staff == staff }
            .sorted { lhs, rhs in
                let leftSeat = lhs.seatNumber ?? .max
                let rightSeat = rhs.seatNumber ?? .max
                if leftSeat != rightSeat {
                    return leftSeat < rightSeat
                }
                return lhs.slot < rhs.slot
            }
    }
}

private struct TriggerCueContext {
    let eventId: Int
    let measureText: String
    let beatText: String
    let componentMode: EventTrigger.ComponentMode
    let sentAt: Date
    let targetSlots: [Int]
    let failuresBySlot: [Int: String]
    let identitiesBySlot: [Int: CueIdentity]
    let startAtMs: Double
    let intensityScale: Double
}

public struct TriggerValidationResult: Identifiable {
    public let sessionScope: String
    public let eventId: Int
    public let measureText: String
    public let beatText: String
    public let componentMode: EventTrigger.ComponentMode
    public let sentAt: Date
    public let ackedCount: Int
    public let pendingCount: Int
    public let unavailableCount: Int
    public let slotStatuses: [TriggerCueSlotStatus]

    public var id: Int { eventId }

    public var headline: String {
        "TP\(eventId) • M\(measureText) • \(beatText)"
    }
}

public struct SlotSyncCalibration {
    public let slot: Int
    public let offsetMs: Double
    public let rttMs: Double
    public let updatedAt: Date
}

// Shared slot mapping data model for console
private struct ConsoleSlotInfo: Codable {
    let ip: String
    let udid: String
    let name: String
}


@MainActor
public final class ConsoleState: ObservableObject, Sendable {
    private let networkingAllowed: Bool
    private let diagnostics = NetworkDiagnostics()
    private lazy var broadcasterTask: Task<OscBroadcaster, Error> = Task {
        guard networkingAllowed else { throw CancellationError() }
        return try await OscBroadcaster(diagnostics: diagnostics)
    }
    // Track ongoing run processes to monitor connection/state
    private var runProcesses: [Int: Process] = [:]
    private lazy var midi = MIDIManager(enabled: networkingAllowed)
    private let eventLoader = EventRecipeLoader()
    private let showProfileLoader = ShowProfileLoader()
    private let primerAudioEngine = PrimerToneAudioEngine()
    /// Base offset so MIDI note 1 corresponds to device 1
    private let midiNoteOffset = 0
    private let allInputsLabel = "All MIDI Inputs"

    // MIDI device lists and selections
    @Published public var midiInputNames: [String] = []
    @Published public var midiOutputNames: [String] = []
    @Published public var selectedMidiInput: String = "" {
        didSet {
            if selectedMidiInput == allInputsLabel {
                midi.connectAllInputs()
            } else {
                midi.connectInput(named: selectedMidiInput)
            }
        }
    }
    @Published public var selectedMidiOutput: String = "" {
        didSet { midi.connectOutput(named: selectedMidiOutput) }
    }
    @Published public var outputChannel: Int = 1 {
        didSet { midi.setChannel(outputChannel) }
    }
    /// Recent MIDI messages for debugging
    @Published public var midiLog: [String] = []
    @Published var stageLightEvent: EventRecipe?
    @Published var stageLightStart: Date?
    @Published var stageLightIntensity: Double = 1
    @Published var stageLightTargetSlots: Set<Int> = []
    @Published var phoneOutputStatus: [Int: PhoneOutputStatus] = [:]
    @Published var diagnosticSlot: Int?
    @Published var diagnosticBusy = false
    @Published var diagnosticMessage = "TEST is isolated from production readiness."
    private var diagnosticDeviceId: String?

    var beatSelectableSlots: [Int] {
        clientReadiness.values.filter { $0.sessionId == showSessionId &&
            Date().timeIntervalSince($0.receivedAt) <= 18 && !conflictingSlots.contains($0.slot)
        }.map(\.slot).sorted()
    }

    public var diagnosticSelectableSlots: [Int] {
        clientReadiness.values.filter {
            $0.sessionId == showSessionId && $0.diagnosticCapability == "test-output-1" &&
            !conflictingSlots.contains($0.slot) && phoneOutputStatus[$0.slot]?.isFresh(at: Date()) == true
        }.map(\.slot).sorted()
    }

    public func runDiagnostic(slot: Int, action: String, file: String = "") async {
        guard action != "primer" || primerPlaybackEnabled else {
            diagnosticMessage = "Primer playback disabled · no new primer attacks"
            return
        }
        let primerRevision = primerPlaybackRevision
        guard !isArmed, !panicLatched, !diagnosticBusy, !isChangingSession,
              diagnosticSelectableSlots.contains(slot), let readiness = clientReadiness[slot] else { return }
        if action == "enter" {
            guard diagnosticSlot == nil else { return }
            cancelPerformanceWork()
            diagnosticSlot = slot
            diagnosticDeviceId = readiness.deviceId
        }
        guard diagnosticSlot == slot, diagnosticDeviceId == readiness.deviceId else { return }
        diagnosticBusy = true
        defer { diagnosticBusy = false }
        let session = showSessionId
        diagnosticMessage = "TEST phone \(slot) · \(action == "enter" ? "preparing verified primer banks…" : action)"
        do {
            let broadcaster = try await broadcasterTask.value
            guard !panicLatched, diagnosticSlot == slot, session == showSessionId else { return }
            guard action != "primer" || (primerPlaybackEnabled && primerRevision == primerPlaybackRevision) else { return }
            let identity = try await broadcaster.sendDiagnostic(slot: slot, deviceId: readiness.deviceId, action: action, file: file)
            for _ in 0..<300 {
                guard !panicLatched, session == showSessionId, diagnosticSlot == slot else { return }
                if let (ack, _) = cueAcknowledgements[identity.cueId] {
                    guard ack.successful else { throw NSError(domain: "PhoneTEST", code: 1, userInfo: [NSLocalizedDescriptionKey: ack.detail.isEmpty ? "Phone rejected or failed its output operation." : ack.detail]) }
                    diagnosticMessage = "TEST phone \(slot) · \(action) accepted natively · verify sound/light physically"
                    return
                }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            throw NSError(domain: "PhoneTEST", code: 2, userInfo: [NSLocalizedDescriptionKey: "No successful phone acknowledgment within 30 seconds."])
        } catch {
            diagnosticMessage = "TEST failed: \(error.localizedDescription) · STOP latched"
            panicAllStop()
        }
    }
    private var primerPlaybackRevision = 0
    /// Gates new discrete primer attacks, not primers embedded in reference audio.
    /// Already dispatched four-second sounds finish; emergency STOP cancels outputs.
    @Published public var primerPlaybackEnabled = true {
        didSet {
            guard oldValue != primerPlaybackEnabled else { return }
            primerPlaybackRevision += 1
            prepareTask?.cancel()
            prepareTask = nil
            preparedEventId = nil
            preparedDeviceCount = 0
            isArmed = false
            preparationStatus = "Primer playback changed · Prepare again"
        }
    }
    @Published public var dryPrimerTones = false {
        didSet {
            if oldValue != dryPrimerTones {
                prepareTask?.cancel()
                prepareTask = nil
                preparedEventId = nil
                preparedDeviceCount = 0
                isArmed = false
                preparationStatus = "Primer bank changed · Prepare again"
            }
        }
    }
    @Published public var macAudioMonitoring = false {
        didSet { if !macAudioMonitoring { primerAudioEngine.stopAll() } }
    }

    // Event timeline & audio routing
    @Published public private(set) var eventRecipes: [EventRecipe] = [] {
        didSet {
            clampCurrentEventIndex()
        }
    }
    @Published public var currentEventIndex: Int = 0
    @Published public var lastTriggeredEventID: Int?
    @Published public private(set) var lastTriggerCueSnapshot: TriggerCueSnapshot?
    @Published public var validationDwellMs: Int = 2200
    @Published public private(set) var isValidationRunning: Bool = false
    @Published public private(set) var validationCurrentEventID: Int?
    @Published public private(set) var validationResults: [TriggerValidationResult] = []
    @Published public private(set) var showProfileManifest: ShowProfileManifest?
    @Published public private(set) var activeShowProfile: ShowProfile?
    @Published public private(set) var audioOutputDevices: [AudioDeviceInfo] = []
    @Published public var selectedAudioDeviceID: UInt32 = 0 {
        didSet {
            guard selectedAudioDeviceID != oldValue else { return }
            if selectedAudioDeviceID == 0 {
                primerAudioEngine.setOutputDevice(nil)
            } else {
                primerAudioEngine.setOutputDevice(AudioDeviceID(selectedAudioDeviceID))
            }
        }
    }
    @Published public private(set) var eventLoadError: String?

    // Slots currently glowing for UI feedback
    @Published public var glowingSlots: Set<Int> = []
    /// Slots currently triggered via typing keyboard
    @Published public var triggeredSlots: Set<Int> = []

    /// Members for dynamic groups 1-9
    @Published public var groupMembers: [Int: [Int]] = [:] {
        didSet {
            guard !isApplyingGroupSanitization else { return }
            sanitizeGroupMembers()
        }
    }

    @Published var seatPlaybackConfigurations: [String: SeatPlaybackConfiguration] = {
        guard let data = UserDefaults.standard.data(forKey: "seatPlaybackConfigurations"),
              let saved = try? JSONDecoder().decode([String: SeatPlaybackConfiguration].self, from: data) else { return [:] }
        return saved
    }()

    func seatPlaybackConfiguration(_ seat: String) -> SeatPlaybackConfiguration {
        seatPlaybackConfigurations[seat] ?? SeatPlaybackConfiguration()
    }
    func saveSeatPlaybackConfiguration(_ seat: String, _ configuration: SeatPlaybackConfiguration) {
        var configuration = configuration
        configuration.audioOffsetMs = configuration.audioOffsetMs.isFinite ? min(2000, max(-2000, configuration.audioOffsetMs)) : 0
        configuration.lightOffsetMs = configuration.lightOffsetMs.isFinite ? min(2000, max(-2000, configuration.lightOffsetMs)) : 0
        seatPlaybackConfigurations[seat] = configuration
        if let data = try? JSONEncoder().encode(seatPlaybackConfigurations) {
            UserDefaults.standard.set(data, forKey: "seatPlaybackConfigurations")
        }
        beatPreparedPosition = nil
        beatTransportStatus = "Seat settings saved · Prepare again for routing, enable and timing changes."
    }
    @Published var phoneMutedComponents = Set(UserDefaults.standard.stringArray(forKey: "phoneMutedComponents") ?? [])
    @Published var phoneSoloedComponents = Set(UserDefaults.standard.stringArray(forKey: "phoneSoloedComponents") ?? [])
    func togglePhoneMute(_ id: String) {
        if !phoneMutedComponents.insert(id).inserted { phoneMutedComponents.remove(id) }
        UserDefaults.standard.set(Array(phoneMutedComponents), forKey: "phoneMutedComponents")
        phoneMixTask?.cancel(); phoneMixTask = Task { await applyPhoneMix() }
    }
    func togglePhoneSolo(_ id: String) {
        if !phoneSoloedComponents.insert(id).inserted { phoneSoloedComponents.remove(id) }
        UserDefaults.standard.set(Array(phoneSoloedComponents), forKey: "phoneSoloedComponents")
        phoneMixTask?.cancel(); phoneMixTask = Task { await applyPhoneMix() }
    }
    func phoneComponentLevel(_ id: String, fallback: Double) -> Double {
        MixerAudibility.allows(id, muted: phoneMutedComponents, soloed: phoneSoloedComponents) ? (phoneMixLevels[id] ?? fallback) : 0
    }
    private func phoneMixPayload(for slot: Int) throws -> String {
        let seat = seatPlaybackConfiguration(beatSeat(for: slot))
        let values: [String: Any] = ["action": "mix",
            "master": (phoneMixLevels["master"] ?? 1) * seat.master,
            "electronics": phoneComponentLevel("electronics", fallback: 1) * seat.electronics * regionGain("electronics", slot: slot),
            "primers": phoneComponentLevel("primers", fallback: 1) * seat.primers * regionGain("primers", slot: slot),
            "cantamus": phoneComponentLevel("cantamus", fallback: 0) * regionGain("cantamus", slot: slot),
            "metronome": phoneComponentLevel("metronome", fallback: 0) * regionGain("metronome", slot: slot),
            "strings": phoneComponentLevel("strings", fallback: 0) * regionGain("strings", slot: slot),
            "reference": phoneComponentLevel("reference", fallback: 0) * regionGain("reference", slot: slot)]
        return String(data: try JSONSerialization.data(withJSONObject: values), encoding: .utf8)!
    }

    @Published var phoneGroupLevels: [String: Double] = UserDefaults.standard.dictionary(forKey: "phoneGroupLevels") as? [String: Double] ?? [:]
    func setPhoneGroupLevel(_ key: String, value: Double) {
        phoneGroupLevels[key] = min(1, max(0, value))
        UserDefaults.standard.set(phoneGroupLevels, forKey: "phoneGroupLevels")
        phoneMixTask?.cancel()
        phoneMixTask = Task {
            do { try await Task.sleep(nanoseconds: 100_000_000) } catch { return }
            await applyPhoneMix()
        }
    }

    @Published var phoneRegionMutes: [String: Bool] = UserDefaults.standard.dictionary(forKey: "phoneRegionMutes") as? [String: Bool] ?? [:]
    func togglePhoneRegion(_ component: String, region: String) {
        let key = component + "." + region
        phoneRegionMutes[key] = !(phoneRegionMutes[key] ?? false)
        UserDefaults.standard.set(phoneRegionMutes, forKey: "phoneRegionMutes")
        phoneMixTask?.cancel()
        phoneMixTask = Task { await applyPhoneMix() }
    }
    private func regionGain(_ component: String, slot: Int) -> Double {
        guard let seat = beatSeatChoices.first(where: { $0.id == beatSeat(for: slot) }) else { return 0 }
        let region = seat.column <= 5 ? "L" : seat.column <= 10 ? "C" : "R"
        return phoneRegionMutes[component + "." + region] == true ? 0 : (phoneGroupLevels["master." + region] ?? 1) * (phoneGroupLevels[component + "." + region] ?? 1)
    }

    @Published var phoneMixLevels: [String: Double] = UserDefaults.standard.dictionary(forKey: "phoneMixLevels") as? [String: Double] ?? ["master": 1, "electronics": 1, "primers": 1]
    @Published var phoneMixStatus = "Select rehearsal phones to apply their mix."
    private var phoneMixTask: Task<Void, Never>?

    func setPhoneMixLevel(_ key: String, value: Double) {
        guard ["master", "electronics", "primers", "cantamus", "metronome", "reference", "strings"].contains(key), value.isFinite else { return }
        phoneMixLevels[key] = min(1, max(0, value))
        UserDefaults.standard.set(phoneMixLevels, forKey: "phoneMixLevels")
        phoneMixTask?.cancel()
        phoneMixTask = Task { @MainActor in
            do { try await Task.sleep(nanoseconds: 100_000_000) } catch { return }
            await applyPhoneMix()
        }
    }

    func applyPhoneMix() async {
        let slots = beatSelectedSlots.intersection(Set(ensembleOnlineSlots))
        guard !slots.isEmpty, !panicLatched else { phoneMixStatus = "Mix saved locally; waiting for online phones."; return }
        var failures: [Int] = []
        await withTaskGroup(of: Int?.self) { group in
            for slot in slots.sorted() {
                guard let ready = clientReadiness[slot], !conflictingSlots.contains(slot),
                      let payload = try? phoneMixPayload(for: slot) else { failures.append(slot); continue }
                group.addTask { @MainActor in
                    do { try await self.beatSend(slot: slot, device: ready.deviceId, payload: payload); return nil }
                    catch { return slot }
                }
            }
            for await failed in group { if let failed { failures.append(failed) } }
        }
        phoneMixStatus = failures.isEmpty ? "Mix acknowledged by \(slots.count) phones." : "Mix acknowledged by \(slots.count - failures.count); \(failures.count) unconfirmed. Saved levels will apply on recovery."
    }

    @Published var beatSelectedSlots: Set<Int> = []
    @Published var beatSeatOverrides: [Int: String] = [:]
    @Published var beatTransportStatus = "Select rehearsal phones, choose their singers, then Prepare at the playhead."
    @Published var beatTransportBusy = false
    @Published private(set) var beatPreparedPosition: Double?
    @Published private(set) var beatScheduledStart: (position: Double, unixMs: Double)?
    private var beatRunID: String?
    private var beatPreparedRequests: [Int: String] = [:]
    private var beatPinnedDevices: [Int: String] = [:]

    var beatSeatChoices: [PremiereSeat] { PremiereRosterStore().draft.seats.filter { !$0.name.isEmpty } }
    func beatSeat(for slot: Int) -> String {
        if let override = beatSeatOverrides[slot] { return override }
        if let assigned = PremiereRosterStore().approved?.seats.first(where: { $0.endpoint == slot }) { return assigned.id }
        guard let ready = clientReadiness[slot], let data = ready.singerProfile.data(using: .utf8),
              let profile = try? JSONSerialization.jsonObject(with: data) as? [String: String] else { return "" }
        return profile["seat"] ?? ""
    }
    private func beatRequest(slot: Int, position: Double, run: String, hash: String) throws -> String {
        guard let seat = beatSeatChoices.first(where: { $0.id == beatSeat(for: slot) }) else {
            throw NSError(domain: "Rehearsal", code: 1, userInfo: [NSLocalizedDescriptionKey: "Choose a singer for every selected phone."])
        }
        let config = seatPlaybackConfiguration(seat.id)
        let route = config.electronicsRoute == "default"
            ? (electronicsRouteOverrides[String(slot)] ?? (seat.column <= 5 ? "left" : seat.column <= 10 ? "stereo" : "right")) : config.electronicsRoute
        let value: [String: Any] = ["action":"prepare", "run":run, "hash":hash, "position":position,
            "seat":seat.id,"lane":config.smartphoneRole ?? seat.part,"route":route,"primers":primerPlaybackEnabled && config.primersEnabled,"dry":dryPrimerTones,
            "lights":config.lightsEnabled,"audioOffsetMs":config.audioOffsetMs,"lightOffsetMs":config.lightOffsetMs]
        return String(data: try JSONSerialization.data(withJSONObject:value,options:[.sortedKeys]),encoding:.utf8)!
    }
    struct EnsemblePhoneProgress {
        var phase: String
        var reason: String
        var signature: String = ""
        var device: String = ""
        var retryAt = Date.distantPast
        var failures = 0
    }
    @Published var ensemblePhones: [Int: EnsemblePhoneProgress] = [:]
    @Published var ensembleAutomaticallyIncludesOnline = true
    private var ensembleExcluded: Set<Int> = []
    private var ensembleTasks: [Int: Task<Void, Never>] = [:]
    private var ensembleGeneration = 0
    private var ensemblePosition = 0.0
    private var ensembleAnchor: (position: Double, uptime: Double)?
    private var ensembleTimer: Timer?
    private lazy var ensembleHash: String? = {
        guard let url = Bundle.main.url(forResource: "beat_transport", withExtension: "json"),
              let data = try? Data(contentsOf: url) else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }()
    private lazy var ensembleAndroidHash: String? = {
        guard let url = Bundle.main.url(forResource: "beat_transport_android", withExtension: "json"),
              let data = try? Data(contentsOf: url) else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }()
    private lazy var ensembleScore: MusicalPlaybackDocument? = {
        guard let url = Bundle.main.url(forResource: "musical_playback", withExtension: "json"),
              let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(MusicalPlaybackDocument.self, from: data)
    }()
    var ensembleOnlineSlots: [Int] {
        clientReadiness.values.filter { $0.sessionId == showSessionId && Date().timeIntervalSince($0.receivedAt) < 6 }.map(\.slot).sorted()
    }
    var ensembleReadyCount: Int { ensembleOnlineSlots.filter { ["Ready", "Playing"].contains(ensemblePhones[$0]?.phase ?? "") }.count }
    var ensemblePreparingCount: Int { ensembleOnlineSlots.filter { ["Preparing", "Joining"].contains(ensemblePhones[$0]?.phase ?? "") }.count }
    var ensembleAttentionCount: Int { ensembleOnlineSlots.count - ensembleReadyCount - ensemblePreparingCount }
    var ensembleAttentionSummary: String {
        ensembleOnlineSlots.filter { ensemblePhones[$0]?.phase == "Needs attention" }.map {
            "\(singerLabel(for: $0)): \(ensemblePhones[$0]?.reason ?? "Waiting")"
        }.joined(separator: "\n")
    }
    func setBeatIncluded(_ slot: Int, included: Bool) {
        if included { ensembleExcluded.remove(slot); beatSelectedSlots.insert(slot) }
        else { ensembleExcluded.insert(slot); beatSelectedSlots.remove(slot) }
    }
    private func ensembleProfile(_ slot: Int) -> [String: String] {
        guard let text = clientReadiness[slot]?.singerProfile,
              let data = text.data(using: .utf8),
              let value = try? JSONSerialization.jsonObject(with: data) as? [String: String] else { return [:] }
        return value
    }
    private func ensembleAdmissionIssue(_ slot: Int) -> String? {
        guard ensembleOnlineSlots.contains(slot), let ready = clientReadiness[slot] else { return "Phone offline" }
        guard !conflictingSlots.contains(slot) else { return "Duplicate slot; resolve device assignment" }
        guard !ready.deviceId.isEmpty,
              ensembleOnlineSlots.filter({ clientReadiness[$0]?.deviceId == ready.deviceId }).count == 1 else { return "Duplicate device identity" }
        let profile = ensembleProfile(slot)
        let nativeAudioSupported = profile["platform"] == "iOS" || (profile["platform"] == "Android" && profile["beatAudio"] == "android-native-monotonic-1")
        guard nativeAudioSupported, profile["resilience"] == "available-ensemble-1" else { return "Install a client with native rehearsal audio support" }
        let seat = beatSeat(for: slot)
        guard !seat.isEmpty, beatSeatChoices.contains(where: { $0.id == seat }) else { return "Choose a singer / seat" }
        guard ensembleOnlineSlots.filter({ beatSelectedSlots.contains($0) && beatSeat(for: $0) == seat }).count == 1 else { return "Two phones claim this seat" }
        guard let clock = slotSyncCalibrations[slot] else {
            return "Mac waiting for usable clock reply · \(latestClockProbe[slot] ?? "no reply measured")"
        }
        let clockAge = Date().timeIntervalSince(clock.updatedAt)
        guard EnsembleRecoveryPolicy.clockUsable(age: clockAge, rtt: clock.rttMs) else {
            return "Mac clock expired · last good reply \(Int(max(0, clockAge)))s ago · \(latestClockProbe[slot] ?? "waiting")"
        }
        guard profile["clockReady"] == "true" else {
            return "Phone waiting for stable calibration · Mac RTT \(Int(clock.rttMs))ms"
        }
        if let output = phoneOutputStatus[slot], output.isFresh(at: Date()), output.stopped { return "Phone STOP latched; start a fresh session" }
        return nil
    }
    private func ensembleSignature(_ slot: Int, run: String) -> String? {
        guard let hash = (ensembleProfile(slot)["platform"] == "Android" ? ensembleAndroidHash : ensembleHash) else { return nil }
        // Position is deliberately excluded: a healthy playing phone must never
        // reload assets every beat. GO supplies the exact future join position.
        return try? beatRequest(slot: slot, position: 0, run: run, hash: hash)
    }
    private func cancelEnsembleWork() {
        ensembleGeneration += 1
        for task in ensembleTasks.values { task.cancel() }
        ensembleTasks.removeAll()
        ensemblePhones.removeAll()
        ensembleAnchor = nil
        beatPreparedRequests.removeAll()
        beatPinnedDevices.removeAll()
    }
    func serviceAvailableEnsemble(position: Double) {
        guard position.isFinite, position >= 0 else { return }
        if ensembleAnchor == nil, abs(ensemblePosition - position) > 0.001 {
            cancelEnsembleWork()
            beatRunID = nil
            beatPreparedPosition = nil
        }
        ensemblePosition = position
        if ensembleAutomaticallyIncludesOnline { beatSelectedSlots.formUnion(Set(ensembleOnlineSlots).subtracting(ensembleExcluded)) }
        guard !panicLatched, !isArmed, isBroadcasting, !isChangingSession, !beatTransportBusy, diagnosticSlot == nil, !diagnosticBusy else { return }
        if beatRunID == nil { beatRunID = UUID().uuidString }
        guard let run = beatRunID else { return }
        if let anchor = ensembleAnchor, let score = ensembleScore,
           anchor.position + ProcessInfo.processInfo.systemUptime - anchor.uptime >= score.durationSeconds {
            panicAllStop(); beatTransportStatus = "Piece complete · stopped"; return
        }
        for slot in beatSelectedSlots.sorted() {
            if let issue = ensembleAdmissionIssue(slot) {
                // Invalidate only this phone, never the healthy ensemble.
                if ensembleTasks[slot] == nil {
                    if var previous = ensemblePhones[slot] {
                        previous.phase = "Needs attention"; previous.reason = issue; ensemblePhones[slot] = previous
                    } else { ensemblePhones[slot] = EnsemblePhoneProgress(phase: "Needs attention", reason: issue) }
                }
                continue
            }
            guard ensembleTasks[slot] == nil, let identity = clientReadiness[slot]?.deviceId,
                  let signature = ensembleSignature(slot, run: run) else { continue }
            let previous = ensemblePhones[slot]
            let same = previous?.signature == signature && previous?.device == identity
            let remote = ensembleProfile(slot)
            if same, ensembleAnchor != nil, remote["beatRun"] == run, remote["beatStarted"] == "true" {
                ensemblePhones[slot]?.phase = "Playing"; ensemblePhones[slot]?.reason = "Running locally"
                continue
            }
            if same, ensembleAnchor == nil, remote["beatRun"] == run,
               beatPreparedRequests[slot] == signature {
                // Admission has passed again; the unchanged native preparation
                // is still valid. Do not reload audio after a transient probe.
                ensemblePhones[slot]?.phase = "Ready"
                ensemblePhones[slot]?.reason = "Assets, outputs and clock checked"
                continue
            }
            if same, let retry = previous?.retryAt, retry > Date() { continue }
            let generation = ensembleGeneration, session = showSessionId
            ensemblePhones[slot] = EnsemblePhoneProgress(phase: "Preparing", reason: "Checking local audio and outputs", signature: signature, device: identity, failures: previous?.failures ?? 0)
            ensembleTasks[slot] = Task { @MainActor [weak self] in
                guard let self else { return }
                defer { if self.ensembleGeneration == generation { self.ensembleTasks.removeValue(forKey: slot) } }
                do {
                    try await self.beatSend(slot: slot, device: identity, payload: signature, timeout: 20)
                    try Task.checkCancellation()
                    guard generation == self.ensembleGeneration, session == self.showSessionId,
                          self.ensembleSignature(slot, run: run) == signature else { throw CancellationError() }
                    try await self.beatSend(slot: slot, device: identity, payload: self.phoneMixPayload(for: slot))
                    guard self.ensembleAdmissionIssue(slot) == nil, generation == self.ensembleGeneration, self.ensembleSignature(slot, run: run) == signature else { throw CancellationError() }
                    self.beatPinnedDevices[slot] = identity
                    self.beatPreparedRequests[slot] = signature
                    self.ensemblePhones[slot]?.phase = "Ready"
                    self.ensemblePhones[slot]?.reason = "Assets, outputs and clock checked"
                    self.ensemblePhones[slot]?.failures = 0
                    self.ensemblePhones[slot]?.retryAt = Date().addingTimeInterval(3)
                    self.beatPreparedPosition = self.ensemblePosition
                    if self.ensembleAnchor != nil {
                        try await self.joinEnsemblePhone(slot, device: identity, run: run, generation: generation)
                    }
                } catch is CancellationError { } catch {
                    guard generation == self.ensembleGeneration, session == self.showSessionId else { return }
                    let failures = (self.ensemblePhones[slot]?.failures ?? 0) + 1
                    self.ensemblePhones[slot]?.phase = "Needs attention"
                    self.ensemblePhones[slot]?.reason = error.localizedDescription
                    self.ensemblePhones[slot]?.failures = failures
                    self.ensemblePhones[slot]?.retryAt = Date().addingTimeInterval(EnsembleRecoveryPolicy.retryDelay(failures: failures, slot: slot))
                }
            }
        }
    }
    private func beatSend(slot: Int, device: String, payload: String, timeout: Double = 4) async throws {
        try Task.checkCancellation()
        let broadcaster = try await broadcasterTask.value
        let identity = try await broadcaster.sendBeatTransport(slot:slot,deviceId:device,payload:payload)
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while ProcessInfo.processInfo.systemUptime < deadline {
            try Task.checkCancellation()
            guard identity.sessionId == showSessionId, !panicLatched,
                  clientReadiness[slot]?.deviceId == device else { throw CancellationError() }
            if let (ack, _) = cueAcknowledgements[identity.cueId], ack.matches(identity), ack.deviceId == device {
                guard ack.successful else { throw NSError(domain:"Rehearsal",code:2,userInfo:[NSLocalizedDescriptionKey:ack.detail]) }
                return
            }
            try await Task.sleep(nanoseconds:100_000_000)
        }
        throw NSError(domain:"Rehearsal",code:3,userInfo:[NSLocalizedDescriptionKey:"Phone acknowledgement timed out; this phone will retry"])
    }
    func prepareBeatTransport(position: Double) async {
        serviceAvailableEnsemble(position: position)
        // Bounded wait for at least one genuinely ready endpoint. Remaining
        // phones continue preparing in their independent background tasks.
        for _ in 0..<80 {
            if panicLatched || ensembleReadyCount > 0 { break }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        beatTransportStatus = "\(ensembleReadyCount) ready · \(ensemblePreparingCount) preparing · \(ensembleAttentionCount) need attention"
    }
    private func ensembleGoPayload(run: String, position: Double, start: Double, rejoin: Bool) throws -> String {
        String(data: try JSONSerialization.data(withJSONObject: ["action":"go", "run":run,
            "position":position, "startAt":start, "rejoin":rejoin]), encoding: .utf8)!
    }
    private func joinEnsemblePhone(_ slot: Int, device: String, run: String, generation: Int) async throws {
        guard let anchor = ensembleAnchor, let score = ensembleScore, !panicLatched,
              generation == ensembleGeneration, ensembleAdmissionIssue(slot) == nil else { throw CancellationError() }
        let now = ProcessInfo.processInfo.systemUptime
        let current = anchor.position + now - anchor.uptime
        let config = seatPlaybackConfiguration(beatSeat(for: slot))
        let lead = 1.0 + max(0, -min(config.audioOffsetMs, config.lightOffsetMs)) / 1000
        guard let boundary = EnsembleRecoveryPolicy.nextBoundary(beats: score.beats.map(\.seconds), after: current, lead: lead) else {
            throw NSError(domain: "Rehearsal", code: 8, userInfo: [NSLocalizedDescriptionKey:"No future score beat remains"])
        }
        let start = Date().timeIntervalSince1970 * 1000 + (boundary - current) * 1000
        ensemblePhones[slot]?.phase = "Joining"; ensemblePhones[slot]?.reason = "Joining at the next eligible score beat"
        try await beatSend(slot: slot, device: device, payload: ensembleGoPayload(run: run, position: boundary, start: start, rejoin: true))
        guard generation == ensembleGeneration, !panicLatched else { throw CancellationError() }
        ensemblePhones[slot]?.phase = "Playing"; ensemblePhones[slot]?.reason = "Join scheduled; awaiting physical verification"
        ensemblePhones[slot]?.retryAt = Date().addingTimeInterval((boundary-current) + 3)
    }
    func startBeatTransport(position: Double) async {
        guard !isArmed, !panicLatched, !beatTransportBusy, ensembleAnchor == nil, let run = beatRunID else { return }
        let slots = beatSelectedSlots.filter { ensemblePhones[$0]?.phase == "Ready" && ensembleAdmissionIssue($0) == nil }
        guard !slots.isEmpty else { beatTransportStatus = "No phone ready yet · see lower-left status"; return }
        beatTransportBusy = true
        defer { beatTransportBusy = false }
        let generation = ensembleGeneration
        let advance = slots.map { slot -> Double in
            let config = seatPlaybackConfiguration(beatSeat(for: slot))
            return max(0, -min(config.audioOffsetMs, config.lightOffsetMs))
        }.max() ?? 0
        let lead = Double(max(1000,eventTriggerLeadTimeMs)) + advance
        let start = Date().timeIntervalSince1970 * 1000 + lead
        ensembleAnchor = (position, ProcessInfo.processInfo.systemUptime + lead / 1000)
        beatScheduledStart = (position,start)
        await withTaskGroup(of: Void.self) { group in
            for slot in slots {
                guard let device = beatPinnedDevices[slot] else { continue }
                ensemblePhones[slot]?.phase = "Joining"
                group.addTask { @MainActor in
                    do {
                        try await self.beatSend(slot: slot, device: device, payload: self.ensembleGoPayload(run: run, position: position, start: start, rejoin: false))
                        guard generation == self.ensembleGeneration, !self.panicLatched else { return }
                        self.ensemblePhones[slot]?.phase = "Playing"
                        self.ensemblePhones[slot]?.reason = "Scheduled on the shared clock"
                        self.ensemblePhones[slot]?.retryAt = Date().addingTimeInterval(lead / 1000 + 3)
                    } catch {
                        guard generation == self.ensembleGeneration, !self.panicLatched else { return }
                        self.ensemblePhones[slot]?.phase = "Needs attention"
                        self.ensemblePhones[slot]?.reason = error.localizedDescription
                        self.ensemblePhones[slot]?.retryAt = Date().addingTimeInterval(2)
                    }
                }
            }
        }
        beatPreparedPosition = nil
        beatTransportStatus = "Available ensemble running · healthy phones continue independently"
    }
    func stopBeatTransport() async {
        // STOP is global operator intent, unlike a single phone's failure.
        panicAllStop()
        beatTransportStatus = "STOP latched · use Fresh session before another Play"
    }

    @Published var electronicsRouteOverrides: [String: String] = UserDefaults.standard.dictionary(forKey: "electronicsRouteOverrides") as? [String: String] ?? [:]

    func electronicsRoute(for slot: Int) -> String {
        if let route = electronicsRouteOverrides[String(slot)], ["left", "stereo", "right", "off"].contains(route) { return route }
        let roster = PremiereRosterStore()
        let assigned = roster.approved?.seats.first { $0.endpoint == slot }
        let claimedID: String? = clientReadiness[slot].flatMap { ready in
            guard let data = ready.singerProfile.data(using: .utf8),
                  let profile = try? JSONSerialization.jsonObject(with: data) as? [String: String] else { return nil }
            return profile["seat"]
        }
        guard let seat = assigned ?? roster.draft.seats.first(where: { $0.id == claimedID }) else { return "off" }
        return seat.column <= 5 ? "left" : seat.column <= 10 ? "stereo" : "right"
    }

    func setElectronicsRoute(_ route: String, for slot: Int) {
        guard !isArmed, (1...36).contains(slot), ["left", "stereo", "right", "off", "default"].contains(route) else { return }
        if route == "default" { electronicsRouteOverrides.removeValue(forKey: String(slot)) }
        else { electronicsRouteOverrides[String(slot)] = route }
        UserDefaults.standard.set(electronicsRouteOverrides, forKey: "electronicsRouteOverrides")
    }

    /// Default slot-group mapping for the live chorus layout.
    private let defaultGroups: [Int: [Int]] = [
        1: [31, 32, 33, 34],
        2: [25, 26, 27, 28],
        3: [1, 2, 3, 4],
        4: [19, 20, 21, 22],
        5: [13, 14, 15, 16],
        6: [17, 18, 23, 24],
        7: [5, 6, 11, 12],
        8: [7, 8, 9, 10],
        9: [29, 30, 35, 36]
    ]

    private var performanceSlots: [Int] { benchRoster?.slots ?? Array(1...36) }
    private let canonicalSlots = Set(1...36)
    @Published private var benchRoster: BenchRoster?
    @Published public private(set) var isChangingSession = false
    public var isBenchSession: Bool { benchRoster != nil }
    public var sessionScopeLabel: String {
        if let benchRoster { return "BENCH \(benchRoster.slots.count) PHONES · NOT PRODUCTION · slots \(benchRoster.slots.map(String.init).joined(separator: ", "))" }
        return "PRODUCTION · all 36 phones required"
    }
    private var lastTriggerCueContext: TriggerCueContext?
    private var validationTask: Task<Void, Never>?
    private var cueTask: Task<Void, Never>?
    private var prepareTask: Task<Void, Never>?
    private var cueGeneration = 0
    @Published private(set) var stopGeneration = 0
    private var wakeActivity: NSObjectProtocol?
    private var pendingSyncRequests: [String: Int64] = [:]
    private var cueAcknowledgements: [String: (ClientCueAck, Date)] = [:]
    private var clientReadiness: [Int: ClientReadiness] = [:]
    @Published var singerDeviceReports: [String: String] = [:]
    private var conflictingSlots: Set<Int> = []
    private var tapTimes: [TimeInterval] = []
    private var rehearsalShow: RehearsalShowMetadata?
    @Published public private(set) var panicLatched = false
    @Published public private(set) var preparedEventId: Int?
    @Published public private(set) var preparedDeviceCount = 0
    @Published public private(set) var wakeProtectionActive = false
    @Published public private(set) var tappedTempoBPM: Double = 0
    @Published public var holdNext = true
    @Published public var intensityScale: Double = 1
    @Published public private(set) var rehearsalPackageStatus = "No verified V36 package"
    @Published public private(set) var preparationStatus = "Select a section and Prepare"
    @Published public private(set) var isCueDispatching = false
    @Published public private(set) var scheduledRehearsalStart: (eventId: Int, unixMs: Double)?
    private var isApplyingGroupSanitization = false

    private func resetGroupMembersToDefault() {
        groupMembers = defaultGroups
    }

    private func sanitizeGroupMembers() {
        let currentGroups = groupMembers
        let sanitized = defaultGroups

        if sanitized != currentGroups {
            print("[ConsoleState] Normalised group membership to canonical slot mapping")
            isApplyingGroupSanitization = true
            groupMembers = sanitized
            isApplyingGroupSanitization = false
        }
    }

    private func clampCurrentEventIndex() {
        let boundedIndex: Int
        if eventRecipes.isEmpty {
            boundedIndex = 0
        } else {
            let upperBound = eventRecipes.count - 1
            let lowerBound = 0
            boundedIndex = min(max(currentEventIndex, lowerBound), upperBound)
        }
        if boundedIndex != currentEventIndex {
            currentEventIndex = boundedIndex
        }
    }

    private func measureText(for event: EventRecipe) -> String {
        if let token = event.measureToken?.trimmingCharacters(in: .whitespacesAndNewlines),
           !token.isEmpty {
            return token
        }
        if let measure = event.measure {
            return "\(measure)"
        }
        return "?"
    }

    private func beatText(for event: EventRecipe) -> String {
        guard let position = event.position?.trimmingCharacters(in: .whitespacesAndNewlines),
              !position.isEmpty else {
            return "?"
        }
        return position
    }

    private func rebuildLastTriggerCueSnapshot() {
        guard let context = lastTriggerCueContext else {
            lastTriggerCueSnapshot = nil
            medianCueAckLatencyMs = 0
            return
        }

        let slotStatuses = context.targetSlots
            .sorted()
            .map { slot -> TriggerCueSlotStatus in
                let seat = StageConsoleLayout.seat(for: slot)
                return TriggerCueSlotStatus(
                    slot: slot,
                    staff: seat?.staff,
                    seatNumber: seat?.seatNumber,
                    sentAt: context.sentAt,
                    lastAckAt: context.identitiesBySlot[slot].flatMap { identity in
                        guard let (ack, at) = cueAcknowledgements[identity.cueId], ack.matches(identity), ack.successful else { return nil }
                        return at
                    },
                    lastHelloAt: lastHello[slot],
                    failureReason: context.identitiesBySlot[slot].flatMap { identity in
                        guard let (ack, _) = cueAcknowledgements[identity.cueId], !ack.successful else { return nil }
                        return "Client \(ack.status)"
                    } ?? context.failuresBySlot[slot]
                )
            }

        lastTriggerCueSnapshot = TriggerCueSnapshot(
            eventId: context.eventId,
            measureText: context.measureText,
            beatText: context.beatText,
            componentMode: context.componentMode,
            sentAt: context.sentAt,
            slotStatuses: slotStatuses
        )
        refreshCueLatencyMetrics(from: lastTriggerCueSnapshot)
    }

    private func refreshCueLatencyMetrics(from snapshot: TriggerCueSnapshot?) {
        let latencies = (snapshot?.slotStatuses ?? [])
            .compactMap(\.latencyMs)
            .sorted()
        guard !latencies.isEmpty else {
            medianCueAckLatencyMs = 0
            return
        }
        let middle = latencies.count / 2
        if latencies.count.isMultiple(of: 2) {
            medianCueAckLatencyMs = Int(((Double(latencies[middle - 1]) + Double(latencies[middle])) / 2.0).rounded())
        } else {
            medianCueAckLatencyMs = latencies[middle]
        }
    }

    private func refreshSyncMetrics() {
        let freshCutoff = Date().addingTimeInterval(-20)
        slotSyncCalibrations = slotSyncCalibrations.filter { _, sample in
            sample.updatedAt >= freshCutoff
        }
        let samples = slotSyncCalibrations.values.map(\.rttMs)
        syncCalibratedDeviceCount = samples.count
        guard !samples.isEmpty else {
            averageSyncRttMs = 0
            maxSyncRttMs = 0
            return
        }
        averageSyncRttMs = samples.reduce(0, +) / Double(samples.count)
        maxSyncRttMs = samples.max() ?? 0
    }

    private static func normalizedDevices(from snapshot: [ChoirDevice]?) -> [ChoirDevice] {
        let existingBySlot = Dictionary(uniqueKeysWithValues: (snapshot ?? []).map { ($0.listeningSlot, $0) })
        return (1...ConcertProtocol.expectedDeviceCount).map { slot in
            let existing = existingBySlot[slot]
            return ChoirDevice(
                id: slot - 1,
                udid: existing?.udid ?? "",
                name: existing?.name ?? "",
                ip: existing?.ip ?? "",
                listeningSlot: slot,
                midiChannels: ChoirDevice.defaultChannelMap[slot] ?? existing?.midiChannels ?? [10],
                isPlaceholder: false
            )
        }
    }

    // MARK: – Init
    public init(networkingAllowed: Bool = true) {
        self.networkingAllowed = networkingAllowed && NSClassFromString("XCTestCase") == nil &&
            ProcessInfo.processInfo.environment["FLASHLIGHTS_DISABLE_NETWORK"] != "1"
        self.devices = Self.normalizedDevices(from: Self.restoreLastSession() ?? ChoirDevice.demo)

        // Override MIDI channel assignments from external JSON if present
        if let mapURL = Bundle.main.url(forResource: "channel_map", withExtension: "json"),
           let channelMap = ChoirDevice.loadChannelMap(from: mapURL) {
            for (slot, channels) in channelMap {
                if slot > 0 && slot <= devices.count {
                    let idx = slot - 1
                    devices[idx].midiChannels = channels
                }
            }
            print("✅ Custom MIDI channel map loaded")
        } else {
            print("ℹ️ Using default MIDI channel map")
        }

        self.statuses = Dictionary(uniqueKeysWithValues:
            devices.map { ($0.id, DeviceStatus.clean) }
        )
        // MIDI callbacks for incoming messages
        midi.noteOnHandler = { [weak self] note, vel, chan in
            guard let self = self else { return }
            Task { @MainActor in
                self.handleNoteOn(note: note, velocity: vel, channel: chan)
            }
        }
        midi.noteOffHandler = { [weak self] note, chan in
            guard let self = self else { return }
            Task { @MainActor in
                self.handleNoteOff(note: note, channel: chan)
            }
        }
        midi.controlChangeHandler = { [weak self] cc, value, chan in
            guard let self = self else { return }
            Task { @MainActor in
                self.handleControlChange(cc: cc, value: value, channel: chan)
            }
        }

        midi.setChannel(outputChannel)

        refreshMidiDevices()
        resetGroupMembersToDefault()
        loadShowProfiles()
        loadEventRecipes()
        rehearsalShow = RehearsalShowMetadata.load()
        rehearsalPackageStatus = rehearsalShow?.canPerform == true
            ? "V36 package approved · \(rehearsalShow!.showHash.prefix(10))"
            : "V36 preparation only · audio / transition approval pending"
    }

    @Published public private(set) var devices: [ChoirDevice]
    @Published public var statuses: [Int: DeviceStatus] = [:]
    @Published public var lastLog: String = "🎛  Ready – tap a tile"
    @Published public var isKeyCaptureEnabled: Bool = false
    @Published public var isTransportShortcutSuspended: Bool = false
    @Published public var showModeEnabled: Bool = true {
        didSet {
            guard showModeEnabled != oldValue else { return }
            startMetricsLoop()
        }
    }
    @Published public private(set) var showSessionId: String = UUID().uuidString
    @Published public private(set) var protocolVersion: Int = Int(ConcertProtocol.version)
    public var expectedDeviceCount: Int { performanceSlots.count }
    @Published public var isArmed: Bool = false {
        didSet {
            if (panicLatched || isChangingSession) && isArmed { isArmed = false }
            if !isBroadcasting { return }
            Task.detached { [weak self] in
                guard let self else { return }
                if let broadcaster = try? await self.broadcasterTask.value {
                    await broadcaster.setArmed(self.isArmed)
                }
            }
        }
    }
    @Published public var preflightWarning: String?
    @Published public private(set) var unknownSenderEvents: Int = 0
    @Published public private(set) var packetRatePerSecond: Double = 0
    @Published public private(set) var totalSendFailures: Int = 0
    @Published public var selectedPerformanceInterface = UserDefaults.standard.string(forKey: "performanceNetworkInterface") ?? ""
    @Published public private(set) var performanceInterfaces: [String] = OscBroadcaster.availablePerformanceInterfaces
    @Published public private(set) var latestNetworkFailure = ""
    private var networkDiagnosticSince = Date()

    public func applyPerformanceNetwork() async {
        guard !isArmed, !isChangingSession else { return }
        await stopForTermination()
        do {
            let broadcaster = try await broadcasterTask.value
            try await broadcaster.selectPerformanceInterface(selectedPerformanceInterface)
            networkDiagnosticSince = Date()
            latestNetworkFailure = ""
            await startNetwork()
        } catch {
            latestNetworkFailure = String(reflecting: error)
            lastLog = "Network selection failed · STOP remains latched"
        }
    }
    @Published public private(set) var interfaceHealthSummary: [NetworkDiagnosticsSnapshot.InterfaceSummary] = []
    @Published public private(set) var averageSyncRttMs: Double = 0
    @Published public private(set) var maxSyncRttMs: Double = 0
    @Published public private(set) var syncCalibratedDeviceCount: Int = 0
    @Published public private(set) var medianCueAckLatencyMs: Int = 0
    @Published public private(set) var lastTriggerDispatchDurationMs: Int = 0

    /// Last time a /hello was heard from each slot.
    private var lastHello: [Int: Date] = [:]
    /// Last time an /ack was received from each slot.
    private var lastAckTimes: [Int: Date] = [:]
    private var heartbeatTimer: Timer?
    private var discoveryRefreshTimer: Timer?
    private var discoveryRefreshInFlight = false
    private var lastDiscoveryRefresh: Date?
    private let discoveryRefreshInterval: TimeInterval = 45
    private let minimumDiscoveryRefreshSpacing: TimeInterval = 5
    private let heartbeatTimerInterval: TimeInterval = 5
    private let heartbeatGraceInterval: TimeInterval = 18
    private let heartbeatProbeSpacing: TimeInterval = 20
    private let conductorHelloInterval: TimeInterval = 1.5
    private let syncInterval: TimeInterval = 1.0
    private let clockLogger = Logger(subsystem: "KEEx.AI.FlashlightsInTheDark", category: "ClockReadiness")
    private var latestClockProbe: [Int: String] = [:]
    private let conductorHandshakeTimeout: TimeInterval = 45
    private let eventTriggerAckWaitNs: UInt64 = 35_000_000
    private let eventTriggerResendPasses: Int = 2
    /// When we last probed a given slot with a /discover ping.
    private var lastHelloProbe: [Int: Date] = [:]
    private var conductorHelloTimer: Timer?
    private var conductorHelloStartedAt: Date?
    private var syncTimer: Timer?
    private var metricsTimer: Timer?
    private var slotSyncCalibrations: [Int: SlotSyncCalibration] = [:]

    private var sessionURL: URL?
    /// Monotonic per-slot counter so flashlight retries abandon stale intents.
    private var torchIntentGeneration: [Int: Int] = [:]

    @Published public var isBroadcasting: Bool = false
    /// True whenever any connected device currently has its torch on.
    @Published public var isAnyTorchOn: Bool = false
    /// Whether the strobe effect is active.
    @Published public var strobeActive: Bool = false {
        didSet {
            guard strobeActive != oldValue else { return }
            if strobeActive {
                slowStrobeActive = false
                startStrobe()
            } else {
                stopStrobe()
            }
        }
    }
    /// Whether the slow strobe effect is active.
    @Published public var slowStrobeActive: Bool = false {
        didSet {
            guard slowStrobeActive != oldValue else { return }
            if slowStrobeActive {
                strobeActive = false
                glowRampActive = false
                startSlowStrobe()
            } else {
                stopSlowStrobe()
            }
        }
    }
    /// Whether the glow ramp effect is active.
    @Published public var glowRampActive: Bool = false {
        didSet {
            guard glowRampActive != oldValue else { return }
            if glowRampActive {
                strobeActive = false
                slowStrobeActive = false
                startGlowRamp()
            } else {
                stopGlowRamp()
            }
        }
    }
    /// Whether the slow glow ramp effect is active.
    @Published public var slowGlowRampActive: Bool = false {
        didSet {
            guard slowGlowRampActive != oldValue else { return }
            if slowGlowRampActive {
                strobeActive = false
                slowStrobeActive = false
                glowRampActive = false
                startSlowGlowRamp()
            } else {
                stopSlowGlowRamp()
            }
        }
    }
    /// Active manual sound-event banks ("B","C","D").
    @Published public var activeToneSets: Set<String> = ["B", "C", "D"]
    // Envelope parameters (ms, %)
    @Published public var attackMs: Int = 200
    @Published public var decayMs: Int = 200
    @Published public var sustainPct: Int = 50
    @Published public var releaseMs: Int = 200
    @Published public var eventTriggerLeadTimeMs: Int = 120
    /// How typing keyboard triggers devices: torch only, sound only, or both
    public enum KeyboardTriggerMode: String, CaseIterable {
        case torch = "Torch"
        case sound = "Sound"
        case both  = "Torch+Sound"
    }
    /// Current typing keyboard trigger mode
    @Published public var keyboardTriggerMode: KeyboardTriggerMode = .torch
    // Envelope task to allow cancellation
    private var envelopeTask: Task<Void, Never>?
    // Strobe oscillation task
    private var strobeTask: Task<Void, Never>?
    // Slow strobe oscillation task
    private var slowStrobeTask: Task<Void, Never>?
    // Glow ramp oscillation task
    private var glowRampTask: Task<Void, Never>?
    // Slow glow ramp oscillation task
    private var slowGlowRampTask: Task<Void, Never>?

    /// Recalculate `isAnyTorchOn` based on current device states.
    private func updateAnyTorchOn() {
        isAnyTorchOn = devices.contains { $0.torchOn }
    }

    private func ensureArmedForCue(_ action: String) -> Bool {
        guard isArmed && !panicLatched else {
            lastLog = "⚠️ SAFE mode: arm before \(action)"
            return false
        }
        return true
    }

    private func ensureCueAuthorized(_ action: String, allowWhenDisarmed: Bool) -> Bool {
        if isArmed && !panicLatched {
            return true
        }
        lastLog = "⚠️ SAFE mode: arm before \(action)"
        return false
    }

    /// Make a slot glow in the UI for a short duration
    public func glow(slot: Int, duration: Double = 0.3) {
        Task { @MainActor in
            glowingSlots.insert(slot)
            try? await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000))
            glowingSlots.remove(slot)
        }
    }

    /// Handle a tap cue from the proxy device.
    public func tapReceived() {
        lastLog = "🎵 Tap signal received"
        toggleAllTorches()
    }

    /// Track pressed typing slots for UI feedback
    public func addTriggeredSlot(_ slot: Int) {
        triggeredSlots.insert(slot)
    }

    public func removeTriggeredSlot(_ slot: Int) {
        triggeredSlots.remove(slot)
    }

    nonisolated func cueSlot(for device: ChoirDevice) -> Int {
        max(device.listeningSlot, 1)
    }

    private func nextTorchGeneration(forDeviceID deviceID: Int) -> Int {
        let next = (torchIntentGeneration[deviceID] ?? 0) &+ 1
        torchIntentGeneration[deviceID] = next
        return next
    }

    private func torchIntentMatches(deviceID: Int, generation: Int, expectsOn: Bool) -> Bool {
        guard torchIntentGeneration[deviceID] == generation,
              let idx = devices.firstIndex(where: { $0.id == deviceID }) else { return false }
        return devices[idx].torchOn == expectsOn
    }

    /// Send a flashlight-on command and retry once if not acknowledged, but abort if intent changes.
    private func reliableFlashOn(
        deviceID: Int,
        targetSlot: Int,
        generation: Int,
        allowWhenDisarmed: Bool
    ) {
        Task.detached { [weak self] in
            guard let self = self else { return }
            let slotNum = targetSlot
            do {
                let osc = try await self.broadcasterTask.value
                let shouldSend = await MainActor.run {
                    self.torchIntentMatches(deviceID: deviceID, generation: generation, expectsOn: true)
                }
                guard shouldSend else { return }
                try await osc.send(
                    FlashOn(index: Int32(slotNum), intensity: 1),
                    allowWhenDisarmed: allowWhenDisarmed
                )
                await MainActor.run {
                    guard self.torchIntentMatches(deviceID: deviceID, generation: generation, expectsOn: true) else { return }
                    self.lastLog = "/flash/on [\(slotNum), 1] (sent)"
                    self.glow(slot: slotNum)
                }
                await self.midi.sendControlChange(UInt8(slotNum), value: 127)
                try await Task.sleep(nanoseconds: 100_000_000)
                let retryState = await MainActor.run { () -> (Bool, Date?) in
                    (self.torchIntentMatches(deviceID: deviceID, generation: generation, expectsOn: true),
                     self.lastAckTimes[slotNum])
                }
                guard retryState.0 else { return }
                if Date().timeIntervalSince(retryState.1 ?? .distantPast) > 0.1 {
                    try await osc.send(
                        FlashOn(index: Int32(slotNum), intensity: 1),
                        allowWhenDisarmed: allowWhenDisarmed
                    )
                    await MainActor.run {
                        guard self.torchIntentMatches(deviceID: deviceID, generation: generation, expectsOn: true) else { return }
                        self.lastLog = "⚠️ Re-sent /flash/on to \(slotNum) (no ack)"
                    }
                }
            } catch {
                print("Error in reliableFlashOn(\(slotNum)): \(error)")
            }
        }
    }

    private func sendFlashOff(
        deviceID: Int,
        targetSlot: Int,
        generation: Int,
        allowWhenDisarmed: Bool
    ) {
        Task.detached { [weak self] in
            guard let self = self else { return }
            let slotNum = targetSlot
            do {
                let osc = try await self.broadcasterTask.value
                let shouldSend = await MainActor.run {
                    self.torchIntentMatches(deviceID: deviceID, generation: generation, expectsOn: false)
                }
                guard shouldSend else { return }
                try await osc.send(
                    FlashOff(index: Int32(slotNum)),
                    allowWhenDisarmed: allowWhenDisarmed
                )
                await MainActor.run {
                    guard self.torchIntentMatches(deviceID: deviceID, generation: generation, expectsOn: false) else { return }
                    self.lastLog = "/flash/off [\(slotNum)]"
                }
                await self.midi.sendControlChange(UInt8(slotNum), value: 0)
            } catch {
                print("Error sending FlashOff for slot \(slotNum): \(error)")
            }
        }
    }

    /// Append a MIDI message string to the log.  Older entries are retained so
    /// the user can scroll back through the full history.  Callers should
    /// consider truncating externally if extremely large logs become a concern.
    public func logMidi(_ message: String) {
        midiLog.append(message)
    }
    

    @discardableResult
    public func toggleTorch(id: Int, allowWhenDisarmed: Bool = false) -> [ChoirDevice] {
        guard ensureCueAuthorized("sending cues", allowWhenDisarmed: allowWhenDisarmed) else { return devices }
        guard let idx = devices.firstIndex(where: { $0.id == id }) else { return devices }
        guard !devices[idx].isPlaceholder else { return devices }
        objectWillChange.send()
        let newState = !devices[idx].torchOn
        let targetSlot = cueSlot(for: devices[idx])
        let generation = nextTorchGeneration(forDeviceID: id)
        devices[idx].torchOn = newState
        if newState {
            reliableFlashOn(
                deviceID: id,
                targetSlot: targetSlot,
                generation: generation,
                allowWhenDisarmed: allowWhenDisarmed
            )
        } else {
            sendFlashOff(
                deviceID: id,
                targetSlot: targetSlot,
                generation: generation,
                allowWhenDisarmed: allowWhenDisarmed
            )
        }
        print("[ConsoleState] Torch toggled on #\(id) ⇒ \(newState)")
        updateAnyTorchOn()
        return devices
    }
    
    /// Directly flash on a specific lamp slot (no toggle) and update state.
    public func flashOn(id: Int, allowWhenDisarmed: Bool = false) {
        guard ensureCueAuthorized("sending cues", allowWhenDisarmed: allowWhenDisarmed) else { return }
        guard let idx = devices.firstIndex(where: { $0.id == id }) else { return }
        guard !devices[idx].isPlaceholder else { return }
        objectWillChange.send()
        let targetSlot = cueSlot(for: devices[idx])
        let generation = nextTorchGeneration(forDeviceID: id)
        devices[idx].torchOn = true
        reliableFlashOn(
            deviceID: id,
            targetSlot: targetSlot,
            generation: generation,
            allowWhenDisarmed: allowWhenDisarmed
        )
        updateAnyTorchOn()
    }
    /// Directly flash off a specific lamp slot and update state.
    public func flashOff(id: Int, allowWhenDisarmed: Bool = false) {
        guard ensureCueAuthorized("sending cues", allowWhenDisarmed: allowWhenDisarmed) else { return }
        guard let idx = devices.firstIndex(where: { $0.id == id }) else { return }
        guard !devices[idx].isPlaceholder else { return }
        objectWillChange.send()
        let targetSlot = cueSlot(for: devices[idx])
        let generation = nextTorchGeneration(forDeviceID: id)
        devices[idx].torchOn = false
        sendFlashOff(
            deviceID: id,
            targetSlot: targetSlot,
            generation: generation,
            allowWhenDisarmed: allowWhenDisarmed
        )
        updateAnyTorchOn()
    }

    /// Trigger a list of real slots according to the current keyboardTriggerMode.
    public func triggerSlots(realSlots: [Int], allowWhenDisarmed: Bool = false) {
        for real in realSlots {
            guard let idx = devices.firstIndex(where: { !$0.isPlaceholder && $0.listeningSlot == real }) else {
                continue
            }
            let device = devices[idx]
            switch keyboardTriggerMode {
            case .torch:
                _ = toggleTorch(id: device.id, allowWhenDisarmed: allowWhenDisarmed)
            case .sound:
                triggerSound(device: device, allowWhenDisarmed: allowWhenDisarmed)
            case .both:
                _ = toggleTorch(id: device.id, allowWhenDisarmed: allowWhenDisarmed)
                triggerSound(device: device, allowWhenDisarmed: allowWhenDisarmed)
            }
        }
    }
    
    // MARK: – One-click build & run  🚀
    public func buildAndRun(device: ChoirDevice) {
        let slot = cueSlot(for: device)
        Task.detached {
            let udid  = device.udid
            guard let projectURL = Self.resolveFlutterProjectURL() else {
                await MainActor.run {
                    self.lastLog = "⚠️ Could not locate Software/Singer-Client/ for flutter run"
                }
                return
            }

            /// Construct: flutter run -d <UDID> --release --dart-define=SLOT=<N>
            let args  = ["run",
                         "-d", udid,
                         "--release",
                         "--dart-define=SLOT=\(slot)"]

            let proc = Process()
            proc.launchPath = "/usr/bin/env"
            proc.arguments  = ["flutter"] + args
            proc.currentDirectoryURL = projectURL

            let pipe = Pipe()
            proc.standardOutput = pipe
            proc.standardError  = pipe
            try? proc.run()

            // Stream first few lines to console for feedback
            let handle = pipe.fileHandleForReading
            if let data = try? handle.readToEnd(),
               let out  = String(data: data, encoding: .utf8) {
                print("[Build&Run] \(out.prefix(300))…")      // truncate
            }
        }
    }
    
    /// Trigger playback of a preloaded audio file on a specific device
    public func triggerSound(device: ChoirDevice, allowWhenDisarmed: Bool = false) {
        guard ensureCueAuthorized("triggering sound", allowWhenDisarmed: allowWhenDisarmed) else { return }
        guard !device.isPlaceholder else { return }

        Task.detached { [weak self] in
            guard let self = self else { return }
            do {
                // --- Cross-actor property: broadcasterTask ---
                let oscBroadcaster = try await self.broadcasterTask.value

                let slotNumber = device.listeningSlot
                let slot = Int32(slotNumber)
                let gain: Float32 = 1.0
                let startAtMs = Date().timeIntervalSince1970 * 1000.0
                let fileIndex = ((slotNumber - 1) % 32) + 1

                // --- Collect main-actor data once, then use it ---
                let toneSets: [String] = await MainActor.run {
                    let raw = self.activeToneSets
                    return raw.isEmpty ? ["B"] : raw.sorted()
                }

                for set in toneSets {
                    let prefix = set.lowercased()
                    let file = "\(prefix)\(fileIndex).mp3"

                    let message = AudioPlay(index: slot,
                                             file: file,
                                             gain: gain,
                                             startAtMs: startAtMs)
                    try await oscBroadcaster.send(
                        message,
                        allowWhenDisarmed: allowWhenDisarmed
                    )

                    await MainActor.run {
                        self.lastLog = "/audio/play \(slotNumber) \(file)"
                    }

                    // --- Cross-actor property: midi ---
                    let noteBase = slotNumber * 4
                    let noteOffset: Int = switch set.lowercased() {
                        case "a": 0
                        case "b": 1
                        case "c": 2
                        default:  3
                    }
                    await self.midi.sendNoteOn(UInt8(noteBase + noteOffset), velocity: 127)
                }

                // --- Cross-actor call: glow ---
                await self.glow(slot: slotNumber)
            } catch {
                await MainActor.run {
                    self.lastLog = "⚠️ Cue blocked or failed: \(error.localizedDescription)"
                }
            }
        }
    }
    /// Play the active manual sound-event banks on all connected devices.
    public func playAllTones() {
        guard ensureArmedForCue("triggering tones") else { return }
        for device in devices where !device.isPlaceholder {
            triggerSound(device: device)
        }
    }

    /// Refresh available MIDI devices and reconnect selections
    public func refreshMidiDevices() {
        midiInputNames = [allInputsLabel] + midi.inputNames
        midiOutputNames = midi.outputNames
        if let scarlett = midiInputNames.first(where: { $0.contains("Scarlett 18i20 USB") }) {
            selectedMidiInput = scarlett
        } else if selectedMidiInput.isEmpty, let first = midiInputNames.first {
            selectedMidiInput = first
        } else if !midiInputNames.contains(selectedMidiInput) {
            selectedMidiInput = midiInputNames.first ?? ""
        }
        if selectedMidiOutput.isEmpty, let firstOut = midiOutputNames.first {
            selectedMidiOutput = firstOut
        } else if !midiOutputNames.contains(selectedMidiOutput) {
            selectedMidiOutput = midiOutputNames.first ?? ""
        }
    }
    /// Refresh device information from the slot mapping JSON resource
    public func refreshDevices() {
        Task { @MainActor in
            guard let url = Bundle.main.url(forResource: "flash_ip+udid_map", withExtension: "json") else { return }
            do {
                let data = try Data(contentsOf: url)
                do {
                    // Preferred format is keyed by slot numbers
                    let dict = try JSONDecoder().decode([String: ConsoleSlotInfo].self, from: data)
                    updateDevices(from: dict)
                } catch {
                    // Fallback: attempt to parse and log helpful error
                    print("[ConsoleState] mapping decode failed: \(error). Attempting fallback…")
                    if let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] {
                        var parsed: [String: ConsoleSlotInfo] = [:]
                        for (key, value) in json {
                            if let slot = Int(key),
                               let info = value as? [String: Any],
                               let ip = info["ip"] as? String,
                               let udid = info["udid"] as? String,
                               let name = info["name"] as? String {
                                parsed[String(slot)] = ConsoleSlotInfo(ip: ip, udid: udid, name: name)
                            }
                        }
                        if !parsed.isEmpty {
                            updateDevices(from: parsed)
                        } else {
                            print("[ConsoleState] mapping JSON not in expected format. Keys should be slot numbers (\"1\", \"2\" …) with ip, udid and name fields")
                            lastLog = "⚠️ Refresh failed: invalid mapping format"
                            return
                        }
                    }
                }
                lastLog = "🔄 Refreshed device list"
                // Re-broadcast hello so clients can reconnect
                if let osc = try? await broadcasterTask.value {
                    try? await osc.start()
                }
            } catch {
                lastLog = "⚠️ Refresh failed: \(error)"
            }
        }
    }

    private func updateDevices(from dict: [String: ConsoleSlotInfo]) {
        let canonical = canonicalSlots
        let previousStatuses = statuses
        devices = Self.normalizedDevices(from: devices)
        statuses = Dictionary(uniqueKeysWithValues: devices.map { device in
            (device.id, previousStatuses[device.id] ?? .clean)
        })
        let snapshot = devices

        for idx in devices.indices {
            let slot = idx + 1
            var device = devices[idx]
            let previous = snapshot[idx]
            let mapping = dict[String(slot)]

            if !canonical.contains(slot), mapping != nil {
                print("[ConsoleState] Ignoring mapping entry for non-performance slot #\(slot)")
            }

            device.isPlaceholder = false
            device.listeningSlot = slot
            device.midiChannels = ChoirDevice.defaultChannelMap[slot] ?? previous.midiChannels

            if let mapping {
                device.ip = mapping.ip
                device.udid = mapping.udid
                device.name = mapping.name
            } else {
                device.ip = previous.ip
                device.udid = previous.udid
                device.name = previous.name
            }

            devices[idx] = device
        }

        updateAnyTorchOn()
        sanitizeGroupMembers()
    }
    /// Stop playback of sound on a specific device slot (send audio/stop)
    public func stopSound(device: ChoirDevice, allowWhenDisarmed: Bool = true) {
        guard let idx = devices.firstIndex(where: { $0.id == device.id }) else { return }
        guard !devices[idx].isPlaceholder else { return }
        let slotNumber = cueSlot(for: device)
        Task.detached { [weak self] in
            guard let self = self else { return }
            do {
                let osc = try await self.broadcasterTask.value
                let slot = Int32(slotNumber)
                try await osc.send(
                    AudioStop(index: slot),
                    allowWhenDisarmed: allowWhenDisarmed
                )
                await MainActor.run { self.lastLog = "/audio/stop [\(slot)]" }
                let noteBase = slotNumber * 4
                for offset in 0..<4 {
                    await self.midi.sendNoteOff(UInt8(noteBase + offset))
                }
            } catch {
                print("Error stopping sound for slot \(slotNumber): \(error)")
            }
        }
    }

    /// Stop all audio playback on every device.
    public func stopAllSounds() {
        primerAudioEngine.stopAll()
        for device in devices where !device.isPlaceholder {
            stopSound(device: device)
        }
    }
    
    /// Start a global ADSR envelope across all lamps
    public func startEnvelopeAll() {
        envelopeTask?.cancel()
        envelopeTask = Task.detached { [weak self] in
            guard let self = self else { return }
            do {
                let osc = try await self.broadcasterTask.value
                let steps = 10
                // capture snapshot of actor-bound state
                let devicesList = await self.devices
                let attack = await self.attackMs
                let decay = await self.decayMs
                let sustainParam = await self.sustainPct
                // Attack phase
                for i in 0...steps {
                    let intensity = Float32(i) / Float32(steps)
                    for d in devicesList where !d.isPlaceholder {
                        do { try await osc.send(FlashOn(index: Int32(self.cueSlot(for: d)), intensity: intensity)) } catch {}
                    }
                    try await Task.sleep(nanoseconds: UInt64(attack) * 1_000_000 / UInt64(steps))
                }
                // Decay to sustain
                let sustainLevel = Float32(sustainParam) / 100
                for i in 0...steps {
                    let t = Float32(i) / Float32(steps)
                    let intensity = (1 - t) + t * sustainLevel
                    for d in devicesList where !d.isPlaceholder {
                        do { try await osc.send(FlashOn(index: Int32(self.cueSlot(for: d)), intensity: intensity)) } catch {}
                    }
                    try await Task.sleep(nanoseconds: UInt64(decay) * 1_000_000 / UInt64(steps))
                }
                // Hold sustain until release called
            } catch {
                print("⚠️ startEnvelopeAll error: \(error)")
            }
        }
    }
    
    /// Release the envelope: fade out and send flash-off
    public func releaseEnvelopeAll() {
        envelopeTask?.cancel()
        envelopeTask = Task.detached { [weak self] in
            guard let self = self else { return }
            do {
                let osc = try await self.broadcasterTask.value
                let steps = 10
                // capture snapshot of actor-bound state
                let devicesList = await self.devices
                let releaseDur = await self.releaseMs
                let sustainParam = await self.sustainPct
                let sustainLevel = Float32(sustainParam) / 100
                for i in 0...steps {
                    let intensity = sustainLevel * (1 - Float32(i) / Float32(steps))
                    for d in devicesList where !d.isPlaceholder {
                        do { try await osc.send(FlashOn(index: Int32(self.cueSlot(for: d)), intensity: intensity)) } catch {}
                    }
                    try await Task.sleep(nanoseconds: UInt64(releaseDur) * 1_000_000 / UInt64(steps))
                }
                for d in devicesList where !d.isPlaceholder {
                    do { try await osc.send(FlashOff(index: Int32(self.cueSlot(for: d)))) } catch {}
                }
                await MainActor.run { self.lastLog = "/envelope release" }
            } catch {
                print("⚠️ releaseEnvelopeAll error: \(error)")
            }
        }
    }

    // MARK: – Strobe control
    private func startStrobe() {
        strobeTask?.cancel()
        strobeTask = Task.detached { [weak self] in
            guard let self = self else { return }

            // Constants controlling the strobe oscillation and update rate
            let oscillationHz: Float = 5        // 5 Hz brightness waveform
            let updateHz: Float = 12            // send ~12 frames per second
            let updateIntervalNs = UInt64(1_000_000_000 / updateHz)

            await MainActor.run { self.lastLog = "⚡️ Strobe active (12 Hz updates)" }
            do {
                let osc = try await self.broadcasterTask.value
                let devicesList = await self.devices

                // Start at -π/2 so the first frame begins at minimum
                // intensity and ramps upward rather than starting in the
                // middle of the waveform.
                var phase: Float = -.pi / 2
                let twoPi: Float = .pi * 2

                while await self.strobeActive {
                    let intensity = 0.5 * (1 + sin(phase))

                    for d in devicesList where !d.isPlaceholder {
                        try? await osc.send(
                            FlashOn(index: Int32(self.cueSlot(for: d)), intensity: Float32(intensity))
                        )
                    }

                    phase += twoPi * oscillationHz / updateHz
                    if phase >= twoPi { phase -= twoPi }

                    try? await Task.sleep(nanoseconds: updateIntervalNs)
                }

                for d in devicesList where !d.isPlaceholder {
                    do { try await osc.send(FlashOff(index: Int32(self.cueSlot(for: d)))) } catch {}
                }
            } catch {
                print("⚠️ startStrobe error: \(error)")
            }
            await MainActor.run { self.lastLog = "⚡️ Strobe stopped" }
        }
    }

    private func stopStrobe() {
        let task = strobeTask
        strobeTask = nil
        task?.cancel()

        Task.detached { [weak self] in
            guard let self = self else { return }
            await MainActor.run {
                for ch in 0..<16 {
                    self.midi.setChannel(ch + 1)
                    self.midi.sendControlChange(1, value: 0)
                }
                self.midi.setChannel(self.outputChannel)
            }
        }
    }

    private func startSlowStrobe() {
        slowStrobeTask?.cancel()
        slowStrobeTask = Task.detached { [weak self] in
            guard let self = self else { return }

            // Constants controlling the slow strobe oscillation and update rate
            let oscillationHz: Float = 1.25       // same 800 ms period as before
            let updateHz: Float = 12              // send ~12 frames per second
            let updateIntervalNs = UInt64(1_000_000_000 / updateHz)

            await MainActor.run { self.lastLog = "⚡️ Slow Strobe active (12 Hz updates)" }
            do {
                let osc = try await self.broadcasterTask.value
                let devicesList = await self.devices

                // Offset phase so the strobe ramps up from darkness
                var phase: Float = -.pi / 2
                let twoPi: Float = .pi * 2

                while await self.slowStrobeActive {
                    let intensity = 0.5 * (1 + sin(phase))

                    for d in devicesList where !d.isPlaceholder {
                        try? await osc.send(
                            FlashOn(index: Int32(self.cueSlot(for: d)), intensity: Float32(intensity))
                        )
                    }

                    phase += twoPi * oscillationHz / updateHz
                    if phase >= twoPi { phase -= twoPi }

                    try? await Task.sleep(nanoseconds: updateIntervalNs)
                }

                for d in devicesList where !d.isPlaceholder {
                    do { try await osc.send(FlashOff(index: Int32(self.cueSlot(for: d)))) } catch {}
                }
            } catch {
                print("⚠️ startSlowStrobe error: \(error)")
            }
            await MainActor.run { self.lastLog = "⚡️ Slow Strobe stopped" }
        }
    }

    private func stopSlowStrobe() {
        let task = slowStrobeTask
        slowStrobeTask = nil
        task?.cancel()

        Task.detached { [weak self] in
            guard let self = self else { return }
            await MainActor.run {
                for ch in 0..<16 {
                    self.midi.setChannel(ch + 1)
                    self.midi.sendControlChange(1, value: 0)
                }
                self.midi.setChannel(self.outputChannel)
            }
        }
    }

    private func startGlowRamp() {
        glowRampTask?.cancel()
        glowRampTask = Task.detached { [weak self] in
            guard let self = self else { return }

            let oscillationHz: Float = 0.625      // half speed of medium strobe
            let updateHz: Float = 12
            let updateIntervalNs = UInt64(1_000_000_000 / updateHz)

            await MainActor.run { self.lastLog = "⚡️ Glow Ramp active (12 Hz updates)" }
            do {
                let osc = try await self.broadcasterTask.value
                let devicesList = await self.devices

                // Begin at minimum brightness so the ramp grows from dark
                var phase: Float = -.pi / 2
                let twoPi: Float = .pi * 2

                while await self.glowRampActive {
                    let intensity = 0.5 * (1 + sin(phase))

                    for d in devicesList where !d.isPlaceholder {
                        try? await osc.send(
                            FlashOn(index: Int32(self.cueSlot(for: d)), intensity: Float32(intensity))
                        )
                    }

                    phase += twoPi * oscillationHz / updateHz
                    if phase >= twoPi { phase -= twoPi }

                    try? await Task.sleep(nanoseconds: updateIntervalNs)
                }

                for d in devicesList where !d.isPlaceholder {
                    do { try await osc.send(FlashOff(index: Int32(self.cueSlot(for: d)))) } catch {}
                }
            } catch {
                print("⚠️ startGlowRamp error: \(error)")
            }
            await MainActor.run { self.lastLog = "⚡️ Glow Ramp stopped" }
        }
    }

    private func stopGlowRamp() {
        let task = glowRampTask
        glowRampTask = nil
        task?.cancel()

        Task.detached { [weak self] in
            guard let self = self else { return }
            await MainActor.run {
                for ch in 0..<16 {
                    self.midi.setChannel(ch + 1)
                    self.midi.sendControlChange(1, value: 0)
                }
                self.midi.setChannel(self.outputChannel)
            }
        }
    }

    private func startSlowGlowRamp() {
        slowGlowRampTask?.cancel()
        slowGlowRampTask = Task.detached { [weak self] in
            guard let self = self else { return }

            let oscillationHz: Float = 0.3125     // half speed of glow ramp
            let updateHz: Float = 12
            let updateIntervalNs = UInt64(1_000_000_000 / updateHz)

            await MainActor.run { self.lastLog = "⚡️ Slow Glow Ramp active (12 Hz updates)" }
            do {
                let osc = try await self.broadcasterTask.value
                let devicesList = await self.devices

                // Offset start to -π/2 for an initial ramp-up from darkness
                var phase: Float = -.pi / 2
                let twoPi: Float = .pi * 2

                while await self.slowGlowRampActive {
                    let intensity = 0.5 * (1 + sin(phase))

                    for d in devicesList where !d.isPlaceholder {
                        try? await osc.send(
                            FlashOn(index: Int32(self.cueSlot(for: d)), intensity: Float32(intensity))
                        )
                    }

                    phase += twoPi * oscillationHz / updateHz
                    if phase >= twoPi { phase -= twoPi }

                    try? await Task.sleep(nanoseconds: updateIntervalNs)
                }

                for d in devicesList where !d.isPlaceholder {
                    do { try await osc.send(FlashOff(index: Int32(self.cueSlot(for: d)))) } catch {}
                }
            } catch {
                print("⚠️ startSlowGlowRamp error: \(error)")
            }
            await MainActor.run { self.lastLog = "⚡️ Slow Glow Ramp stopped" }
        }
    }

    private func stopSlowGlowRamp() {
        let task = slowGlowRampTask
        slowGlowRampTask = nil
        task?.cancel()

        Task.detached { [weak self] in
            guard let self = self else { return }
            await MainActor.run {
                for ch in 0..<16 {
                    self.midi.setChannel(ch + 1)
                    self.midi.sendControlChange(1, value: 0)
                }
                self.midi.setChannel(self.outputChannel)
            }
        }
    }
    
    // MARK: – Build only  🔨
    /// Build the app for a single device slot.
    public func build(device: ChoirDevice) {
        statuses[device.id] = .clean
        let slot = cueSlot(for: device)
        Task.detached {
            guard let projectURL = Self.resolveFlutterProjectURL() else {
                await MainActor.run {
                    self.statuses[device.id] = .buildFailed
                    self.lastLog = "⚠️ Could not locate Software/Singer-Client/ for flutter build"
                }
                return
            }
            let args = ["build", "ios", "--release", "--dart-define=SLOT=\(slot)"]
            let proc = Process()
            proc.launchPath = "/usr/bin/env"
            proc.arguments = ["flutter"] + args
            proc.currentDirectoryURL = projectURL
            do {
                try proc.run()
                proc.waitUntilExit()
                let success = proc.terminationStatus == 0
                await MainActor.run { self.statuses[device.id] = success ? .buildReady : .buildFailed }
            } catch {
                await MainActor.run { self.statuses[device.id] = .buildFailed }
            }
        }
    }

    /// Build all devices in parallel.
    public func buildAll() {
        for device in devices where !device.isPlaceholder {
            build(device: device)
        }
    }

    // MARK: – Run only  ▶️
    /// Run the app on a single device slot (must be built).
    public func run(device: ChoirDevice) {
        guard statuses[device.id] == .buildReady else { return }
        guard let projectURL = Self.resolveFlutterProjectURL() else {
            statuses[device.id] = .runFailed
            lastLog = "⚠️ Could not locate Software/Singer-Client/ for flutter run"
            return
        }
        // terminate any existing run process
        if let prev = runProcesses[device.id] {
            prev.terminate()
            runProcesses[device.id] = nil
        }
        let slot = cueSlot(for: device)
        let args = ["run", "-d", device.udid, "--release", "--dart-define=SLOT=\(slot)"]
        let proc = Process()
        proc.launchPath = "/usr/bin/env"
        proc.arguments = ["flutter"] + args
        proc.currentDirectoryURL = projectURL
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        proc.terminationHandler = { p in
            Task { @MainActor in
                if p.terminationStatus == 0 {
                    // process exited (app disconnected)
                    self.statuses[device.id] = .lostConnection
                    self.run(device: device)
                } else {
                    self.statuses[device.id] = .runFailed
                }
            }
        }
        do {
            try proc.run()
            runProcesses[device.id] = proc
            statuses[device.id] = .live
        } catch {
            statuses[device.id] = .runFailed
        }
    }

    /// Run all devices that are build-ready.
    public func runAll() {
        for device in devices where !device.isPlaceholder && statuses[device.id] == .buildReady {
            run(device: device)
        }
    }

    @discardableResult
    public func playAll() -> [ChoirDevice] {
        guard ensureArmedForCue("sending cues") else { return devices }
        for idx in devices.indices where !devices[idx].isPlaceholder {
            devices[idx].torchOn = true
            let slot = cueSlot(for: devices[idx])
            Task.detached { [weak self] in
                guard let self = self else { return }
                do {
                    let osc = try await self.broadcasterTask.value
                    try await osc.send(FlashOn(index: Int32(slot), intensity: 1))
                } catch {
                    print("Error sending FlashOn for slot \(slot): \(error)")
                }
            }
        }
        print("[ConsoleState] All torches turned on")
        updateAnyTorchOn()
        return devices
    }

    @discardableResult
    public func blackoutAll() -> [ChoirDevice] {
        for idx in devices.indices where !devices[idx].isPlaceholder {
            devices[idx].torchOn = false
        }
        panicAllStop()
        updateAnyTorchOn()
        return devices
    }

    /// Toggle all torches on or off depending on the current state.
    public func toggleAllTorches() {
        if isAnyTorchOn {
            _ = blackoutAll()
        } else {
            _ = playAll()
        }
    }
    
    // MARK: – Dynamic device management  📱
    /// Add a new device at runtime. Assigns next available zero-based id and initializes status.
    public func addDevice(name: String, ip: String, udid: String) {
        guard let index = devices.firstIndex(where: { $0.udid.isEmpty && $0.ip.isEmpty }) else {
            lastLog = "⚠️ All 36 seats are already reserved"
            return
        }
        devices[index].name = name
        devices[index].ip = ip
        devices[index].udid = udid
        devices[index].isPlaceholder = false
        statuses[devices[index].id] = .clean
        if let seat = StageConsoleLayout.seat(for: devices[index].listeningSlot) {
            lastLog = "➕ Registered \(seat.displayLabel)"
        } else {
            lastLog = "➕ Registered slot \(devices[index].listeningSlot)"
        }
    }
    
    /// Remove a device by its id, reindexes remaining devices.
    public func removeDevice(id: Int) {
        guard let index = devices.firstIndex(where: { $0.id == id }) else { return }
        let slot = devices[index].listeningSlot
        devices[index].name = ""
        devices[index].ip = ""
        devices[index].udid = ""
        devices[index].torchOn = false
        devices[index].audioPlaying = false
        devices[index].micActive = false
        devices[index].midiChannels = ChoirDevice.defaultChannelMap[slot] ?? [10]
        devices[index].isPlaceholder = false
        statuses[id] = .clean
    }

    /// Toggle listening for a MIDI channel on a device
    public func toggleDeviceChannel(_ deviceId: Int, _ channel: Int) {
        guard let idx = devices.firstIndex(where: { $0.id == deviceId }) else { return }
        var dev = devices[idx]
        if dev.midiChannels.contains(channel) {
            dev.midiChannels.remove(channel)
        } else {
            dev.midiChannels.insert(channel)
        }
        devices[idx] = dev
        logMidi("Slot \(deviceId + 1) toggle MIDI Ch \(channel)")
    }

    /// Assign a new listening slot to a specific device at runtime.
    /// Updates the local model and sends a unicast OSC message to notify the client.
    public func assignSlot(device: ChoirDevice, slot: Int) {
        guard !isBenchSession, !isChangingSession else {
            lastLog = "Bench routes are pinned. Return to production SAFE before reassigning a phone."
            return
        }
        guard let idx = devices.firstIndex(where: { $0.id == device.id }) else { return }
        devices[idx].listeningSlot = slot
        Task { [diagnostics] in
            await diagnostics.record(
                .slotAssignmentRequested,
                slot: slot,
                message: "Manual slot assignment for device #\(device.id + 1)"
            )
        }
        Task.detached { [weak self] in
            guard let self = self else { return }
            do {
                let osc = try await self.broadcasterTask.value
                let msg = SetSlot(slot: Int32(slot))
                try await osc.sendUnicast(msg.encode(), toIP: device.ip)
                await MainActor.run { self.lastLog = "/set-slot [\(device.ip), \(slot)]" }
            } catch {
                await MainActor.run { self.lastLog = "⚠️ Failed to send set-slot to device at \(device.ip)" }
            }
        }
    }

    /// Update device info when a /hello is received from a client
    @MainActor
    func deviceDiscovered(slot: Int, ip: String, deviceId: String?) {
        guard slot > 0 && slot <= devices.count else { return }
        guard canonicalSlots.contains(slot) else {
            Task { [diagnostics] in
                await diagnostics.record(
                    .unknownSender,
                    slot: slot,
                    ipAddress: ip,
                    message: "Ignored /hello for non-performance slot"
                )
            }
            return
        }
        let idx = resolvedDeviceIndex(forDiscoveredSlot: slot, deviceId: deviceId) ?? (slot - 1)
        guard devices.indices.contains(idx) else { return }
        devices[idx].ip = ip
        if let deviceId, !deviceId.isEmpty {
            devices[idx].udid = deviceId
        }
        devices[idx].listeningSlot = slot
        statuses[devices[idx].id] = .live
        lastHello[slot] = Date()
        lastHelloProbe.removeValue(forKey: slot)
        rebuildLastTriggerCueSnapshot()
        lastLog = "📳 Device \(slot) announced at \(ip)"
    }
}

// MARK: - Lifecycle helpers

extension ConsoleState {
    private func resolvedDeviceIndex(forDiscoveredSlot slot: Int, deviceId: String?) -> Int? {
        if let deviceId, !deviceId.isEmpty,
           let idx = devices.firstIndex(where: { $0.udid == deviceId }) {
            return idx
        }
        if let idx = devices.firstIndex(where: { !$0.isPlaceholder && $0.listeningSlot == slot }) {
            return idx
        }
        let fallback = slot - 1
        guard devices.indices.contains(fallback) else { return nil }
        return fallback
    }

    nonisolated private static func resolveFlutterProjectURL() -> URL? {
        let fileManager = FileManager.default
        let sourceRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // ViewModel
            .deletingLastPathComponent() // FlashlightsInTheDark_MacOS
            .deletingLastPathComponent() // Conductor-MacOS
            .deletingLastPathComponent() // Software
            .deletingLastPathComponent() // repo root

        let initialCandidates = [
            URL(fileURLWithPath: fileManager.currentDirectoryPath),
            Bundle.main.bundleURL,
            Bundle.main.bundleURL.deletingLastPathComponent(),
            Bundle.main.resourceURL,
            sourceRoot
        ].compactMap { $0 }

        var seen = Set<String>()
        for candidate in initialCandidates {
            var cursor = candidate
            for _ in 0..<6 {
                let repoCandidate = cursor.appendingPathComponent("Software/Singer-Client", isDirectory: true)
                let pubspec = repoCandidate.appendingPathComponent("pubspec.yaml")
                if fileManager.fileExists(atPath: pubspec.path) {
                    return repoCandidate
                }

                let directPubspec = cursor.appendingPathComponent("pubspec.yaml")
                if cursor.lastPathComponent == "Singer-Client",
                   fileManager.fileExists(atPath: directPubspec.path) {
                    return cursor
                }

                let key = cursor.standardizedFileURL.path
                if !seen.insert(key).inserted {
                    break
                }

                let parent = cursor.deletingLastPathComponent()
                if parent.path == cursor.path {
                    break
                }
                cursor = parent
            }
        }

        return nil
    }

    /// Restore the most recent session devices from UserDefaults.
    /// Returns nil if no session data was saved.
    static func restoreLastSession() -> [ChoirDevice]? {
        let defaults = UserDefaults.standard
        guard let data = defaults.data(forKey: "lastSession") else { return nil }
        if let session = try? JSONDecoder().decode([ChoirDevice].self, from: data) {
            return session
        }
        return nil
    }
    /// Idempotent network bootstrap for `.task {}` in ContentView.
    @MainActor
    public func startNetwork() async {
        guard networkingAllowed else { return }
        guard !isBroadcasting else { return }
        isBroadcasting = true
        showSessionId = UUID().uuidString
        isArmed = false
        panicLatched = false
        preparationStatus = "Select a section and Prepare"
        preparedEventId = nil
        clientReadiness.removeAll()
        phoneOutputStatus.removeAll()
        conflictingSlots.removeAll()
        cueAcknowledgements.removeAll()
        lastHello.removeAll()
        lastAckTimes.removeAll()
        pendingSyncRequests.removeAll()
        if wakeActivity == nil {
            wakeActivity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled, .idleDisplaySleepDisabled], reason: "Flashlights rehearsal controller")
            wakeProtectionActive = true
        }
        preflightWarning = nil
        slotSyncCalibrations.removeAll()
        refreshSyncMetrics()
        lastTriggerDispatchDurationMs = 0
        medianCueAckLatencyMs = 0
        lastLog = "🛰  Starting conductor session \(showSessionId.prefix(8))"
        do {
            let broadcaster = try await broadcasterTask.value
            await broadcaster.registerHelloHandler { [weak self] slot, ip, udid in
                Task { @MainActor in
                    self?.deviceDiscovered(slot: slot, ip: ip, deviceId: udid)
                }
            }
            await broadcaster.registerAckHandler { [weak self] ack in
                Task { @MainActor in
                    self?.receiveCueAck(ack)
                }
            }
            await broadcaster.registerReadinessHandler { [weak self] readiness in
                Task { @MainActor in self?.receiveReadiness(readiness) }
            }
            await broadcaster.registerOutputStatusHandler { [weak self] status in
                Task { @MainActor in
                    guard let self, status.sessionId == self.showSessionId,
                          !self.conflictingSlots.contains(status.slot),
                          self.clientReadiness[status.slot]?.deviceId == status.deviceId else { return }
                    if let previous = self.phoneOutputStatus[status.slot], previous.sequence >= status.sequence { return }
                    self.phoneOutputStatus[status.slot] = status
                }
            }
            await broadcaster.registerTapHandler { [weak self] in
                Task { @MainActor in
                    self?.tapReceived()
                }
            }
            await broadcaster.registerSyncReplyHandler { [weak self] reply, ip, receivedAtMs, filteredOffset in
                Task { @MainActor in
                    self?.handleSyncReply(reply, ip: ip, receivedAtMs: receivedAtMs, filteredOffset: filteredOffset)
                }
            }
            await broadcaster.configureConcert(
                showSessionId: showSessionId,
                protocolVersion: Int32(protocolVersion),
                expectedDeviceCount: expectedDeviceCount,
                showHash: rehearsalShow?.showHash ?? "",
                benchDeviceIds: benchRoster?.deviceIdsBySlot
            )
            await broadcaster.setArmed(isArmed)
            try await broadcaster.start()

            heartbeatTimer = Timer.scheduledTimer(withTimeInterval: heartbeatTimerInterval, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.checkHeartbeats()
                }
            }
            scheduleDiscoveryRefreshTimer()
            startConductorHelloLoop()
            startSyncLoop()
            startMetricsLoop()
            ensembleTimer?.invalidate()
            ensembleTimer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.serviceAvailableEnsemble(position: self.ensemblePosition)
                }
            }
            RunLoop.main.add(ensembleTimer!, forMode: .common)
            lastLog = "🛰  \(sessionScopeLabel) · Session \(showSessionId.prefix(8)) · SAFE"
        } catch let err as POSIXError where err.code == .EHOSTDOWN {
            lastLog = "⚠️ No active network interface"
            isBroadcasting = false
        } catch {
            lastLog = "⚠️ Network start failed: \(error)"
            latestNetworkFailure = String(reflecting: error)
            isBroadcasting = false
        }
    }

    /// Gracefully cancel background tasks when the app resigns active.
    @MainActor
    public func shutdown() {
        cancelPerformanceWork()
        if let wakeActivity {
            ProcessInfo.processInfo.endActivity(wakeActivity)
            self.wakeActivity = nil
        }
        wakeProtectionActive = false
        isBroadcasting = false
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil
        conductorHelloTimer?.invalidate()
        conductorHelloTimer = nil
        conductorHelloStartedAt = nil
        syncTimer?.invalidate()
        syncTimer = nil
        Task { [weak self] in
            guard let self else { return }
            let broadcaster = try? await self.broadcasterTask.value
            await broadcaster?.stopClockProbes()
        }
        metricsTimer?.invalidate()
        metricsTimer = nil
        discoveryRefreshTimer?.invalidate()
        discoveryRefreshTimer = nil
        discoveryRefreshInFlight = false
        lastDiscoveryRefresh = nil
        validationTask?.cancel()
        validationTask = nil
        isValidationRunning = false
        validationCurrentEventID = nil
        isArmed = false
    }

    private func checkHeartbeats() {
        let now = Date()
        for slot in performanceSlots {
            let idx = slot - 1
            guard idx >= 0 && idx < devices.count else { continue }
            let lastSeen = lastHello[slot]
            if let lastSeen {
                let gap = now.timeIntervalSince(lastSeen)
                if gap <= heartbeatGraceInterval {
                    if statuses[idx] == .lostConnection {
                        statuses[idx] = .live
                        Task { [diagnostics] in
                            await diagnostics.record(
                                .heartbeatRecovered,
                                slot: slot,
                                message: "Recovered after \(Int(gap))s gap"
                            )
                        }
                    }
                    continue
                }
            }

            if statuses[idx] != .lostConnection {
                statuses[idx] = .lostConnection
                let gapDescription: String
                if let lastSeen {
                    let gap = now.timeIntervalSince(lastSeen)
                    gapDescription = "\(Int(gap))s without /hello"
                } else {
                    gapDescription = "No /hello received yet"
                }
                Task { [diagnostics] in
                    await diagnostics.record(
                        .heartbeatLost,
                        slot: slot,
                        message: gapDescription
                    )
                }
            }

            let lastProbe = lastHelloProbe[slot] ?? .distantPast
            if now.timeIntervalSince(lastProbe) >= heartbeatProbeSpacing {
                lastHelloProbe[slot] = now
                Task.detached { [weak self] in
                    guard let self = self else { return }
                    do {
                        let broadcaster = try await self.broadcasterTask.value
                        await broadcaster.requestHello(forSlot: slot)
                    } catch {
                        await self.diagnostics.record(
                            .sendFailed,
                            slot: slot,
                            message: "Heartbeat probe error: \(error.localizedDescription)"
                        )
                    }
                }
                triggerDiscoveryRefresh(reason: .slot(slot))
            }
        }
    }

    private func scheduleDiscoveryRefreshTimer() {
        discoveryRefreshTimer?.invalidate()
        let timer = Timer(timeInterval: discoveryRefreshInterval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.triggerDiscoveryRefresh(reason: .periodic)
            }
        }
        timer.tolerance = discoveryRefreshInterval * 0.2
        discoveryRefreshTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func startConductorHelloLoop() {
        conductorHelloTimer?.invalidate()
        conductorHelloStartedAt = Date()
        sendConductorHelloTick()
        let timer = Timer(timeInterval: conductorHelloInterval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.sendConductorHelloTick()
            }
        }
        timer.tolerance = conductorHelloInterval * 0.2
        conductorHelloTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func startSyncLoop() {
        syncTimer?.invalidate(); syncTimer = nil
        Task { [weak self] in
            guard let self else { return }
            let broadcaster = try? await self.broadcasterTask.value
            await broadcaster?.startClockProbes()
        }
    }

    private func sendConductorHelloTick() {
        let connected = connectedPerformanceDeviceCount
        if connected >= expectedDeviceCount {
            preflightWarning = nil
        } else if let started = conductorHelloStartedAt,
                  Date().timeIntervalSince(started) > conductorHandshakeTimeout {
            preflightWarning = "Handshake timeout: \(connected)/\(expectedDeviceCount) connected"
        }

        Task.detached { [weak self] in
            guard let self else { return }
            do {
                let broadcaster = try await self.broadcasterTask.value
                try await broadcaster.broadcastConductorHello()
            } catch {
                await self.diagnostics.record(
                    .sendFailed,
                    message: "Conductor /hello failed: \(error.localizedDescription)"
                )
            }
        }
    }

    private func sendSyncTick(referenceMs: Double? = nil) {
        // Clock probes always use actual send time, never a musical reference.
        Task { [weak self] in
            guard let self else { return }
            let broadcaster = try? await self.broadcasterTask.value
            await broadcaster?.sendClockProbe()
        }
    }

    private func startMetricsLoop() {
        metricsTimer?.invalidate()
        let interval = showModeEnabled ? 2.0 : 1.0
        metricsTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshMetricsSnapshot()
            }
        }
        refreshMetricsSnapshot()
    }

    private func handleSyncReply(_ reply: ClientSyncReply, ip: String, receivedAtMs: Double, filteredOffset: Double?) {
        let conductorReceivedAtMs = receivedAtMs
        let t1 = Double(reply.conductorSentAtMs)
        let t2 = Double(reply.clientReceivedAtMs)
        let t3 = Double(reply.clientSentAtMs)
        let t4 = conductorReceivedAtMs

        let measuredRTT = (t4 - t1) - (t3 - t2)
        if measuredRTT.isFinite {
            latestClockProbe[reply.slot] = "latest RTT \(Int(measuredRTT))ms"
            clockLogger.notice("Clock slot \(reply.slot, privacy: .public): RTT \(measuredRTT, privacy: .public) ms")
        }
        guard let sample = RehearsalProtocol.calibration(t1: t1, t2: t2, t3: t3, t4: t4) else { return }
        let rttMs = sample.rtt
        guard let offsetMs = filteredOffset else { return }
        // Match the installed phone's admission threshold. A noisy rejected
        // probe must not evict a recent usable calibration or extend its age.
        guard EnsembleRecoveryPolicy.clockUsable(age: 0, rtt: rttMs) else { return }

        slotSyncCalibrations[reply.slot] = SlotSyncCalibration(
            slot: reply.slot,
            offsetMs: offsetMs,
            rttMs: rttMs,
            updatedAt: Date(timeIntervalSince1970: receivedAtMs / 1000)
        )
        refreshSyncMetrics()
        refreshPreparationStatus()

    }

    private func refreshMetricsSnapshot() {
        if let slot = diagnosticSlot, phoneOutputStatus[slot]?.isFresh(at: Date()) != true {
            diagnosticMessage = "TEST stopped · phone feedback disconnected or stale"
            panicAllStop()
        }
        refreshPreparationStatus()
        Task.detached { [weak self] in
            guard let self else { return }
            let diagnosticsSnapshot = await self.diagnostics.snapshot()
            let broadcaster = try? await self.broadcasterTask.value
            let routeMetrics: CueSendMetricsSnapshot?
            if let broadcaster {
                routeMetrics = await broadcaster.metricsSnapshot()
            } else {
                routeMetrics = nil
            }

            await MainActor.run {
                self.unknownSenderEvents = diagnosticsSnapshot.unknownSenderCount
                self.totalSendFailures = diagnosticsSnapshot.totalSendFailed
                self.packetRatePerSecond = routeMetrics?.packetsPerSecond ?? diagnosticsSnapshot.packetsPerSecond
                self.interfaceHealthSummary = diagnosticsSnapshot.interfaceSummaries
                self.performanceInterfaces = OscBroadcaster.availablePerformanceInterfaces
                self.latestNetworkFailure = diagnosticsSnapshot.events.last(where: {
                    $0.timestamp >= self.networkDiagnosticSince &&
                    (($0.kind == .sendFailed && $0.interfaceName != nil) || $0.kind == .broadcasterInterfaceFailed)
                })?.message ?? ""
            }
        }
    }

    private func triggerDiscoveryRefresh(reason: DiscoveryRefreshReason) {
        if discoveryRefreshInFlight { return }

        let now = Date()
        if let last = lastDiscoveryRefresh,
           now.timeIntervalSince(last) < minimumDiscoveryRefreshSpacing,
           reason.shouldRespectSpacing {
            return
        }

        discoveryRefreshInFlight = true
        lastDiscoveryRefresh = now

        if reason.shouldLog {
            lastLog = "🔄 Refreshing connections\(reason.logSuffix)"
            Task { [diagnostics] in
                await diagnostics.record(
                    .manualRefresh,
                    message: "Discovery refresh\(reason.logSuffix)"
                )
            }
        }

        Task.detached { [weak self] in
            guard let self else { return }
            do {
                let broadcaster = try await self.broadcasterTask.value
                try await broadcaster.discoverKnownDevices()
                await MainActor.run {
                    if reason.shouldLog {
                        self.lastLog = "📡 Connections refreshed\(reason.logSuffix)"
                    }
                    self.discoveryRefreshInFlight = false
                }
                await self.diagnostics.record(
                    .manualRefresh,
                    message: "Discovery refresh\(reason.logSuffix) complete"
                )
            } catch {
                await MainActor.run {
                    self.lastLog = "⚠️ Discovery refresh failed: \(error.localizedDescription)"
                    self.discoveryRefreshInFlight = false
                }
                await self.diagnostics.record(
                    .manualRefresh,
                    message: "Discovery refresh\(reason.logSuffix) failed: \(error.localizedDescription)"
                )
            }
        }
    }

    private func performNetworkInterfaceRefresh(reason: String) {
        Task.detached { [weak self] in
            guard let self else { return }
            do {
                let broadcaster = try await self.broadcasterTask.value
                await self.diagnostics.record(
                    .manualRefresh,
                    message: "Network interface refresh (\(reason))"
                )
                await broadcaster.refreshNetworkInterfaces(reason: reason)
                await self.diagnostics.record(
                    .manualRefresh,
                    message: "Network interface refresh complete (\(reason))"
                )
            } catch {
                await self.diagnostics.record(
                    .manualRefresh,
                    message: "Network interface refresh failed (\(reason)): \(error.localizedDescription)"
                )
                await MainActor.run {
                    self.lastLog = "⚠️ Network interface refresh failed: \(error.localizedDescription)"
                }
            }
        }
    }
}

private enum DiscoveryRefreshReason {
    case periodic
    case manual
    case slot(Int)

    var logSuffix: String {
        switch self {
        case .periodic:
            return ""
        case .manual:
            return " (manual)"
        case let .slot(slot):
            return " · slot #\(slot)"
        }
    }

    var shouldLog: Bool {
        switch self {
        case .periodic:
            return false
        case .manual, .slot:
            return true
        }
    }

    var shouldRespectSpacing: Bool {
        switch self {
        case .manual:
            return false
        case .periodic, .slot:
            return true
        }
    }
}

// MARK: - Trigger Timeline & Cue Playback
extension ConsoleState {
    private func loadEventRecipes() {
        do {
            let recipes = try eventLoader.loadRecipes()
            eventRecipes = recipes
            currentEventIndex = 0
            eventLoadError = nil
            if let first = recipes.first {
                lastLog = "Loaded \(recipes.count) trigger points · Next: Trigger #\(first.id)"
            }
        } catch {
            eventRecipes = []
            currentEventIndex = 0
            eventLoadError = "Trigger-point bundle missing or unreadable"
            lastLog = "⚠️ Unable to load trigger points"
        }
    }

    private func loadShowProfiles() {
        do {
            let manifest = try showProfileLoader.loadManifest()
            showProfileManifest = manifest
            activeShowProfile = manifest.activeProfile
        } catch {
            showProfileManifest = nil
            activeShowProfile = nil
        }
    }

    public func refreshAudioOutputs() {
        let devices = primerAudioEngine.availableOutputDevices()
        audioOutputDevices = devices
        let current = primerAudioEngine.currentOutputDeviceID()
        if current != selectedAudioDeviceID {
            selectedAudioDeviceID = current
        }
    }

    /// Last time a client at the specified slot sent a /hello message.
    public func lastHelloDate(forSlot slot: Int) -> Date? {
        lastHello[slot]
    }

    /// Last time a client at the specified slot acknowledged a command.
    public func lastAckDate(forSlot slot: Int) -> Date? {
        lastAckTimes[slot]
    }

    /// Attempts to infer the primary colour group for a slot number.
    public func colorForSlot(_ slot: Int) -> PrimerColor? {
        for color in PrimerColor.allCases {
            if slots(for: color).contains(slot) {
                return color
            }
        }
        return nil
    }

    /// Sends a discovery ping to prompt the specified slot to announce itself.
    public func pingSlot(_ slot: Int) {
        Task.detached { [weak self] in
            guard let self else { return }
            do {
                await self.diagnostics.record(
                    .manualRefresh,
                    slot: slot,
                    message: "Manual ping"
                )
                let broadcaster = try await self.broadcasterTask.value
                await broadcaster.requestHello(forSlot: slot)
                await MainActor.run {
                    self.lastLog = "📡 Pinged slot #\(slot)"
                }
            } catch {
                await MainActor.run {
                    self.lastLog = "⚠️ Ping slot #\(slot) failed: \(error.localizedDescription)"
                }
            }
        }
    }

    public func refreshConnections() {
        guard isBroadcasting else {
            lastLog = "⚠️ Network is paused"
            return
        }
        performNetworkInterfaceRefresh(reason: "manual UI refresh")
        triggerDiscoveryRefresh(reason: .manual)
    }

    public func exportNetworkLog() {
        Task.detached { [weak self] in
            guard let self else { return }
            do {
                await self.diagnostics.record(
                    .manualExport,
                    message: "Export initiated"
                )
                let url = try await self.diagnostics.export()
                await self.diagnostics.record(
                    .manualExport,
                    message: "Exported to \(url.lastPathComponent)"
                )
                await MainActor.run {
                    self.lastLog = "📝 Network log saved to \(url.path)"
                }
            } catch {
                await self.diagnostics.record(
                    .manualExport,
                    message: "Export failed: \(error.localizedDescription)"
                )
                await MainActor.run {
                    self.lastLog = "⚠️ Log export failed: \(error.localizedDescription)"
                }
            }
        }
    }

    public func networkDiagnosticsSnapshot() async -> NetworkDiagnosticsSnapshot {
        await diagnostics.snapshot()
    }

    public var connectedPerformanceDeviceCount: Int {
        let now = Date()
        return performanceSlots.reduce(into: 0) { count, slot in
            guard let last = lastHello[slot],
                  now.timeIntervalSince(last) <= heartbeatGraceInterval else { return }
            count += 1
        }
    }

    public var canArmStrict: Bool {
        !isBenchSession && canArmCurrentSession && expectedDeviceCount == ConcertProtocol.expectedDeviceCount
    }

    public var canArmCurrentSession: Bool {
        diagnosticSlot == nil && !diagnosticBusy && isBroadcasting && !isChangingSession && !panicLatched && rehearsalShow?.canPerform == true &&
        preparedEventId != nil && preparedDeviceCount == expectedDeviceCount &&
        (isBenchSession ? [2, 6].contains(expectedDeviceCount) : expectedDeviceCount == ConcertProtocol.expectedDeviceCount)
    }

    @discardableResult
    public func armConcertMode(override: Bool = false) -> Bool {
        refreshPreparationStatus()
        if canArmCurrentSession {
            isArmed = true
            preflightWarning = nil
            lastLog = "🔴 ARMED · \(sessionScopeLabel) · Session \(showSessionId.prefix(8))"
            return true
        }
        preflightWarning = "\(preparationStatus) · \(rehearsalPackageStatus)"
        lastLog = "⚠️ Cannot arm: \(preflightWarning!)"
        isArmed = false
        return false
    }

    public func disarmConcertMode() {
        isArmed = false
        cancelPerformanceWork()
        lastLog = "🟢 SAFE · Cues blocked"
    }

    public func panicAllStop() {
        cancelEnsembleWork()
        beatRunID=nil; beatPreparedPosition=nil; beatScheduledStart=nil
        scheduledRehearsalStart = nil
        diagnosticSlot = nil
        diagnosticDeviceId = nil
        stageLightEvent = nil
        stageLightStart = nil
        primerAudioEngine.stopAll()
        stopGeneration += 1
        let stoppedSession = showSessionId
        panicLatched = true
        isArmed = false
        cancelPerformanceWork()
        lastLog = "🛑 STOP latched · start a fresh session to recover"
        guard networkingAllowed else { return }
        Task.detached { [weak self] in
            guard let self else { return }
            do {
                let broadcaster = try await self.broadcasterTask.value
                try await broadcaster.broadcastPanicAllStop()
                await MainActor.run {
                    guard self.showSessionId == stoppedSession else { return }
                    for idx in self.devices.indices where !self.devices[idx].isPlaceholder {
                        self.devices[idx].torchOn = false
                    }
                    self.updateAnyTorchOn()
                    self.lastLog = "🛑 STOP latched · stop sent by broadcast and unicast"
                }
            } catch {
                await MainActor.run {
                    guard self.showSessionId == stoppedSession else { return }
                    self.lastLog = "⚠️ Panic all-stop failed: \(error.localizedDescription)"
                }
            }
        }
    }

    private func cancelPerformanceWork() {
        cueGeneration += 1
        cueTask?.cancel()
        cueTask = nil
        isCueDispatching = false
        prepareTask?.cancel()
        prepareTask = nil
        validationTask?.cancel()
        validationTask = nil
        isValidationRunning = false
        validationCurrentEventID = nil
        envelopeTask?.cancel()
        envelopeTask = nil
        strobeActive = false
        slowStrobeActive = false
        glowRampActive = false
        slowGlowRampActive = false
        for device in devices { _ = nextTorchGeneration(forDeviceID: device.id) }
        preparedEventId = nil
        preparedDeviceCount = 0
        preparationStatus = panicLatched ? "STOP latched · fresh session required" : "Select a section and Prepare"
    }

    public func recoverWithFreshSession() {
        guard !isArmed, !isChangingSession else { return }
        Task { await restartSession(roster: benchRoster) }
    }

    public var benchSelectableSlots: [Int] {
        let now = Date()
        return clientReadiness.values.filter {
            !$0.deviceId.isEmpty && $0.sessionId == showSessionId &&
            $0.showHash == rehearsalShow?.showHash && $0.capability == RehearsalProtocol.capability &&
            $0.epoch == RehearsalProtocol.epoch && now.timeIntervalSince($0.receivedAt) <= 18 &&
            !conflictingSlots.contains($0.slot)
        }.map(\.slot).sorted()
    }

    public func startBenchSession(slotList: String) async {
        guard !isArmed, !isChangingSession, !isCueDispatching else { return }
        let fields = slotList.split(separator: ",", omittingEmptySubsequences: false)
        let slots = fields.compactMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        guard slots.count == fields.count,
              let roster = BenchRoster.capture(slots: slots, clients: clientReadiness,
                  session: showSessionId, hash: rehearsalShow?.showHash ?? "", conflicts: conflictingSlots) else {
            lastLog = "Bench needs exactly 2 or 6 distinct, currently discovered matching phones. Enter their slot numbers."
            return
        }
        await restartSession(roster: roster)
    }

    public func returnToProductionSession() async {
        guard !isArmed, !isChangingSession else { return }
        await restartSession(roster: nil)
    }

    private func restartSession(roster: BenchRoster?) async {
        guard !isChangingSession else { return }
        let stoppingGeneration = stopGeneration
        isChangingSession = true
        defer { isChangingSession = false }
        // Stop the old session before changing the roster. No missing phones are fabricated.
        await stopForTermination()
        guard stoppingGeneration == stopGeneration else {
            lastLog = "STOP received during session change · restart canceled"
            return
        }
        benchRoster = roster
        lastTriggerCueContext = nil
        lastTriggerCueSnapshot = nil
        lastTriggeredEventID = nil
        await startNetwork()
    }

    public func stopForTermination() async {
        cancelEnsembleWork()
        ensembleTimer?.invalidate(); ensembleTimer = nil
        diagnosticSlot = nil
        diagnosticDeviceId = nil
        stageLightEvent = nil
        stageLightStart = nil
        primerAudioEngine.stopAll()
        panicLatched = true
        isArmed = false
        cancelPerformanceWork()
        if networkingAllowed, let broadcaster = try? await broadcasterTask.value {
            try? await broadcaster.broadcastPanicAllStop()
        }
        shutdown()
    }

    private func receiveCueAck(_ ack: ClientCueAck) {
        guard ack.sessionId == showSessionId, ack.terminal else { return }
        let now = Date()
        // Failed ACKs remain failures even if a later duplicate receipt arrives.
        if let (previous, _) = cueAcknowledgements[ack.cueId], !previous.successful { return }
        cueAcknowledgements[ack.cueId] = (ack, now)
        if ack.successful { lastAckTimes[ack.slot] = now }
        if cueAcknowledgements.count > 8192 {
            cueAcknowledgements = cueAcknowledgements.filter { now.timeIntervalSince($0.value.1) < 180 }
        }
        rebuildLastTriggerCueSnapshot()
    }

    func singerLabel(for slot: Int) -> String {
        guard let readiness = clientReadiness[slot],
              let data = readiness.singerProfile.data(using: .utf8),
              let profile = try? JSONSerialization.jsonObject(with: data) as? [String: String],
              let seatID = profile["seat"],
              let seat = PremiereRosterStore().draft.seats.first(where: { $0.id == seatID }),
              !seat.name.isEmpty else { return "Phone \(slot)" }
        return "\(seat.name) · Phone \(slot)"
    }

    private func receiveReadiness(_ readiness: ClientReadiness) {
        guard readiness.sessionId == showSessionId, canonicalSlots.contains(readiness.slot) else { return }
        if let data = readiness.singerProfile.data(using: .utf8),
           let profile = try? JSONSerialization.jsonObject(with: data) as? [String: String],
           let seat = profile["seat"], !seat.isEmpty {
            singerDeviceReports[seat] = "Phone \(readiness.slot) · reported \(profile["platform"] ?? "Unknown") · \(profile["model"] ?? "") · identity claim only"
        }
        if let existing = clientReadiness[readiness.slot], existing.deviceId != readiness.deviceId {
            conflictingSlots.insert(readiness.slot)
        }
        for other in clientReadiness.values where other.slot != readiness.slot && other.deviceId == readiness.deviceId {
            conflictingSlots.formUnion([other.slot, readiness.slot])
        }
        clientReadiness[readiness.slot] = readiness
        if let index = devices.firstIndex(where: { $0.listeningSlot == readiness.slot && $0.udid == readiness.deviceId }),
           let data = readiness.singerProfile.data(using: .utf8),
           let profile = try? JSONSerialization.jsonObject(with: data) as? [String: String],
           let seat = PremiereRosterStore().draft.seats.first(where: { $0.id == profile["seat"] }) {
            devices[index].name = seat.name
        }
        refreshPreparationStatus()
    }

    private func refreshPreparationStatus() {
        guard let preparedEventId else { preparedDeviceCount = 0; return }
        let now = Date()
        preparedDeviceCount = performanceSlots.filter { slot in
            guard !conflictingSlots.contains(slot),
                  let sync = slotSyncCalibrations[slot], now.timeIntervalSince(sync.updatedAt) < 5,
                  sync.rttMs <= 100,
                  let ready = clientReadiness[slot] else { return false }
            if let benchRoster, !benchRoster.contains(slot: slot, deviceId: ready.deviceId) { return false }
            return ready.isReady(session: showSessionId, hash: rehearsalShow?.showHash ?? "", event: preparedEventId, now: now)
        }.count
        preparationStatus = "\(isBenchSession ? "BENCH · " : "")Section \(preparedEventId): \(preparedDeviceCount)/\(expectedDeviceCount) prepared + clock checked"
        if !conflictingSlots.isEmpty { preparationStatus += " · duplicate route/device; fresh session required" }
    }

    public var hasRehearsalPackage: Bool { rehearsalShow != nil }
    public var rehearsalEndpoints: [RehearsalEndpoint] { rehearsalShow?.endpoints ?? [] }
    public func readinessLabel(for slot: Int) -> String {
        if let benchRoster, !benchRoster.slots.contains(slot) { return "Outside bench · no cues" }
        if conflictingSlots.contains(slot) { return "Route conflict" }
        guard let ready = clientReadiness[slot] else { return "Not checked" }
        if let benchRoster, !benchRoster.contains(slot: slot, deviceId: ready.deviceId) { return "Bench phone identity changed" }
        if Date().timeIntervalSince(ready.receivedAt) > 18 { return "Offline" }
        return "\(ready.status) · cue \(ready.preparedEventId)"
    }

    public func prepareCurrentEvent() {
        guard diagnosticSlot == nil, !diagnosticBusy, isBroadcasting, !isChangingSession, !panicLatched, let rehearsalShow, rehearsalShow.valid,
              eventRecipes.indices.contains(currentEventIndex) else {
            lastLog = "Prepare requires a valid V36 package and an active, unlatched session"
            return
        }
        let eventId = eventRecipes[currentEventIndex].id
        preparedEventId = eventId
        refreshPreparationStatus()
        prepareTask?.cancel()
        let session = showSessionId
        prepareTask = Task { [weak self] in
            guard let self else { return }
            do {
                let broadcaster = try await broadcasterTask.value
                let slots = performanceSlots
                let hash = rehearsalShow.showHash
                await withTaskGroup(of: (Int, String?).self) { group in
                    for slot in slots {
                        group.addTask {
                            do {
                                try await broadcaster.sendCue(address: .prepare, slot: Int32(slot),
                                    payload: [RehearsalProtocol.capability, hash,
                                              Int32(RehearsalProtocol.epoch), Int32(eventId)], maxAttempts: 3)
                                return (slot, nil)
                            } catch is CancellationError { return (slot, nil) }
                            catch { return (slot, error.localizedDescription) }
                        }
                    }
                    for await (slot, issue) in group {
                        guard self.showSessionId == session, !self.panicLatched, !Task.isCancelled else {
                            group.cancelAll()
                            return
                        }
                        if let issue { self.lastLog = "Prepare pending on slot \(slot): \(issue)" }
                    }
                }
            } catch is CancellationError { }
            catch { lastLog = "Prepare failed: \(error.localizedDescription)" }
        }
    }

    public func tapTempo(at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        if let last = tapTimes.last, uptime - last > 3 { tapTimes.removeAll() }
        tapTimes.append(uptime)
        tapTimes = Array(tapTimes.suffix(6))
        let intervals = zip(tapTimes.dropFirst(), tapTimes).map { $0.0 - $0.1 }.filter { $0 > 0.2 && $0 < 3 }
        guard !intervals.isEmpty else { return }
        let sorted = intervals.sorted()
        tappedTempoBPM = 60 / sorted[sorted.count / 2]
    }

    public func triggerCurrentEvent(advanceAfterTrigger: Bool = true) {
        triggerCurrentEvent(componentMode: .all, advanceAfterTrigger: advanceAfterTrigger)
    }

    public func triggerCurrentEvent(
        componentMode: EventTrigger.ComponentMode,
        advanceAfterTrigger: Bool = true
    ) {
        guard ensureArmedForCue("triggering events") else { return }
        guard !isCueDispatching else { lastLog = "Cue dispatch in progress"; return }
        guard eventRecipes.indices.contains(currentEventIndex) else {
            lastLog = "⚠️ No event selected"
            return
        }
        let event = eventRecipes[currentEventIndex]
        refreshPreparationStatus()
        guard preparedEventId == event.id, canArmCurrentSession else {
            lastLog = "GO blocked · Prepare the selected section on every phone first"
            return
        }
        lastTriggeredEventID = event.id
        cueTask?.cancel()
        isCueDispatching = true
        cueTask = Task { [weak self] in
            guard let self else { return }
            defer { self.isCueDispatching = false }
            await self.fire(event: event, componentMode: componentMode)
            guard !Task.isCancelled, !self.panicLatched else { return }
            if advanceAfterTrigger {
                self.moveToNextEvent()
                if !self.holdNext { self.prepareCurrentEvent() }
            }
        }
    }

    public func triggerCurrentEventAudioOnly(advanceAfterTrigger: Bool = false) {
        triggerCurrentEvent(componentMode: .audioOnly, advanceAfterTrigger: advanceAfterTrigger)
    }

    public func triggerCurrentEventLightingOnly(advanceAfterTrigger: Bool = false) {
        triggerCurrentEvent(componentMode: .lightingOnly, advanceAfterTrigger: advanceAfterTrigger)
    }

    public func moveToNextEvent() {
        moveEvents(by: 1)
    }

    public func moveToPreviousEvent() {
        moveEvents(by: -1)
    }

    public func moveEvents(by offset: Int) {
        guard !eventRecipes.isEmpty, offset != 0 else { return }
        let target = currentEventIndex + offset
        let clamped = min(max(target, 0), eventRecipes.count - 1)
        currentEventIndex = clamped
    }

    public func focusOnEvent(id: Int) {
        if let idx = eventRecipes.firstIndex(where: { $0.id == id }) {
            currentEventIndex = idx
        }
    }

    public func resendLastTriggeredCueToPendingSlots() { retryLastCue(staff: nil) }

    public func resendLastTriggeredCue(for staff: LightStaff, onlyPending: Bool = true) {
        retryLastCue(staff: staff)
    }

    public func resendLastTriggeredAudioToPendingSlots() { retryLastCue(staff: nil) }
    public func resendLastTriggeredLightingToPendingSlots() { retryLastCue(staff: nil) }

    private func retryLastCue(staff: LightStaff?) {
        guard ensureArmedForCue("retrying cues"), let context = lastTriggerCueContext,
              let snapshot = lastTriggerCueSnapshot,
              let event = eventRecipes.first(where: { $0.id == context.eventId }) else { return }
        let slots = snapshot.slotStatuses.filter {
            $0.state == .pending && (staff == nil || $0.staff == staff)
        }.map(\.slot)
        guard !slots.isEmpty else { lastLog = "No pending receipts"; return }
        cueTask = Task { [weak self] in
            guard let self else { return }
            do {
                let broadcaster = try await broadcasterTask.value
                var sent: Set<Int> = []
                _ = await sendEventTriggerWave(broadcaster: broadcaster, event: event,
                    startAtMs: context.startAtMs, componentMode: context.componentMode,
                    slots: slots, identities: context.identitiesBySlot,
                    intensityOverride: context.intensityScale, sentSlots: &sent)
                lastLog = "Retried original cue; expired cues stay expired. Prepare and GO for a new performance."
            } catch { lastLog = "Retry failed: \(error.localizedDescription)" }
        }
    }

    public func startValidationRun() {
        guard let snapshot = lastTriggerCueSnapshot else {
            lastLog = "Prepare and GO a section before recording its delivery check"
            return
        }
        validationResults.append(TriggerValidationResult(
            sessionScope: sessionScopeLabel,
            eventId: snapshot.eventId, measureText: snapshot.measureText, beatText: snapshot.beatText,
            componentMode: snapshot.componentMode, sentAt: snapshot.sentAt,
            ackedCount: snapshot.ackedCount, pendingCount: snapshot.pendingCount,
            unavailableCount: snapshot.unavailableCount, slotStatuses: snapshot.slotStatuses))
        lastLog = "Recorded section receipt check; physical audio/light verification remains separate"
    }

    public func stopValidationRun() {
        validationTask?.cancel()
        validationTask = nil
        isValidationRunning = false
        validationCurrentEventID = nil
        lastLog = "⏹ Validation stopped"
    }

    public func exportValidationReport() {
        guard !validationResults.isEmpty else {
            lastLog = "⚠️ No validation results to export"
            return
        }

        let timestamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let desktop = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop", isDirectory: true)
        let jsonURL = desktop.appendingPathComponent("flashlights_validation_\(timestamp).json")
        let csvURL = desktop.appendingPathComponent("flashlights_validation_\(timestamp).csv")

        let jsonPayload: [[String: Any]] = validationResults.map { result in
            [
                "sessionScope": result.sessionScope,
                "eventId": result.eventId,
                "measureText": result.measureText,
                "beatText": result.beatText,
                "componentMode": result.componentMode.rawValue,
                "sentAt": ISO8601DateFormatter().string(from: result.sentAt),
                "ackedCount": result.ackedCount,
                "pendingCount": result.pendingCount,
                "unavailableCount": result.unavailableCount,
                "slots": result.slotStatuses.map { slot in
                    [
                        "slot": slot.slot,
                        "staff": slot.staff?.rawValue ?? "",
                        "seatNumber": slot.seatNumber ?? NSNull(),
                        "state": slot.state.rawValue,
                        "latencyMs": slot.latencyMs ?? NSNull(),
                        "failureReason": slot.failureReason ?? NSNull(),
                    ] as [String: Any]
                }
            ]
        }

        do {
            let jsonData = try JSONSerialization.data(withJSONObject: jsonPayload, options: [.prettyPrinted, .sortedKeys])
            try jsonData.write(to: jsonURL)

            var csv = "session_scope,event_id,measure_text,beat_text,component_mode,acked_count,pending_count,unavailable_count\n"
            for result in validationResults {
                csv += "\"\(result.sessionScope)\",\(result.eventId),\(result.measureText),\(result.beatText),\(result.componentMode.rawValue),\(result.ackedCount),\(result.pendingCount),\(result.unavailableCount)\n"
            }
            try csv.write(to: csvURL, atomically: true, encoding: .utf8)
            lastLog = "📝 Validation exported to \(jsonURL.lastPathComponent)"
        } catch {
            lastLog = "⚠️ Validation export failed: \(error.localizedDescription)"
        }
    }

    private func fire(
        event: EventRecipe,
        componentMode: EventTrigger.ComponentMode = .all,
        targetSlots: [Int]? = nil
    ) async {
        guard isArmed, !panicLatched, preparedEventId == event.id, !Task.isCancelled else { return }
        let generation = cueGeneration
        let dispatchMs = Date().timeIntervalSince1970 * 1000.0
        let startAtMs = dispatchMs + Double(eventTriggerLeadTimeMs)
        scheduledRehearsalStart = (event.id, startAtMs)
        let cueIntensity = intensityScale
        let dispatchedSlots = targetSlots ?? performanceSlots
        if componentMode != .audioOnly {
            stageLightEvent = event
            stageLightStart = Date(timeIntervalSince1970: startAtMs / 1000)
            stageLightIntensity = cueIntensity
            stageLightTargetSlots = Set(dispatchedSlots)
        }
        sendSyncTick(referenceMs: dispatchMs)
        await sendEventTriggers(
            for: event,
            dispatchedAt: Date(),
            startAtMs: startAtMs,
            componentMode: componentMode,
            targetSlots: dispatchedSlots,
            cueIntensity: cueIntensity,
            generation: generation
        )
        guard generation == cueGeneration, !Task.isCancelled, !panicLatched else { return }
        let measureText = "M\(measureText(for: event))"
        let beatText = beatText(for: event)
        await MainActor.run {
            let suffix: String
            switch componentMode {
            case .all:
                suffix = ""
            case .audioOnly:
                suffix = " • audio only"
            case .lightingOnly:
                suffix = " • lights only"
            }
            lastLog = "▶︎ Trigger #\(event.id) • \(measureText) • \(beatText)\(suffix)"
        }
    }

    private func sendEventTriggers(
        for event: EventRecipe,
        dispatchedAt: Date,
        startAtMs: Double,
        componentMode: EventTrigger.ComponentMode,
        targetSlots: [Int],
        cueIntensity: Double,
        generation: Int
    ) async {
        do {
            let broadcaster = try await broadcasterTask.value
            guard generation == cueGeneration, isArmed, !panicLatched, !Task.isCancelled else { return }
            var identities: [Int: CueIdentity] = [:]
            for slot in targetSlots { identities[slot] = await broadcaster.reserveCueIdentity(slot: slot) }
            var sentSlots: Set<Int> = []
            var failedSlots = await sendEventTriggerWave(
                broadcaster: broadcaster,
                event: event,
                startAtMs: startAtMs,
                componentMode: componentMode,
                slots: targetSlots,
                identities: identities,
                intensityOverride: cueIntensity,
                sentSlots: &sentSlots
            )
            guard generation == cueGeneration, !Task.isCancelled, !panicLatched else { return }

            await MainActor.run {
                self.lastTriggerCueContext = TriggerCueContext(
                    eventId: event.id,
                    measureText: self.measureText(for: event),
                    beatText: self.beatText(for: event),
                    componentMode: componentMode,
                    sentAt: dispatchedAt,
                    targetSlots: targetSlots,
                    failuresBySlot: failedSlots,
                    identitiesBySlot: identities,
                    startAtMs: startAtMs,
                    intensityScale: cueIntensity
                )
                self.rebuildLastTriggerCueSnapshot()
            }

            for _ in 0..<eventTriggerResendPasses {
                try await Task.sleep(nanoseconds: eventTriggerAckWaitNs)
                guard generation == cueGeneration, isArmed, !panicLatched else { return }
                let pendingSlots = await MainActor.run {
                    targetSlots.filter { slot in
                        guard let identity = identities[slot] else { return false }
                        return self.cueAcknowledgements[identity.cueId] == nil
                    }
                }
                if pendingSlots.isEmpty {
                    break
                }
                let resendFailures = await sendEventTriggerWave(
                    broadcaster: broadcaster,
                    event: event,
                    startAtMs: startAtMs,
                    componentMode: componentMode,
                    slots: pendingSlots,
                    identities: identities,
                    intensityOverride: cueIntensity,
                    sentSlots: &sentSlots
                )
                failedSlots.merge(resendFailures) { _, newest in newest }
                guard generation == cueGeneration, !Task.isCancelled, !panicLatched else { return }
                await MainActor.run {
                    self.lastTriggerCueContext = TriggerCueContext(
                        eventId: event.id,
                        measureText: self.measureText(for: event),
                        beatText: self.beatText(for: event),
                        componentMode: componentMode,
                        sentAt: dispatchedAt,
                        targetSlots: targetSlots,
                        failuresBySlot: failedSlots,
                        identitiesBySlot: identities,
                        startAtMs: startAtMs,
                        intensityScale: cueIntensity
                    )
                    self.rebuildLastTriggerCueSnapshot()
                }
            }
            await MainActor.run {
                self.lastTriggerDispatchDurationMs = Int((Date().timeIntervalSince(dispatchedAt) * 1000.0).rounded())
                let snapshot = self.lastTriggerCueSnapshot
                if sentSlots.isEmpty {
                    self.lastLog = "⚠️ No trigger cues sent for Trigger #\(event.id) (\(failedSlots.count) slots unavailable)"
                } else {
                    let ackedCount = snapshot?.ackedCount ?? 0
                    let pendingCount = snapshot?.pendingCount ?? 0
                    self.lastLog = "▶︎ Trigger #\(event.id) queued to \(sentSlots.count) slots · acked \(ackedCount) · pending \(pendingCount) · unavailable \(failedSlots.count)"
                }
            }
        } catch {
            await MainActor.run {
                lastLog = "⚠️ Failed to send event: \(error.localizedDescription)"
            }
        }
    }

    private func sendEventTriggerWave(
        broadcaster: OscBroadcaster,
        event: EventRecipe,
        startAtMs: Double,
        componentMode: EventTrigger.ComponentMode,
        slots: [Int],
        identities: [Int: CueIdentity],
        intensityOverride: Double? = nil,
        sentSlots: inout Set<Int>
    ) async -> [Int: String] {
        let hash = rehearsalShow?.showHash ?? ""
        let intensity = Float32(min(1, max(0, intensityOverride ?? intensityScale)))
        return await withTaskGroup(of: (Int, String?).self) { group in
            for slot in slots {
                group.addTask {
                    do {
                        guard let identity = identities[slot] else { throw CancellationError() }
                        try await broadcaster.sendCue(address: .eventTrigger, slot: Int32(slot),
                            payload: [Int32(event.id), Float64(startAtMs), componentMode.rawValue,
                                      RehearsalProtocol.capability, hash, Int32(RehearsalProtocol.epoch), intensity],
                            maxAttempts: 1, identity: identity)
                        return (slot, nil)
                    } catch {
                        return (slot, error.localizedDescription)
                    }
                }
            }

            var failures: [Int: String] = [:]
            for await (slot, failure) in group {
                if let failure {
                    failures[slot] = failure
                } else {
                    sentSlots.insert(slot)
                }
            }
            return failures
        }
    }

    func slots(for color: PrimerColor) -> [Int] {
        if let custom = groupMembers[color.groupIndex], !custom.isEmpty {
            return custom
        }
        if let defaults = defaultGroups[color.groupIndex] {
            return defaults
        }
        return []
    }
}

// MARK: - MIDI Handling
extension ConsoleState {
    fileprivate func handleNoteOn(note: UInt8, velocity: UInt8, channel: UInt8) {
        // Never reinterpret the historical nine-group mapping as V36's six lanes.
        // External MIDI requires an explicitly approved package routing contract.
        guard !hasRehearsalPackage else {
            logMidi("MIDI output blocked: V36 external-MIDI routing is not yet approved")
            return
        }
        let ch = Int(channel) + 1
        let val = Int(note)

        // Dedicated flashlight channel
        if ch == 10 {
            if val >= 1 && val <= devices.count {
                if let idx = devices.firstIndex(where: { $0.listeningSlot == val }) {
                    let device = devices[idx]
                    if device.midiChannels.contains(ch) {
                        flashOn(id: idx)
                        glowingSlots.insert(val)
                    }
                }
            } else if val >= 96 && val <= 104 {
                let group = val - 95
                if let slots = groupMembers[group] {
                    for slot in slots {
                        let idx = slot - 1
                        let device = devices[idx]
                        if device.midiChannels.contains(ch) {
                            flashOn(id: idx)
                            glowingSlots.insert(slot)
                        }
                    }
                }
            } else if val == 105 {
                strobeActive = true
            } else if val == 106 {
                toggleAllTorches()
            }
            logMidi("TorchOn \(note) ch\(ch)")
            return
        }

        // Preserve the existing MIDI group/sample-index protocol. Both legacy
        // duration banks now trigger the same four-second short samples.
        if (1...9).contains(ch),
           (0...48).contains(val) || (50...98).contains(val) {
            guard primerPlaybackEnabled else { return }
            guard ensureCueAuthorized("playing MIDI primer tones", allowWhenDisarmed: false) else { return }
            let sampleIndex = val >= 50 ? val - 50 : val
            guard (3...47).contains(sampleIndex),
                  let color = PrimerColor.allCases.first(where: { $0.groupIndex == ch }) else {
                logMidi("PrimerUnavailable \(val) -> Group \(ch)")
                return
            }
            let file = "Short\(sampleIndex)\(dryPrimerTones ? "_dry" : "").mp3"
            let startAtMs = Date().timeIntervalSince1970 * 1000 + 150
            let primerRevision = primerPlaybackRevision
            let session = showSessionId
            if macAudioMonitoring {
                primerAudioEngine.play(assignments: [color: PrimerAssignment(sample: file, note: nil)], startAt: startAtMs)
            }
            let targetSlots = slots(for: color).filter { slot in
                StageConsoleLayout.seat(for: slot) != nil && devices.contains {
                    $0.listeningSlot == slot && !$0.isPlaceholder && $0.midiChannels.contains(ch)
                }
            }
            Task { [weak self] in
                guard let self else { return }
                do {
                    let osc = try await broadcasterTask.value
                    for slot in targetSlots {
                        guard self.primerPlaybackEnabled, self.primerPlaybackRevision == primerRevision,
                              self.showSessionId == session, !self.panicLatched, self.isArmed else { return }
                        try await osc.send(AudioPlay(index: Int32(slot), file: file, gain: 1, startAtMs: startAtMs))
                    }
                } catch { self.logMidi("Primer send failed: \(error.localizedDescription)") }
            }
            logMidi("\(file) -> Group \(ch)")
            return
        }

        // Complex sound events from banks on channels 11–16
        if (11...16).contains(ch) {
            var slots: [Int] = []
            var prefix = ""
            var eventId = val
            let startAtMs = Date().timeIntervalSince1970 * 1000.0

            switch ch {
            case 11:
                prefix = "seL-"; slots = (1...3).flatMap { groupMembers[$0] ?? [] }
            case 12:
                prefix = "seL-"; eventId += 128; slots = (1...3).flatMap { groupMembers[$0] ?? [] }
            case 13:
                prefix = "seC-"; slots = (4...6).flatMap { groupMembers[$0] ?? [] }
            case 14:
                prefix = "seC-"; eventId += 128; slots = (4...6).flatMap { groupMembers[$0] ?? [] }
            case 15:
                prefix = "seR-"; slots = (7...9).flatMap { groupMembers[$0] ?? [] }
            case 16:
                prefix = "seR-"; eventId += 128; slots = (7...9).flatMap { groupMembers[$0] ?? [] }
            default: break
            }

            let fileName = "\(prefix)\(eventId).mp3"
            for slot in slots {
                let idx = slot - 1
                guard idx >= 0 && idx < devices.count else { continue }
                let device = devices[idx]
                if device.midiChannels.contains(ch) {
                    Task.detached { [weak self] in
                        guard let self = self else { return }
                        do {
                            let osc = try await self.broadcasterTask.value
                            try await osc.send(AudioPlay(index: Int32(slot), file: fileName, gain: 1.0, startAtMs: startAtMs))
                        } catch {
                            print("Error sending sound event to slot \(slot): \(error)")
                        }
                    }
                }
            }

            let region = ch <= 12 ? "Left" : ch <= 14 ? "Center" : "Right"
            logMidi("SoundEvent \(eventId) -> \(region)")
            return
        }

        // Legacy per-device handling and group triggers
        if val >= midiNoteOffset + 1 && val < midiNoteOffset + 1 + devices.count {
            let slot = val - midiNoteOffset
            guard let idx = devices.firstIndex(where: { $0.listeningSlot == slot }) else {
                return
            }
            let device = devices[idx]
            if device.midiChannels.contains(ch) {
                glowingSlots.insert(val)
                switch keyboardTriggerMode {
                case .torch:
                    flashOn(id: idx)
                case .sound:
                    triggerSound(device: device)
                case .both:
                    flashOn(id: idx)
                    triggerSound(device: device)
                }
            }
        } else if val >= 96 && val <= 104 {
            let group = val - 95
            if let slots = groupMembers[group] {
                triggerSlots(realSlots: slots)
            }
        } else if val == 71 {
            slowGlowRampActive = true
        } else if val == 72 {
            glowRampActive = true
        } else if val == 105 {
            strobeActive = true
        } else if val == 106 {
            toggleAllTorches()
        }
        logMidi("NoteOn \(note) ch\(ch) vel \(velocity)")
    }

    fileprivate func handleNoteOff(note: UInt8, channel: UInt8) {
        guard !hasRehearsalPackage else { return }
        let ch = Int(channel) + 1
        let val = Int(note)

        if ch == 10 {
            if val >= 1 && val <= devices.count {
                if let idx = devices.firstIndex(where: { $0.listeningSlot == val }) {
                    let device = devices[idx]
                    if device.midiChannels.contains(ch) {
                        flashOff(id: idx)
                        glowingSlots.remove(val)
                    }
                }
            } else if val >= 96 && val <= 104 {
                let group = val - 95
                if let slots = groupMembers[group] {
                    for slot in slots {
                        let idx = slot - 1
                        let device = devices[idx]
                        if device.midiChannels.contains(ch) {
                            flashOff(id: idx)
                            glowingSlots.remove(slot)
                        }
                    }
                }
            } else if val == 105 {
                strobeActive = false
            }
            logMidi("TorchOff \(note) ch\(ch)")
            return
        }

        // One-shot primers finish their baked four-second envelope on note-off.
        // STOP and panic still stop local and remote playback immediately.
        if (1...9).contains(ch),
           (0...48).contains(val) || (50...98).contains(val) {
            logMidi("PrimerStopIgnored \(val) -> Group \(ch)")
            return
        }

        if val >= midiNoteOffset + 1 && val < midiNoteOffset + 1 + devices.count {
            let slot = val - midiNoteOffset
            guard let idx = devices.firstIndex(where: { $0.listeningSlot == slot }) else {
                return
            }
            let device = devices[idx]
            if device.midiChannels.contains(ch) {
                glowingSlots.remove(val)
                switch keyboardTriggerMode {
                case .torch:
                    flashOff(id: idx)
                case .sound:
                    stopSound(device: device)
                case .both:
                    flashOff(id: idx)
                    stopSound(device: device)
                }
            }
        } else if val == 71 {
            slowGlowRampActive = false
        } else if val == 72 {
            glowRampActive = false
        } else if val == 105 {
            strobeActive = false
        }
        logMidi("NoteOff \(note) ch\(ch)")
    }

    fileprivate func handleControlChange(cc: UInt8, value: UInt8, channel: UInt8) {
        let ctrl = Int(cc)
        let val = Int(value)
        if ctrl == 1 {
            let intensity = Float32(val) / 127.0
            let targetChannel = Int(channel + 1)
            for device in devices where !device.isPlaceholder {
                if device.midiChannels.contains(targetChannel) {
                    Task.detached { [weak self] in
                        guard let self = self else { return }
                        do {
                            let osc = try await self.broadcasterTask.value
                            if intensity > 0 {
                                try await osc.send(FlashOn(index: Int32(self.cueSlot(for: device)), intensity: intensity))
                            } else {
                                try await osc.send(FlashOff(index: Int32(self.cueSlot(for: device))))
                            }
                        } catch {
                            print("Error sending brightness CC for device \(device.id+1): \(error)")
                        }
                    }
                }
            }
            Task { @MainActor in
                if val > 0 {
                    self.lastLog = "/flash/bright CH\(targetChannel) val \(val)"
                } else {
                    self.lastLog = "/flash/off [CH\(targetChannel)]"
                }
            }
        }
        logMidi("CC\(cc) ch\(channel+1) val \(value)")
    }
}

// MARK: - Typing MIDI Dispatch
extension ConsoleState {
    /// Send a MIDI Note On from the typing keyboard and handle it like incoming MIDI.
    public func typingNoteOn(_ note: UInt8, velocity: UInt8 = 127) {
        let idx = Int(note) - midiNoteOffset - 1
        let chan: UInt8 = {
            guard idx >= 0 && idx < devices.count,
                  let first = devices[idx].midiChannels.sorted().first else { return 0 }
            return UInt8(first - 1)
        }()
        handleNoteOn(note: note, velocity: velocity, channel: chan)
        midi.sendNoteOn(note, velocity: velocity)
    }

    /// Send a MIDI Note Off from the typing keyboard and handle it like incoming MIDI.
    public func typingNoteOff(_ note: UInt8) {
        let idx = Int(note) - midiNoteOffset - 1
        let chan: UInt8 = {
            guard idx >= 0 && idx < devices.count,
                  let first = devices[idx].midiChannels.sorted().first else { return 0 }
            return UInt8(first - 1)
        }()
        handleNoteOff(note: note, channel: chan)
        midi.sendNoteOff(note)
    }
}

// MARK: - Session Persistence
extension ConsoleState {
    private struct DeviceSession: Codable {
        var id: Int
        var listeningSlot: Int
        var channels: [Int]
    }

    private struct SessionData: Codable {
        var devices: [DeviceSession]
        var groups: [Int: [Int]]
    }

    /// Save current state to a file, using existing sessionURL if available.
    @MainActor
    public func saveSession() {
        if let url = sessionURL {
            try? writeSession(to: url)
        } else {
            saveSessionAs()
        }
    }

    /// Prompt for location and save session.
    @MainActor
    public func saveSessionAs() {
        let panel = NSSavePanel()
        if let flashlightsType = UTType(filenameExtension: "flashlights") {
            panel.allowedContentTypes = [flashlightsType]
        }
        panel.nameFieldStringValue = "Session.flashlights"
        if panel.runModal() == .OK, let url = panel.url {
            sessionURL = url
            try? writeSession(to: url)
        }
    }

    /// Prompt user to open a saved session.
    @MainActor
    public func openSession() {
        let panel = NSOpenPanel()
        if let flashlightsType = UTType(filenameExtension: "flashlights") {
            panel.allowedContentTypes = [flashlightsType]
        }
        if panel.runModal() == .OK, let url = panel.url {
            sessionURL = url
            try? readSession(from: url)
        }
    }

    private func writeSession(to url: URL) throws {
        let devs = devices.map { DeviceSession(id: $0.id, listeningSlot: $0.listeningSlot, channels: Array($0.midiChannels)) }
        let data = SessionData(devices: devs, groups: groupMembers)
        let encoded = try JSONEncoder().encode(data)
        try encoded.write(to: url)
    }

    @MainActor
    private func readSession(from url: URL) throws {
        let data = try Data(contentsOf: url)
        let session = try JSONDecoder().decode(SessionData.self, from: data)
        objectWillChange.send()
        for dev in session.devices {
            if let idx = devices.firstIndex(where: { $0.id == dev.id }) {
                devices[idx].listeningSlot = dev.listeningSlot
                devices[idx].midiChannels = Set(dev.channels)
            }
        }
        groupMembers = session.groups
    }
}


/// Defaults selected from bounded-delay simulations; physical fleet validation
/// remains required. Score beats are authoritative, not a constant BPM grid.
enum EnsembleRecoveryPolicy {
    static func clockUsable(age: Double, rtt: Double) -> Bool {
        age.isFinite && rtt.isFinite && age >= 0 && age < 5 && rtt >= 0 && rtt <= 100
    }
    static func retryDelay(failures: Int, slot: Int) -> Double {
        min(15, pow(2, Double(min(4, max(1, failures))))) + Double(abs(slot) % 5) * 0.1
    }
    static func nextBoundary(beats: [Double], after: Double, lead: Double) -> Double? {
        guard after.isFinite, lead.isFinite, lead >= 0 else { return nil }
        return beats.first { $0.isFinite && $0 >= after + lead }
    }
}
