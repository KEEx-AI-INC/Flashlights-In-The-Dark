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
    @Published var liveTapOwnsOutputs = false
    @Published private(set) var experimentalPhoneModesEnabled = false
    @Published private(set) var fixedFlockPreparationRequested = false
    var fixedFlockPreparationActive: Bool {
        !liveTapOwnsOutputs && fixedFlockPreparationRequested
    }
    var fixedPreparationAvailable: Bool {
        !fixedPhoneOutputOutstanding && !fixedStopNeedsRenewal && !liveTapOwnsOutputs && !localScorePlaying && !beatStartPending && !beatTransportBusy &&
        ensembleAnchor == nil && !panicLatched && !isChangingSession && !isArmed &&
        diagnosticSlot == nil && !diagnosticBusy
    }

    func requestFixedFlockPreparation(position: Double) {
        guard fixedPreparationAvailable, fixedOutputBlock() == nil, fixedPositionBlock(position) == nil else { return }
        // One explicit Prepare opens a new bounded retry budget per seat.
        for slot in Array(ensemblePhones.keys) where ensemblePhones[slot]?.phase == "Needs attention" {
            ensemblePhones[slot]?.failures = 0
            ensemblePhones[slot]?.retryAt = .distantPast
        }
        fixedFlockPreparationRequested = true
        beatStartPrompt = "Press spacebar to play"
        beatTransportStatus = "Preparing phones only · playback is stopped"
        serviceAvailableEnsemble(position: position)
    }
    var hasBeatTransportWork: Bool {
        fixedPhoneOutputOutstanding || fixedStopNeedsRenewal || beatStartPending || beatScheduledStart != nil || beatRunID != nil
    }

    func setExperimentalPhoneModes(_ enabled: Bool) {
        guard enabled != experimentalPhoneModesEnabled else { return }
        experimentalPhoneModesEnabled = enabled
        if !enabled && (liveTapOwnsOutputs || (!fixedFlockPreparationRequested && hasBeatTransportWork) || isArmed ||
                       preparedEventId != nil || scheduledRehearsalStart != nil ||
                       diagnosticSlot != nil || diagnosticBusy) {
            panicAllStop()
            liveTapOwnsOutputs = false
        }
    }
    var stopLiveTap: (() -> Void)?
    var invalidateLiveTapTransport: (() -> Void)?
    var stopLiveTapForPreparationSession: ((UUID) -> Void)?
    var stopLegacyPlayback: (() -> Void)?
    var stopKeyboardMIDI: (() -> Void)?

    private let networkingAllowed: Bool
    private let diagnostics = NetworkDiagnostics()
    private var transportCallbackFence: DiscoveryCallbackFence?
    private var acceptedTransportEpoch: UInt64?
    private var slotRouteRevisions: [Int: UInt64] = [:]
    private var slotRouteIssues: [Int: String] = [:]
    private var lastAcceptedHellos: [Int: Date] = [:]
    private var lastAcceptedCalibrations: [Int: Date] = [:]

    private func invalidateSlotProof(_ slot: Int) {
        ensembleTasks.removeValue(forKey:slot)?.cancel()
        beatPreparedRequests.removeValue(forKey:slot)
        beatPinnedDevices.removeValue(forKey:slot)
        preparedSeatClaims.removeValue(forKey:slot)
        ensemblePhones.removeValue(forKey:slot)
        slotSyncCalibrations.removeValue(forKey:slot)
        latestClockProbe.removeValue(forKey:slot)
        phoneOutputStatus.removeValue(forKey:slot)
        clientReadiness.removeValue(forKey:slot)
    }

    private func acceptTransportCallback(_ stamp: UInt64, from fence: DiscoveryCallbackFence) -> Bool {
        guard transportCallbackFence === fence, fence.isCurrent(stamp) else { return false }
        if acceptedTransportEpoch != stamp {
            acceptedTransportEpoch = stamp
            for slot in Set(clientReadiness.keys).union(ensembleTasks.keys) { invalidateSlotProof(slot) }
            slotRouteRevisions.removeAll(); slotRouteIssues.removeAll(); conflictingSlots.removeAll()
            clientReadiness.removeAll(); phoneOutputStatus.removeAll()
            slotSyncCalibrations.removeAll(); pendingSyncRequests.removeAll(); latestClockProbe.removeAll()
            invalidateLiveTapTransport?()
        }
        return true
    }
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
        guard experimentalPhoneModesEnabled, !beatStartPending, !fixedPhoneOutputOutstanding, !liveTapOwnsOutputs else { return }
        PerformanceSessionRecorder.shared.record("diagnostic.request",device:clientReadiness[slot]?.deviceId,slot:slot,fields:["action":action])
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

    @Published private(set) var stageOrientation = SpatialLightingStore().load()
    @Published var spatialLightingStatus = ""
    private let spatialPlan = try? SpatialLightPlan.load()
    var spatialLightingActive: Bool { stageOrientation != .unconfirmed }
    var canChangeSpatialLighting: Bool { ensembleAnchor == nil && !beatStartPending && !beatTransportBusy && !isArmed }
    @Published var localScorePlaying = false
    var canChangeSeatSpatialLane: Bool { canChangeSpatialLighting && !localScorePlaying && !isChangingSession && !panicLatched }
    func spatialLane(for seat: PremiereSeat) -> SpatialLightLane? {
        SpatialLightRouting.resolvedLane(orientation: stageOrientation, row: seat.row, column: seat.column,
            part: seat.part, override: seatPlaybackConfiguration(seat.id).spatialLaneOverride)
    }
    func saveSeatSpatialLane(_ seat: String, lane: SpatialLightLane?) {
        guard canChangeSeatSpatialLane else { spatialLightingStatus = "Stop playback before changing a spatial lane."; return }
        var config = seatPlaybackConfiguration(seat)
        guard config.spatialLaneOverride != lane else { return }
        do {
            // Back up private roster and current preferences before changing this seat.
            try SpatialLightingStore().save(stageOrientation)
            config.spatialLaneOverride = lane
            var configurations = seatPlaybackConfigurations
            configurations[seat] = config
            let encoded = try JSONEncoder().encode(configurations)
            UserDefaults.standard.set(encoded, forKey: "seatPlaybackConfigurations")
            seatPlaybackConfigurations = configurations
            cancelEnsembleWork()
            beatRunID = nil
            beatPreparedPosition = nil
            spatialLightingStatus = stageOrientation == .unconfirmed
                ? "Lane preference saved · pending stage orientation; no spatial route activated."
                : "Lane saved · phones must prepare the new assignment. Reserves remain parked."
        } catch { spatialLightingStatus = "Lane unchanged: \(error.localizedDescription)" }
    }
    var spatialLightStart: Date? {
        guard spatialLightingActive, let anchor = ensembleAnchor else { return nil }
        return Date().addingTimeInterval(-(anchor.position + ProcessInfo.processInfo.systemUptime - anchor.uptime))
    }
    func spatialLightFrames(for seat: PremiereSeat, slot: Int?) -> [[Double]] {
        guard spatialLightingActive, let slot, beatSelectedSlots.contains(slot),
              seatPlaybackConfiguration(seat.id).lightsEnabled,
              let lane = spatialLane(for: seat) else { return [] }
        return spatialPlan?.plan.lanes.first(where: { $0.id == lane })?.frames ?? []
    }
    func configureSpatialLighting(_ orientation: StageOrientation) {
        guard canChangeSpatialLighting else { spatialLightingStatus = "Stop playback before changing stage orientation."; return }
        guard orientation == .unconfirmed || spatialPlan != nil else { spatialLightingStatus = "Spatial light plan missing or invalid."; return }
        do {
            try SpatialLightingStore().save(orientation)
            stageOrientation = orientation
            cancelEnsembleWork()
            beatRunID = nil
            beatPreparedPosition = nil
            spatialLightingStatus = "Saved with private roster/routing backup. Phones will prepare the new light assignment."
        } catch { spatialLightingStatus = "Spatial configuration unchanged: \(error.localizedDescription)" }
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
    @Published var phoneSoloedComponents = Set(UserDefaults.standard.stringArray(forKey: "phoneSoloedComponents") ?? []).subtracting(["strings"])
    func togglePhoneMute(_ id: String) {
        guard canEditPhoneMix else { return }
        if !phoneMutedComponents.insert(id).inserted { phoneMutedComponents.remove(id) }
        UserDefaults.standard.set(Array(phoneMutedComponents), forKey: "phoneMutedComponents")
        schedulePhoneMix()
    }
    func togglePhoneSolo(_ id: String) {
        guard canEditPhoneMix else { return }
        if !phoneSoloedComponents.insert(id).inserted { phoneSoloedComponents.remove(id) }
        UserDefaults.standard.set(Array(phoneSoloedComponents), forKey: "phoneSoloedComponents")
        schedulePhoneMix()
    }
    func phoneComponentLevel(_ id: String, fallback: Double) -> Double {
        MixerAudibility.allows(id, muted: phoneMutedComponents, soloed: phoneSoloedComponents) ? (phoneMixLevels[id] ?? fallback) : 0
    }
    private func phoneMixerLevels(for slot: Int) -> FlockMixerLevels {
        PhoneMixerPolicy.levels(saved: phoneMixLevels, muted: phoneMutedComponents, soloed: phoneSoloedComponents,
                               seat: seatPlaybackConfiguration(beatSeat(for: slot)), region: { regionGain($0, slot: slot) })
    }
    private func phoneMixPayload(_ mix: FlockMixerLevels) throws -> String {
        let values: [String: Any] = ["action": "mix", "master": mix.master, "electronics": mix.electronics,
            "primers": mix.primers, "cantamus": mix.cantamus, "metronome": mix.metronome,
            "strings": mix.strings, "reference": mix.reference]
        return String(data: try JSONSerialization.data(withJSONObject: values), encoding: .utf8)!
    }

    @Published var phoneGroupLevels: [String: Double] = UserDefaults.standard.dictionary(forKey: "phoneGroupLevels") as? [String: Double] ?? [:]
    func setPhoneGroupLevel(_ key: String, value: Double) {
        guard canEditPhoneMix, value.isFinite else { return }
        phoneGroupLevels[key] = min(1, max(0, value))
        UserDefaults.standard.set(phoneGroupLevels, forKey: "phoneGroupLevels")
        schedulePhoneMix()
    }

    @Published var phoneRegionMutes: [String: Bool] = UserDefaults.standard.dictionary(forKey: "phoneRegionMutes") as? [String: Bool] ?? [:]
    func togglePhoneRegion(_ component: String, region: String) {
        guard canEditPhoneMix else { return }
        let key = component + "." + region
        phoneRegionMutes[key] = !(phoneRegionMutes[key] ?? false)
        UserDefaults.standard.set(phoneRegionMutes, forKey: "phoneRegionMutes")
        schedulePhoneMix()
    }
    private func regionGain(_ component: String, slot: Int) -> Double {
        guard let seat = PremiereRosterStore.snapshot().namedByID[beatSeat(for: slot)] else { return 0 }
        let region = seat.column <= 5 ? "L" : seat.column <= 10 ? "C" : "R"
        return phoneRegionMutes[component + "." + region] == true ? 0 : (phoneGroupLevels["master." + region] ?? 1) * (phoneGroupLevels[component + "." + region] ?? 1)
    }

    @Published var phoneMixLevels: [String: Double] = UserDefaults.standard.dictionary(forKey: "phoneMixLevels") as? [String: Double] ?? ["master": 1, "electronics": 1, "primers": 1]
    @Published var phoneMixStatus = "Select rehearsal phones to apply their mix."
    private var phoneMixTask: Task<Void, Never>?

    // Installed by the Live Tap coordinator. A missing gate fails closed in that mode.
    var liveTapMixEditAllowed: (() -> Bool)?
    // Session-only: never persists or changes fixed-playback levels.
    @Published private(set) var phoneRehearsalGain: Double = 1
    var phoneRehearsalBoostSupported: Bool {
        !liveTapStartingSlots.isEmpty && liveTapStartingSlots.allSatisfy {
            ensembleProfile($0)["liveTapGain"] == FlockAssignment.boostCapability
        }
    }
    func setPhoneRehearsalGain(_ value: Double) {
        guard canEditPhoneMix, value.isFinite, (0...2).contains(value),
              value <= 1 || phoneRehearsalBoostSupported else { return }
        phoneRehearsalGain = value
    }
    var canEditPhoneMix: Bool { !liveTapOwnsOutputs || liveTapMixEditAllowed?() == true }
    func setPhoneMixLevel(_ key: String, value: Double) {
        guard canEditPhoneMix, ["master", "electronics", "primers", "cantamus", "metronome", "reference", "strings"].contains(key), value.isFinite else { return }
        phoneMixLevels[key] = min(FlockMixerLevels.maximumGain, max(0, value))
        UserDefaults.standard.set(phoneMixLevels, forKey: "phoneMixLevels")
        schedulePhoneMix()
    }
    private func schedulePhoneMix() {
        phoneMixTask?.cancel()
        guard !liveTapOwnsOutputs else {
            phoneMixStatus = "Saved for the next Prepare & ARM. Prepared phone assignments are unchanged."
            return
        }
        phoneMixTask = Task { @MainActor in
            do { try await Task.sleep(nanoseconds: 100_000_000) } catch { return }
            await applyPhoneMix()
        }
    }

    private var latestMixCommand: [Int: UUID] = [:]

    /// Correlate a complete level vector with its exact command. An older reply
    /// cannot certify a later edit, even if the operator returns to the first values.
    private func sendCurrentPhoneMix(slot: Int, device: String, updatePrepared: Bool) async throws -> FlockMixerLevels {
        let levels = phoneMixerLevels(for: slot)
        let request = UUID(), session = showSessionId, run = beatRunID
        let generation = ensembleGeneration, revision = slotRouteRevisions[slot] ?? 0
        let claim = ensembleProfile(slot)["seat"], signature = beatPreparedRequests[slot]
        let proof = ensemblePhones[slot]?.confirmedProof
        latestMixCommand[slot] = request
        func stillCurrent() -> Bool {
            latestMixCommand[slot] == request && ensembleGeneration == generation && showSessionId == session &&
            beatRunID == run && (slotRouteRevisions[slot] ?? 0) == revision && clientReadiness[slot]?.deviceId == device &&
            ensembleProfile(slot)["seat"] == claim && phoneMixerLevels(for:slot) == levels
        }
        let tracksPrepared = updatePrepared && proof != nil && signature != nil && beatPinnedDevices[slot] == device &&
            !beatStartPending && ensembleAnchor == nil && fixedFlockPreparationActive
        if tracksPrepared {
            ensemblePhones[slot]?.pendingMix = request
            if ensemblePhones[slot]?.confirmedMix != levels { ensemblePhones[slot]?.confirmedMix = nil }
        }
        defer {
            if ensemblePhones[slot]?.pendingMix == request { ensemblePhones[slot]?.pendingMix = nil }
        }
        do {
            try await beatSend(slot:slot, device:device, payload:phoneMixPayload(levels))
        } catch {
            if tracksPrepared, stillCurrent(), ensemblePhones[slot]?.confirmedProof == proof,
               beatPreparedRequests[slot] == signature {
                ensemblePhones[slot]?.confirmedMix = nil
                ensemblePhones[slot]?.phase = "Needs attention"
                ensemblePhones[slot]?.preparationStage = "mix"
                ensemblePhones[slot]?.failureCode = preparationFailureCode(error, stage:"mix")
                ensemblePhones[slot]?.reason = "Current phone mix unconfirmed"
            }
            throw error
        }
        guard stillCurrent() else { throw CancellationError() }
        if tracksPrepared, ensemblePhones[slot]?.confirmedProof == proof, beatPreparedRequests[slot] == signature,
           ensembleAnchor == nil, !beatStartPending, ensembleAdmissionIssue(slot) == nil {
            if ensemblePhones[slot]?.confirmedMix != levels { ensemblePhones[slot]?.confirmedProof = UUID() }
            ensemblePhones[slot]?.confirmedMix = levels
            ensemblePhones[slot]?.failureCode = nil
            ensemblePhones[slot]?.phase = "Ready"
            ensemblePhones[slot]?.reason = "Assets, outputs and clock checked"
        }
        return levels
    }

    func applyPhoneMix() async {
        guard !liveTapOwnsOutputs else { return } // Live Tap freezes mix at fresh preparation.
        let slots = beatSelectedSlots.intersection(Set(ensembleOnlineSlots))
        guard !slots.isEmpty, !panicLatched else { phoneMixStatus = "Mix saved locally; waiting for online phones."; return }
        var failures: [Int] = []
        await withTaskGroup(of: Int?.self) { group in
            for slot in slots.sorted() {
                guard let ready = clientReadiness[slot], !conflictingSlots.contains(slot) else { failures.append(slot); continue }
                group.addTask { @MainActor in
                    guard !self.liveTapOwnsOutputs, !Task.isCancelled else { return slot }
                    do { _ = try await self.sendCurrentPhoneMix(slot:slot, device:ready.deviceId, updatePrepared:true); return nil }
                    catch { return slot }
                }
            }
            for await failed in group { if let failed { failures.append(failed) } }
        }
        phoneMixStatus = failures.isEmpty ? "Mix acknowledged by \(slots.count) phones." : "Mix acknowledged by \(slots.count - failures.count); \(failures.count) unconfirmed. Saved levels will apply on recovery."
    }

    @Published var beatSelectedSlots: Set<Int> = []
    @Published var beatSeatOverrides: [Int: String] = [:]
    @Published var beatTransportStatus = "Press Prepare Phones while stopped."
    @Published var beatTransportBusy = false
    @Published private(set) var beatPreparedPosition: Double?
    @Published private(set) var beatScheduledStart: (position: Double, unixMs: Double, requested: Int, slots: Set<Int>)?
    private var beatRunID: String?
    private var beatPreparedRequests: [Int: String] = [:]
    private var beatPinnedDevices: [Int: String] = [:]

    var beatSeatChoices: [PremiereSeat] { PremiereRosterStore.snapshot().namedSeats }
    func beatSeat(for slot: Int) -> String {
        effectiveBeatSeat(slot, claim:ensembleProfile(slot)["seat"] ?? "", approved:PremiereRosterStore.snapshot().approvedBySlot)
    }
    private func effectiveBeatSeat(_ slot: Int, claim: String, approved: [Int:String]) -> String {
        if !liveTapOwnsOutputs, let owner = fixedSeatOwnership.owner(for:claim),
           owner == clientReadiness[slot]?.deviceId { return claim }
        return beatSeatOverrides[slot] ?? approved[slot] ?? claim
    }
    private func beatRequest(slot: Int, position: Double, run: String, hash: String) throws -> String {
        guard let seat = PremiereRosterStore.snapshot().namedByID[beatSeat(for: slot)] else {
            throw NSError(domain: "Rehearsal", code: 1, userInfo: [NSLocalizedDescriptionKey: "Choose a singer for every selected phone."])
        }
        let config = seatPlaybackConfiguration(seat.id)
        let route = seat.row == 5 ? "off" : config.electronicsRoute == "default"
            ? (electronicsRouteOverrides[String(slot)] ?? (seat.column <= 5 ? "left" : seat.column <= 10 ? "stereo" : "right")) : config.electronicsRoute
        var value: [String: Any] = ["action":"prepare", "run":run, "hash":hash, "position":position,
            "seat":seat.id,"lane":config.smartphoneRole ?? seat.part,"route":route,"primers":seat.row != 5 && primerPlaybackEnabled && config.primersEnabled,"dry":dryPrimerTones,
            "lights":seat.row != 5 && config.lightsEnabled,"audioOffsetMs":config.audioOffsetMs,"lightOffsetMs":config.lightOffsetMs]
        let lightFields = try SpatialLightRouting.fields(
            orientation: stageOrientation, row: seat.row, column: seat.column, part: seat.part,
            enabled: config.lightsEnabled, capability: ensembleProfile(slot)["lightRouting"], planHash: spatialPlan?.hash,
            laneOverride: config.spatialLaneOverride)
        value.merge(lightFields) { _, spatial in spatial }
        return String(data: try JSONSerialization.data(withJSONObject:value,options:[.sortedKeys]),encoding:.utf8)!
    }
    struct EnsemblePhoneProgress {
        var phase: String
        var reason: String
        var signature: String = ""
        var device: String = ""
        var retryAt = Date.distantPast
        var failures = 0
        var confirmedProof: UUID?
        var confirmedMix: FlockMixerLevels?
        var pendingMix: UUID?
        var preparationStage = "prepare"
        var failureCode: String?
    }
    @Published var ensemblePhones: [Int: EnsemblePhoneProgress] = [:]
    @Published var ensembleAutomaticallyIncludesOnline = true
    private var ensembleExcluded: Set<Int> = []
    private var ensembleTasks: [Int: Task<Void, Never>] = [:]
    private var ensembleGeneration = 0
    private var ensemblePosition = 0.0
    @Published private(set) var beatStartPending = false
    @Published private(set) var beatStartPrompt = "Press spacebar to play" {
        didSet { if oldValue != beatStartPrompt {
            PerformanceSessionRecorder.shared.record("ensemble.status", fields:["prompt":beatStartPrompt])
        } }
    }
    private var sessionDeviceStates: [String: String] = [:]
    private var sessionDeviceSampleTime: [String: Double] = [:]
    private var sessionCueTiming: [String: (sent: Double, deadline: Double, action: String)] = [:]
    private var beatStartRequest = UUID()
    private var fixedAttempt: String?
    var fixedPlaybackAttempt: String? {
        beatStartPending || beatScheduledStart != nil || fixedPhoneOutputOutstanding || fixedStopNeedsRenewal ? fixedAttempt : nil
    }
    // Pinned before a Go can leave the controller. Scope survives cancellation,
    // missing receipts and loss of discovery until that phone confirms Stop.
    @Published private(set) var fixedPhoneOutputOutstanding = false
    private var fixedPossibleOutputs: [Int: String] = [:] {
        didSet { fixedPhoneOutputOutstanding = !fixedPossibleOutputs.isEmpty }
    }
    private var fixedStopWave: CueIdentity?
    private var expectedFixedStops: [Int: CueIdentity] = [:]
    private var priorOutputSlots: Set<Int> = []
    private var pendingPriorOutputStops: Set<Int> = []
    private var priorStopCheckQueued = false
    var fixedPriorOutputRecoverySlots: [Int] { fixedStopRecoverySlots.filter(priorOutputSlots.contains) }
    private var fixedFailedStopSlots: Set<Int> = []
    private var automaticStopRetried: Set<Int> = []
    private var automaticCheckQueued = false
    private var recoveryHeldSince: Date?
    private var activeStopForEscalation: CueIdentity?
    private var emergencyEscalationRequested = false
    @Published private var collectingFixedStop = false
    @Published private var finishingFixedStop = false
    @Published private var fixedStopNeedsRenewal = false
    var fixedStopRecoveryInProgress: Bool { collectingFixedStop || finishingFixedStop || isChangingSession }
    var fixedMacOnlyRecoveryClear: Bool { !fixedPhoneOutputOutstanding && !fixedStopRecoveryInProgress }
    var fixedStopRecoverySlots: [Int] { fixedStopNeedsRenewal ? fixedPossibleOutputs.keys.sorted() : [] }

    func fixedStopRecoveryRoute(for slot: Int) -> String {
        if slotRouteIssues[slot] == "duplicate-endpoint" || conflictingSlots.contains(slot) {
            return "Conflicting route · restore the original phone connection, then retry Stop."
        }
        guard let report = clientReadiness[slot], report.sessionId == showSessionId,
              report.deviceId == fixedPossibleOutputs[slot], Date().timeIntervalSince(report.receivedAt) < 6,
              let matches = report.fixedGoOriginMatches, slotRouteIssues[slot] == nil else {
            return "Waiting for the original phone · open the singer app on show Wi-Fi, refresh, then retry Stop."
        }
        return matches ? "Original route in contact · retry Stop." :
            "Phone contacted from a different route · restore the original connection, then retry Stop."
    }
    private var fixedGoCues: [Int: CueIdentity] = [:]
    private var fixedGoAdmissionPins: [Int: FixedStartSelection.Pin] = [:]
    private var preparedSeatClaims: [Int: String] = [:]


    func cancelPendingBeatStart() {
        if beatStartPending {
            PerformanceSessionRecorder.shared.receipt("transport.start_cancelled", attempt:fixedAttempt)
            fixedGoReceipts = fixedGoReceipts.map {
                $0.status == "Awaiting Go receipt"
                    ? FixedGoReceipt(id: $0.id, seat: $0.seat, status: "Start canceled · receipt not confirmed") : $0
            }
        }
        beatStartRequest = UUID()
        beatStartPending = false
        beatTransportBusy = false
        beatStartPrompt = "Press spacebar to play"
    }

    private var intendedStartingSlots: Set<Int> {
        beatSelectedSlots.subtracting(ensembleExcluded).filter { !isHotReserve($0) && (liveTapOwnsOutputs || !displacedFixedClaim($0)) }
    }

    struct FixedStartSelection: Equatable {
        fileprivate struct Pin: Equatable {
            let device: String
            let seat: String
            let claim: String
            let signature: String
            let routeRevision: UInt64
            let proof: UUID
            let mix: FlockMixerLevels
        }
        fileprivate let session: String
        fileprivate let run: String?
        fileprivate let position: Double
        fileprivate let requested: Set<Int>
        fileprivate let pins: [Int: Pin]
    }

    struct FixedWorkflowIssue: Identifiable, Equatable {
        var id: String { code }
        let code: String
        let title: String
        let remedy: String
        let slots: [Int]
        let count: Int
    }

    struct FixedWorkflow: Equatable {
        let requested: Int
        let ready: Int
        var excluded: Int { requested - ready }
        let issues: [FixedWorkflowIssue]
        let contactIssues: [FixedWorkflowIssue]
        let startSelection: FixedStartSelection
        let prepareDisabledReason: String?
        let retryDisabledReason: String?
        let strictDisabledReason: String?
        let readyDisabledReason: String?
        let macOnlyDisabledReason: String?
        let abortDisabledReason: String?
    }

    private struct FixedBlock {
        let code: String
        let title: String
        let remedy: String
    }

    private func fixedOutputBlock(localOnly: Bool = false) -> FixedBlock? {
        if fixedStopNeedsRenewal && (!localOnly || !fixedMacOnlyRecoveryClear) {
            return fixedPhoneOutputOutstanding
                ? .init(code:"phone-stop-outstanding", title:"Stop unconfirmed", remedy:"Restore the listed original phone routes and retry Stop.")
                : .init(code:"stop-finalization", title:"Finish Stop recovery", remedy:"Finish Stop before preparing another flock.")
        }
        if collectingFixedStop || finishingFixedStop { return .init(code:"transport-busy", title:"Stop in progress", remedy:"Wait for Stop to finish.") }
        if panicLatched { return .init(code:"emergency-stop-latched", title:"Emergency Stop latched", remedy:"Confirm outputs have stopped and start a fresh controller session.") }
        if isChangingSession { return .init(code:"session-changing", title:"Session changing", remedy:"Wait for the session change to complete.") }
        if liveTapOwnsOutputs { return .init(code:"live-tap-owner", title:"Live Tap has output", remedy:"Stop Live Tap before starting fixed playback.") }
        if diagnosticSlot != nil || diagnosticBusy { return .init(code:"diagnostics-active", title:"Phone diagnostics active", remedy:"End the phone test before preparing or playing.") }
        if isArmed { return .init(code:"armed", title:"Manual cues armed", remedy:"Disarm manual cues before fixed playback.") }
        if beatStartPending || beatTransportBusy || beatScheduledStart != nil || ensembleAnchor != nil || localScorePlaying {
            return .init(code:"transport-busy", title:"Playback or start in progress", remedy:"Use Cancel or Stop before starting another output.")
        }
        if fixedPhoneOutputOutstanding { return .init(code:"phone-stop-outstanding", title:"Phone output unresolved", remedy:"Stop and confirm the original phone outputs.") }
        if !localOnly && !isBroadcasting { return .init(code:"network-inactive", title:"Phone network inactive", remedy:"Start the controller network or choose Play Mac only.") }
        return nil
    }

    private func fixedPositionBlock(_ position: Double) -> FixedBlock? {
        guard let score = ensembleScore else { return .init(code:"score-unavailable", title:"Fixed score unavailable", remedy:"Load the approved fixed score before preparing the flock.") }
        guard position.isFinite, position >= 0, position < score.durationSeconds else {
            return .init(code:"invalid-score-position", title:"Score position unavailable", remedy:"Locate a position within the piece and prepare again.")
        }
        return nil
    }

    private func fixedStartBlock(position: Double, requested: Int, ready: Int, subset: Bool) -> FixedBlock? {
        if let block = fixedOutputBlock() { return block }
        if let block = fixedPositionBlock(position) { return block }
        if !fixedFlockPreparationActive { return .init(code:"not-prepared", title:"Prepare phones first", remedy:"Press Prepare Phones or choose Play Mac only.") }
        if beatRunID == nil || abs(ensemblePosition - position) > 0.001 {
            return .init(code:"prepared-position-changed", title:"Prepare this position", remedy:"Press Prepare Phones at the current score position.")
        }
        if requested == 0 { return .init(code:"no-requested-phones", title:"No participating phones", remedy:"Select participating seats or choose Play Mac only.") }
        if ready == 0 { return .init(code:"zero-ready", title:"No Ready phones", remedy:"Resolve a listed issue or choose Play Mac only.") }
        if !subset && ready != requested {
            return .init(code:"strict-not-all-ready", title:"Only \(ready) of \(requested) ready", remedy:"Choose Play with Ready Phones, retry affected phones or wait.")
        }
        return nil
    }

    private func fixedPin(_ slot: Int) -> FixedStartSelection.Pin? {
        guard let device = beatPinnedDevices[slot], device == clientReadiness[slot]?.deviceId,
              let claim = preparedSeatClaims[slot], claim == ensembleProfile(slot)["seat"],
              let signature = beatPreparedRequests[slot], let proof = ensemblePhones[slot]?.confirmedProof,
              let mix = ensemblePhones[slot]?.confirmedMix, mix == phoneMixerLevels(for:slot) else { return nil }
        return .init(device:device, seat:beatSeat(for:slot), claim:claim, signature:signature,
                     routeRevision:slotRouteRevisions[slot] ?? 0, proof:proof, mix:mix)
    }

    private func fixedIssueText(_ code: String) -> (String, String) {
        switch code {
        case "network-inactive": return ("Controller network inactive", "Start the phone network or choose Play Mac only.")
        case "mix-changed": return ("Current mix unconfirmed", "Apply or retry the affected phone’s current mix before including it.")
        case "no-phone-contact": return ("No phones discovered", "Join show Wi-Fi and open the singer app in the foreground, then refresh discovery.")
        case "protocol-mismatch": return ("Incompatible cue protocol", "Use the approved singer app and reconnect to this controller.")
        case "assignment-capability-missing": return ("Phone cannot acknowledge its route", "Check the approved singer app before retrying discovery.")
        case "technical-route-revoked": return ("Technical assignment revoked", "Check the current technical-slot owner in Performance Network before restoring a retired route.")
        case "technical-table-full": return ("No technical assignment available", "Review retired routes in Performance Network while stopped.")
        case "no-current-session-hello": return ("No phone contact", "Open the singer app on show Wi-Fi and refresh discovery.")
        case "discovery-stale": return ("Phone contact expired", "Bring the singer app to the foreground on show Wi-Fi and refresh discovery.")
        case "different-controller-session": return ("Different controller session", "Reconnect the singer app to this controller and wait for a current hello.")
        case "hello-seen-assignment-unconfirmed", "route-revalidation": return ("Assignment unconfirmed", "Keep the phone connected and wait for its new assignment acknowledgement.")
        case "duplicate-endpoint", "duplicate-device", "duplicate-slot": return ("Technical identity conflict", "Check the listed phones and restore one current installation and route per technical slot.")
        case "duplicate-seat": return ("Two phones claim a musical seat", "Choose the phone reporting the intended seat while stopped. Correct its roster assignment if the seats differ.")
        case "missing-seat", "seat-changed", "seat-refresh-needed", "identity-changed", "prepared-run-mismatch", "phone-run-mismatch": return ("Seat or preparation changed", "Confirm the current musical seat, then prepare the affected phone.")
        case "clock-missing": return ("Mac has no usable clock reply", "Keep the phone connected on show Wi-Fi and wait for a usable timing exchange.")
        case "clock-stale": return ("Mac clock calibration expired", "Restore contact and wait for a fresh calibration.")
        case "phone-clock-unstable": return ("Phone clock not stable", "Keep the singer app in the foreground until the phone confirms stable timing.")
        case "clock-not-ready": return ("Phone rejected clock readiness", "Wait for a fresh stable calibration on the phone, then retry.")
        case "capability-mismatch": return ("Ensemble preparation unsupported", "Use the approved phone app with available-ensemble preparation support.")
        case "spatial-capability-missing": return ("Spatial lighting unsupported", "Use the approved phone app with the matching spatial-light capability.")
        case "native-audio-unavailable": return ("Native audio unavailable", "Check that this phone supports native fixed-tempo audio and the approved app is running.")
        case "spatial-plan-unavailable", "spatial-plan-mismatch": return ("Spatial cue plan unavailable", "Check the approved spatial plan and matching phone package.")
        case "package-mismatch": return ("Transport package mismatch", "Check the approved Build 41 app and its matching transport package.")
        case "asset-integrity": return ("Phone asset verification failed", "Check the phone’s approved bundled audio and primers, then retry its preparation.")
        case "speaker-not-ready": return ("Built-in speaker is not ready", "Check the built-in output and media volume on this phone. Return to the app and retry the affected phone.")
        case "phone-stop-latched", "stop-latched": return ("Phone Stop latched", "Start a fresh controller session and prepare this phone again.")
        case "stop-failed", "previous-output-stop-failed": return ("Phone output did not clear", "Confirm silence and darkness on that phone and recover its session before retrying.")
        case "prepare-pending": return ("Awaiting Prepare reply", "Wait for the current Prepare request or choose Play with Ready Phones.")
        case "mix-pending": return ("Awaiting mix reply", "Wait for this phone to confirm its mix.")
        case "preparation-ack-timeout": return ("Prepare reply timed out", "Restore contact and retry the affected phone.")
        case "mix-ack-timeout": return ("Mix reply timed out", "Restore contact and retry the affected phone’s preparation and mix.")
        case "prepare-unexpected-ack", "mix-unexpected-ack": return ("Unexpected phone reply", "Check the approved phone build and retry the affected phone.")
        case "prepare-send-failed", "mix-send-failed": return ("Command send failed", "Check the controller network and phone connection, then retry.")
        case "mix-rejected": return ("Phone rejected its mix", "Review the phone’s audio setting and retry the affected phone.")
        case "prepare-rejected", "preparation-failed": return ("Phone rejected preparation", "Check the singer app for the reported failure, then retry the affected phone.")
        case "seat-route-invalid": return ("Invalid musical seat or route", "Check the seat, primer lane and electronics routing before retrying.")
        case "invalid-score-position": return ("Phone rejected the score position", "Locate a valid position and prepare again.")
        case "preparation-cancelled": return ("Phone preparation interrupted", "Keep the app in the foreground and retry its preparation.")
        case "not-prepared": return ("Not prepared", "Press Prepare Phones at this position.")
        default: return ("Current readiness unconfirmed", "Inspect the affected phones in Phone Preflight. Wait for current assignment, Prepare and mix evidence.")
        }
    }

    private func discoveryIssue(_ phone: DiscoveredPhone) -> String? {
        if phone.reportedDifferentSession { return "different-controller-session" }
        if phone.status.hasPrefix("Protocol mismatch") { return "protocol-mismatch" }
        if phone.status.hasPrefix("Update phone app: missing acknowledged") { return "assignment-capability-missing" }
        if phone.status.hasPrefix("Replaced device:") { return "technical-route-revoked" }
        if phone.status.hasPrefix("No free route") { return "technical-table-full" }
        if phone.status.hasPrefix("Duplicate device identity") { return "duplicate-endpoint" }
        if phone.status.hasPrefix("Route changed") { return "route-revalidation" }
        if phone.status.hasPrefix("Waiting for") { return "hello-seen-assignment-unconfirmed" }
        return nil
    }

    private func fixedContactIssues(outside requested: Set<Int>) -> [FixedWorkflowIssue] {
        if requested.isEmpty && discoveredPhones.isEmpty && clientReadiness.isEmpty {
            let (title,remedy) = fixedIssueText("no-phone-contact")
            return [.init(code:"no-phone-contact", title:title, remedy:remedy, slots:[], count:0)]
        }
        let now = Date()
        var groups: [String: [Int]] = [:]
        for phone in discoveredPhones.values where !requested.contains(phone.slot) {
            guard let issue = discoveryIssue(phone) else { continue }
            let code = now.timeIntervalSince(phone.receivedAt) < 6 ? issue : "discovery-stale"
            groups[code,default:[]].append(phone.slot)
        }
        return groups.keys.sorted().map { code in
            let contacts = groups[code] ?? []
            let slots = Set(contacts.filter { (1...DeviceAssignmentRegistry.capacity).contains($0) })
            let (title,remedy) = fixedIssueText(code)
            return .init(code:code, title:title, remedy:remedy, slots:slots.sorted(), count:contacts.count)
        }
    }

    private func retryableFixedSlots(_ slots: Set<Int>, run: String) -> Set<Int> {
        slots.filter { slot in
            ensembleTasks[slot] == nil && ensemblePhones[slot]?.pendingMix == nil && ensembleAdmissionIssue(slot) == nil &&
            !hasCurrentPreparation(slot, run:run) && ensembleSignature(slot, run:run) != nil
        }
    }

    func fixedWorkflow(position: Double) -> FixedWorkflow {
        let slots = fixedRequestedSlots
        let selected = intendedStartingSlots
        var groups: [String: [Int]] = [:]
        var pins: [Int: FixedStartSelection.Pin] = [:]
        for slot in slots.sorted() {
            let code = fixedEligibilityReason(slot, run:beatRunID)
            if code == "ready", selected.contains(slot), let pin = fixedPin(slot) { pins[slot] = pin }
            else { groups[code == "ready" ? "not-currently-ready" : code, default:[]].append(slot) }
        }
        let issues = groups.keys.sorted().map { code in
            let (title, remedy) = fixedIssueText(code)
            let affected = groups[code] ?? []
            return FixedWorkflowIssue(code:code, title:title, remedy:remedy, slots:affected, count:affected.count)
        }
        let selection = FixedStartSelection(session:showSessionId, run:beatRunID, position:position, requested:slots, pins:pins)
        let idleBlock = fixedOutputBlock()
        let prepareBlock = idleBlock ?? fixedPositionBlock(position)
        let cannotRetry: String?
        if let prepareBlock { cannotRetry = prepareBlock.remedy }
        else if !fixedFlockPreparationActive || beatRunID == nil || abs(ensemblePosition - position) > 0.001 { cannotRetry = "Prepare Phones at this position first." }
        else if groups.isEmpty { cannotRetry = slots.isEmpty ? "No participating phones." : "Every requested phone is ready." }
        else if let run = beatRunID, retryableFixedSlots(slots.subtracting(pins.keys), run:run).isEmpty {
            cannotRetry = "Wait for in-flight replies or restore the listed prerequisites before retrying."
        } else { cannotRetry = nil }
        func startReason(_ subset: Bool) -> String? {
            guard let block = fixedStartBlock(position:position, requested:slots.count, ready:pins.count, subset:subset) else { return nil }
            return block.title + ". " + block.remedy
        }
        return .init(requested:slots.count, ready:pins.count, issues:issues, contactIssues:fixedContactIssues(outside:slots), startSelection:selection,
                     prepareDisabledReason:prepareBlock?.remedy, retryDisabledReason:cannotRetry,
                     strictDisabledReason:startReason(false), readyDisabledReason:startReason(true),
                     macOnlyDisabledReason:fixedOutputBlock(localOnly:true)?.remedy,
                     abortDisabledReason:!fixedFlockPreparationActive ? "There is no active phone preparation." : silentPreparationBlock())
    }

    private func silentPreparationBlock(allowLocalOwner: Bool = false) -> String? {
        if fixedPhoneOutputOutstanding || fixedStopNeedsRenewal || beatStartPending || beatScheduledStart != nil || ensembleAnchor != nil {
            return "Use Stop or Cancel Start to resolve possible phone output."
        }
        if liveTapOwnsOutputs || (localScorePlaying && !allowLocalOwner) || isArmed || panicLatched || isChangingSession || beatTransportBusy ||
            collectingFixedStop || finishingFixedStop || diagnosticSlot != nil || diagnosticBusy { return "Wait for the controller to be stopped and idle." }
        return nil
    }

    func abortFixedPreparation() {
        guard fixedFlockPreparationActive, silentPreparationBlock() == nil else { return }
        clearSilentPreparation()
        beatStartPrompt = "Phone preparation aborted"
        beatTransportStatus = "Press Prepare Phones to try again, or choose Play Mac only."
        PerformanceSessionRecorder.shared.record("fixed.preparation_aborted")
    }

    func retirePreparationForMacOnly() {
        guard fixedFlockPreparationActive, silentPreparationBlock(allowLocalOwner:true) == nil else { return }
        clearSilentPreparation()
        PerformanceSessionRecorder.shared.record("fixed.preparation_retired_for_mac_only")
    }

    private func clearSilentPreparation() {
        phoneMixTask?.cancel()
        fixedFlockPreparationRequested = false
        cancelEnsembleWork()
        beatRunID = nil
        beatPreparedPosition = nil
    }

    func retryFixedPreparation(position: Double) {
        guard fixedFlockPreparationActive, fixedOutputBlock() == nil, fixedPositionBlock(position) == nil,
              abs(ensemblePosition - position) <= 0.001, let run = beatRunID else { return }
        let targets = retryableFixedSlots(fixedRequestedSlots, run:run)
        guard !targets.isEmpty else { return }
        for slot in targets {
            ensemblePhones[slot]?.failures = 0
            ensemblePhones[slot]?.retryAt = .distantPast
        }
        PerformanceSessionRecorder.shared.record("fixed.preparation_retry", fields:["slots":targets.sorted().map(String.init).joined(separator:",")])
        serviceAvailableEnsemble(position:position, only:targets)
    }

    struct FixedPreflightRow: Identifiable {
        let id: Int
        let seat: String
        let phase: String
        let detail: String
        let ready: Bool
        let lastHello: Date?
        let lastCalibration: Date?
    }

    struct FixedGoReceipt: Identifiable {
        let id: Int
        let seat: String
        let status: String
    }
    @Published private(set) var fixedGoReceipts: [FixedGoReceipt] = []
    @Published private(set) var fixedGoReceiptTime: Date?

    private func preflightSeatLabel(_ slot: Int) -> String {
        let id = beatSeat(for: slot)
        guard let seat = beatSeatChoices.first(where: { $0.id == id }) else { return "No singer / seat" }
        return "\(seat.name) · \(seat.id)"
    }

    var fixedPreflightRows: [FixedPreflightRow] {
        let online = Set(ensembleOnlineSlots)
        let preview = ensembleAutomaticallyIncludesOnline ? online.subtracting(ensembleExcluded) : []
        let now = Date()
        let latestHello = Dictionary(discoveredPhones.values.filter { (1...DeviceAssignmentRegistry.capacity).contains($0.slot) }
            .map { ($0.slot, $0) }, uniquingKeysWith: { $0.receivedAt > $1.receivedAt ? $0 : $1 })
        // A hello can reach the Mac before the phone has an accepted assignment.
        // Retain known slots for the operator even after a session reset or heartbeat expiry.
        return beatSelectedSlots.union(preview).union(latestHello.keys).sorted().map { slot in
            let contact = latestHello[slot]
            let parked = isHotReserve(slot)
            let problem = ensembleAdmissionIssue(slot)
            let prepared = isBroadcasting && problem == nil && (beatRunID.map { hasCurrentPreparation(slot, run:$0) } ?? false)
            let progress = ensemblePhones[slot]
            let phase: String
            let detail: String
            if panicLatched {
                (phase, detail) = ("Stopped", "Emergency STOP is latched")
            } else if !isBroadcasting {
                (phase, detail) = ("Not ready", "Controller network inactive")
            } else if !online.contains(slot), let contact, now.timeIntervalSince(contact.receivedAt) < 6 {
                if slotRouteIssues[slot] != nil, let problem {
                    (phase, detail) = ("Not ready", problem)
                } else {
                    (phase, detail) = ("Contact", contact.reportedDifferentSession ? contact.status : contact.status + " · awaiting current readiness")
                }
            } else if !online.contains(slot) {
                (phase, detail) = ("Offline", "No fresh accepted phone hello. Check the phone’s Wi-Fi and reopen the app.")
            } else if let problem {
                (phase, detail) = ("Not ready", problem)
            } else if let progress, ensembleAnchor != nil, ["Playing", "Joining"].contains(progress.phase) {
                (phase, detail) = (progress.phase, progress.reason)
            } else if let progress, progress.confirmedProof != nil, progress.confirmedMix != phoneMixerLevels(for:slot) {
                let code = progress.pendingMix != nil || progress.phase == "Preparing" ? "mix-pending" : (progress.failureCode ?? "mix-changed")
                let (title, remedy) = fixedIssueText(code)
                (phase, detail) = ("Not ready", title + " · " + remedy)
            } else if prepared {
                (phase, detail) = (parked ? "Parked reserve" : "Ready", "Prepare and mix accepted; clock checked")
            } else if !fixedFlockPreparationRequested {
                (phase, detail) = (parked ? "Parked reserve" : "Not prepared", "Press Prepare Phones")
            } else if let progress, ["Preparing", "Needs attention"].contains(progress.phase) {
                phase = progress.phase
                if let code = progress.failureCode {
                    let (title, remedy) = fixedIssueText(code)
                    detail = title + " · " + remedy
                } else {
                    detail = progress.reason
                }
            } else {
                (phase, detail) = ("Not ready", "Waiting for current Prepare and mix acknowledgements")
            }
            return FixedPreflightRow(id: slot, seat: preflightSeatLabel(slot), phase: phase,
                                     detail: detail, ready: prepared && !parked && !panicLatched,
                                     lastHello: contact?.receivedAt ?? clientReadiness[slot]?.receivedAt,
                                     lastCalibration: slotSyncCalibrations[slot]?.updatedAt)
        }
    }

    var fixedStartReadyCount: Int {
        guard let run = beatRunID, isBroadcasting, !panicLatched else { return 0 }
        return intendedStartingSlots.filter { readyForStart($0, run: run) }.count
    }
    var fixedStartRequestedCount: Int { fixedRequestedSlots.count }

    private func readyForStart(_ slot: Int, run: String) -> Bool {
        ensembleAdmissionIssue(slot) == nil && hasCurrentPreparation(slot, run:run)
    }
    private func hasCurrentPreparation(_ slot: Int, run: String) -> Bool {
        guard ensemblePhones[slot]?.phase == "Ready", ensemblePhones[slot]?.confirmedMix == phoneMixerLevels(for:slot),
              let device = clientReadiness[slot]?.deviceId,
              beatPinnedDevices[slot] == device,
              let signature = ensembleSignature(slot, run: run),
              beatPreparedRequests[slot] == signature,
              preparedSeatClaims[slot] == (ensembleProfile(slot)["seat"] ?? ""),
              ensembleProfile(slot)["beatRun"] == run else { return false }
        return true
    }

    /// Only warn for selected, Ready participants. Use the acknowledged
    /// prepare command, including resolved spatial-light routing, not just the
    /// saved seat toggle. This warning never gates or alters transport.
    var fixedFlockSilentDarkSlots: [Int] {
        guard fixedFlockPreparationActive, let run = beatRunID else { return [] }
        return intendedStartingSlots.sorted().filter { slot in
            guard readyForStart(slot, run: run),
                  PhoneMixerPolicy.definitelySilent(phoneMixerLevels(for: slot)),
                  let preparation = beatPreparedRequests[slot],
                  let payload = (try? JSONSerialization.jsonObject(with: Data(preparation.utf8))) as? [String: Any]
            else { return false }
            return (payload["lights"] as? Bool) == false
        }
    }

    var ensembleAnchor: (position: Double, uptime: Double)?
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
    func isHotReserve(_ slot: Int) -> Bool { PremiereRosterStore.snapshot().namedByID[beatSeat(for: slot)]?.row == 5 }

    func acknowledgedDeviceIdentity(for slot: Int) -> String? { clientReadiness[slot]?.deviceId }

    var ensembleOnlineSlots: [Int] {
        if let fence = transportCallbackFence {
            guard let stamp = acceptedTransportEpoch, fence.isCurrent(stamp) else { return [] }
        }
        return clientReadiness.values.filter { $0.sessionId == showSessionId && Date().timeIntervalSince($0.receivedAt) < 6 }.map(\.slot).sorted()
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
        guard let text = clientReadiness[slot]?.singerProfile else { return [:] }
        if let cached = cachedProfiles[slot], cached.text == text { return cached.fields }
        let fields = (try? JSONSerialization.jsonObject(with:Data(text.utf8)) as? [String:String]) ?? [:]
        cachedProfiles[slot] = (text, fields)
        return fields
    }
    struct FixedSeatClaimTarget: Equatable {
        let slot: Int
        let device: String
        let seat: String
        let session: String
        let routeRevision: UInt64
    }
    @Published private var fixedSeatOwnership: FixedSeatOwnership = {
        guard let data = UserDefaults.standard.data(forKey:"fixedMusicalSeatOwnershipV1"),
              let saved = try? JSONDecoder().decode(FixedSeatOwnership.self, from:data) else { return .init() }
        return saved
    }()
    private var fixedClaimCutoff: [Int: Date] = [:]
    private var cachedProfiles: [Int: (text: String, fields: [String:String])] = [:]

    func fixedSeatClaimTarget(_ slot: Int) -> FixedSeatClaimTarget? {
        guard let ready = clientReadiness[slot], ensembleOnlineSlots.contains(slot),
              !ready.deviceId.isEmpty, !conflictingSlots.contains(slot), slotRouteIssues[slot] == nil,
              let seat = ensembleProfile(slot)["seat"], PremiereRosterStore.snapshot().namedByID[seat] != nil else { return nil }
        return FixedSeatClaimTarget(slot:slot, device:ready.deviceId, seat:seat, session:showSessionId, routeRevision:ready.routeRevision)
    }

    func canChooseFixedSeatOwner(_ target: FixedSeatClaimTarget) -> Bool {
        !localScorePlaying && !liveTapOwnsOutputs && !beatStartPending && !beatTransportBusy &&
            ensembleAnchor == nil && beatScheduledStart == nil && !fixedPhoneOutputOutstanding &&
            !collectingFixedStop && !fixedStopNeedsRenewal && !isChangingSession && !isArmed && !panicLatched &&
            diagnosticSlot == nil && !diagnosticBusy && fixedSeatClaimTarget(target.slot) == target &&
            fixedSeatOwnership.owner(for:target.seat) != target.device
    }

    func chooseFixedSeatOwner(_ target: FixedSeatClaimTarget) {
        guard canChooseFixedSeatOwner(target) else { return }
        let now = Date()
        // Include a last-known offline claimant to remove it from the strict
        // request without revoking its technical assignment or changing its seat.
        let others = clientReadiness.filter { slot, peer in
            peer.deviceId != target.device && (ensembleProfile(slot)["seat"] == target.seat || beatSeat(for:slot) == target.seat)
        }.mapValues(\.deviceId)
        fixedSeatOwnership.choose(seat:target.seat, device:target.device, slot:target.slot, otherSlots:others)
        if let data = try? JSONEncoder().encode(fixedSeatOwnership) {
            UserDefaults.standard.set(data, forKey:"fixedMusicalSeatOwnershipV1")
        }
        for slot in Set(others.keys).union([target.slot]) {
            fixedClaimCutoff[slot] = now
            ensembleTasks.removeValue(forKey:slot)?.cancel()
            ensemblePhones.removeValue(forKey:slot)
            beatPinnedDevices.removeValue(forKey:slot)
            beatPreparedRequests.removeValue(forKey:slot)
            preparedSeatClaims.removeValue(forKey:slot)
            slotSyncCalibrations.removeValue(forKey:slot)
        }
        PerformanceSessionRecorder.shared.record("fixed.seat_choice", device:target.device, slot:target.slot,
            fields:["displacedSlots":others.keys.sorted().map(String.init).joined(separator:",")])
        beatTransportStatus = "Seat assigned to phone \(target.slot) · fresh clock and preparation required."
    }

    private func displacedFixedClaim(_ slot: Int) -> Bool {
        guard fixedSeatOwnership.hasChoices else { return false }
        return fixedSeatOwnership.excludes(slot:slot, device:clientReadiness[slot]?.deviceId,
            reported:ensembleProfile(slot)["seat"], effective:beatSeat(for:slot))
    }

    func fixedSeatOwnershipDetail(_ slot: Int) -> String? {
        if displacedFixedClaim(slot) { return "Superseded · another phone owns this musical seat" }
        if let target = fixedSeatClaimTarget(slot), fixedSeatOwnership.owner(for:target.seat) == target.device {
            return "Musical seat confirmed by operator"
        }
        return nil
    }

    private func conflictingSeatPeers(for slot: Int, seat: String, profile: [String:String]) -> [Int] {
        let claim = profile["seat"] ?? ""
        let approved = PremiereRosterStore.snapshot().approvedBySlot
        let liveSlots = liveTapOwnsOutputs ? Set(liveTapStartingSlots) : nil
        let now = Date()
        return clientReadiness.values.compactMap { peer in
            let other = peer.slot
            guard other != slot, peer.sessionId == showSessionId, now.timeIntervalSince(peer.receivedAt) < 6 else { return nil }
            let otherClaim = ensembleProfile(other)["seat"] ?? ""
            if let liveSlots {
                return liveSlots.contains(other) && effectiveBeatSeat(other, claim:otherClaim, approved:approved) == seat ? other : nil
            }
            guard (!claim.isEmpty && otherClaim == claim) || effectiveBeatSeat(other, claim:otherClaim, approved:approved) == seat,
                  liveTapOwnsOutputs || !displacedFixedClaim(other) else { return nil }
            return other
        }.sorted()
    }

    private func ensembleAdmissionIssue(_ slot: Int) -> String? {
        if let code = slotRouteIssues[slot] {
            return code == "duplicate-endpoint" ? "Duplicate device identity at two live addresses" : "Route changed · waiting for fresh assignment"
        }
        guard ensembleOnlineSlots.contains(slot), let ready = clientReadiness[slot] else { return "Phone offline" }
        if !liveTapOwnsOutputs, displacedFixedClaim(slot) { return "Superseded musical seat · operator selected another phone" }
        guard !conflictingSlots.contains(slot) else { return "Duplicate slot; resolve device assignment" }
        guard !ready.deviceId.isEmpty,
              ensembleOnlineSlots.filter({ clientReadiness[$0]?.deviceId == ready.deviceId }).count == 1 else { return "Duplicate device identity" }
        let profile = ensembleProfile(slot)
        let nativeAudioSupported = profile["platform"] == "iOS" || (profile["platform"] == "Android" && profile["beatAudio"] == "android-native-monotonic-1")
        guard nativeAudioSupported else { return "Native audio unavailable: platform \(profile["platform"] ?? "missing"), audio \(profile["beatAudio"] ?? "missing")" }
        guard profile["resilience"] == "available-ensemble-1" else { return "Client update required: missing available-ensemble-1 resilience capability" }
        let seat = beatSeat(for: slot)
        guard !seat.isEmpty, beatSeatChoices.contains(where: { $0.id == seat }) else { return "Choose a singer / seat" }
        guard conflictingSeatPeers(for:slot, seat:seat, profile:profile).isEmpty else { return "Two phones claim this seat" }
        if spatialLightingActive, let assigned = beatSeatChoices.first(where: { $0.id == seat }),
           seatPlaybackConfiguration(seat).lightsEnabled, spatialLane(for: assigned) != nil {
            guard spatialPlan != nil else { return "Spatial light plan missing or invalid" }
            guard profile["lightRouting"] == SpatialLightPlan.version else { return "Client update required: spatial-light-lanes-1" }
        }
        if !liveTapOwnsOutputs, let cutoff = fixedClaimCutoff[slot], ready.receivedAt < cutoff {
            return "Waiting for fresh seat confirmation"
        }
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
    var liveTapStartingSlots: [Int] {
        if ensembleAutomaticallyIncludesOnline { return Set(ensembleOnlineSlots).subtracting(ensembleExcluded).filter { !isHotReserve($0) }.sorted() }
        return intendedStartingSlots.sorted()
    }
    func liveTapAssignment(slot: Int) throws -> FlockAssignment {
        func refuse(_ reason: String) -> NSError { NSError(domain: "LiveTapAdmission", code: 1, userInfo: [NSLocalizedDescriptionKey: reason]) }
        guard liveTapOwnsOutputs, !fixedPhoneOutputOutstanding, !panicLatched, !isChangingSession else { throw refuse("Live tap requires a fresh, stopped production session") }
        guard liveTapStartingSlots.contains(slot) else { throw refuse("Phone is excluded or parked") }
        if let issue = ensembleAdmissionIssue(slot) { throw refuse(issue) }
        guard PhoneMixerPolicy.maximumGain(advertisedVersion: ensembleProfile(slot)["liveTap"], supportedVersion: FlockWireContract.version) == 1 else { throw refuse("Phone update required for Live tap; unsupported mixer capability") }
        guard let device = clientReadiness[slot]?.deviceId,
              let seat = PremiereRosterStore.snapshot().namedByID[beatSeat(for: slot)] else { throw refuse("Missing admitted identity or seat") }
        let config = seatPlaybackConfiguration(seat.id)
        guard config.audioOffsetMs == 0, config.lightOffsetMs == 0 else { throw refuse("Live tap does not yet support seat timing offsets; use fixed tempo or set offsets to zero") }
        let route = config.electronicsRoute == "default"
            ? (electronicsRouteOverrides[String(slot)] ?? (seat.column <= 5 ? "left" : seat.column <= 10 ? "stereo" : "right")) : config.electronicsRoute
        let mix = PhoneMixerPolicy.liveTap(phoneMixerLevels(for: slot), primersEnabled: primerPlaybackEnabled && config.primersEnabled)
        var assignment = FlockAssignment(identity: .init(deviceID: device, seatID: seat.id, slot: slot),
            primerLane: config.smartphoneRole ?? seat.part, primerBank: dryPrimerTones ? "dry" : "normal",
            electronicsRoute: route, contentManifestSHA256: FlockTimelineContract.contentManifestSHA256,
            mix: mix,
            lightsEnabled: config.lightsEnabled,
            audioOffsetMs: config.audioOffsetMs, lightOffsetMs: config.lightOffsetMs)
        let lighting = try SpatialLightRouting.fields(orientation: stageOrientation, row: seat.row, column: seat.column,
            part: seat.part, enabled: config.lightsEnabled, capability: ensembleProfile(slot)["lightRouting"],
            planHash: spatialPlan?.hash, laneOverride: config.spatialLaneOverride)
        if assignment.lightsEnabled {
            if lighting["lights"] as? Bool == false {
                // Match legacy inactive/unassigned spatial seat handling explicitly.
                assignment = FlockAssignment(identity: assignment.identity, primerLane: assignment.primerLane,
                    primerBank: assignment.primerBank, electronicsRoute: assignment.electronicsRoute,
                    contentManifestSHA256: assignment.contentManifestSHA256, mix: assignment.mix, lightsEnabled: false)
            } else if let routing = lighting["lightRouting"] as? String {
                assignment.lightRouting = routing
                assignment.lightLane = lighting["lightLane"] as? String
                assignment.lightPlanHash = lighting["lightPlanHash"] as? String
            } else {
                assignment.lightRouting = "legacy-seat"
                assignment.lightPlanHash = FlockTimelineContract.beatTransportSHA256
            }
        }
        if phoneRehearsalGain != 1 {
            guard ensembleProfile(slot)["liveTapGain"] == FlockAssignment.boostCapability else {
                throw refuse("Phone update required for rehearsal boost; return Flock boost to 100%")
            }
            assignment.rehearsalGain = phoneRehearsalGain
            assignment.gainCapability = FlockAssignment.boostCapability
        }
        try assignment.validate()
        return assignment
    }
    func sendLiveTapOffer(_ offer: FlockAdmissionOffer) async throws {
        let current = try liveTapAssignment(slot: offer.identity.slot)
        guard current.identity == offer.identity, UUID(uuidString: showSessionId) == offer.sessionID else { throw CancellationError() }
        let value = try JSONSerialization.jsonObject(with: JSONEncoder().encode(offer))
        let payload = String(data: try JSONSerialization.data(withJSONObject: ["action": "tapOffer", "offer": value]), encoding: .utf8)!
        try await beatSend(slot: offer.identity.slot, device: offer.identity.deviceID, payload: payload)
    }
    private func ensembleSignature(_ slot: Int, run: String) -> String? {
        guard let hash = (ensembleProfile(slot)["platform"] == "Android" ? ensembleAndroidHash : ensembleHash) else { return nil }
        // Position is deliberately excluded: a healthy playing phone must never
        // reload assets every beat. GO supplies the exact future join position.
        return try? beatRequest(slot: slot, position: 0, run: run, hash: hash)
    }
    private func cancelEnsembleWork() {
        cancelPendingBeatStart()
        ensembleGeneration += 1
        for task in ensembleTasks.values { task.cancel() }
        ensembleTasks.removeAll()
        ensemblePhones.removeAll()
        ensembleAnchor = nil
        beatPreparedRequests.removeAll()
        beatPinnedDevices.removeAll()
        preparedSeatClaims.removeAll()
    }
    func serviceAvailableEnsemble(position: Double, only retrySlots: Set<Int>? = nil) {
        guard fixedFlockPreparationActive, !beatStartPending,
              !localScorePlaying || ensembleAnchor != nil else { return }
        guard position.isFinite, position >= 0 else { return }
        if ensembleAnchor == nil, abs(ensemblePosition - position) > 0.001 {
            cancelEnsembleWork()
            beatRunID = nil
            beatPreparedPosition = nil
        }
        ensemblePosition = position
        guard !panicLatched, !isArmed, isBroadcasting, !isChangingSession, !beatTransportBusy, diagnosticSlot == nil, !diagnosticBusy else { return }
        if beatRunID == nil { beatRunID = UUID().uuidString }
        guard let run = beatRunID else { return }
        if let anchor = ensembleAnchor, let score = ensembleScore,
           anchor.position + ProcessInfo.processInfo.systemUptime - anchor.uptime >= score.durationSeconds {
            Task { await finishBeatTransport() }; return
        }
        // Fixed-tempo runs have no late Prepare or automatic join. The prepared
        // selection remains intact for a new explicit attempt after Stop.
        guard ensembleAnchor == nil, !fixedPhoneOutputOutstanding else { return }
        if retrySlots == nil, ensembleAutomaticallyIncludesOnline { beatSelectedSlots.formUnion(Set(ensembleOnlineSlots).subtracting(ensembleExcluded)) }
        let targets = retrySlots.map { beatSelectedSlots.intersection($0) } ?? beatSelectedSlots
        for slot in targets.sorted() {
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
            let assetsCurrent = same && remote["beatRun"] == run && remote["beatStarted"] != "true" &&
                preparedSeatClaims[slot] == (remote["seat"] ?? "") && beatPreparedRequests[slot] == signature &&
                beatPinnedDevices[slot] == identity && previous?.confirmedProof != nil
            if assetsCurrent, previous?.confirmedMix == phoneMixerLevels(for:slot) {
                // Admission has passed again; the unchanged native preparation
                // is still valid. Do not reload audio after a transient probe.
                ensemblePhones[slot]?.phase = "Ready"
                ensemblePhones[slot]?.reason = isHotReserve(slot) ? "Hot reserve ready · parked" : "Assets, outputs and clock checked"
                continue
            }
            // Leave a changed mix held until an explicit Apply or affected-phone retry.
            if assetsCurrent, retrySlots == nil || previous?.pendingMix != nil { continue }
            if same, let previous, previous.failures >= 3 || previous.retryAt > Date() { continue }
            let generation = ensembleGeneration, session = showSessionId
            let routeRevision = slotRouteRevisions[slot] ?? 0
            let claimCutoff = fixedClaimCutoff[slot]
            let claimedSeat = remote["seat"] ?? ""
            if assetsCurrent {
                ensemblePhones[slot]?.phase = "Preparing"
                ensemblePhones[slot]?.preparationStage = "mix"
                ensemblePhones[slot]?.reason = "Awaiting current mix acknowledgement"
                ensemblePhones[slot]?.failureCode = nil
            } else {
                beatPreparedRequests.removeValue(forKey: slot)
                beatPinnedDevices.removeValue(forKey: slot)
                preparedSeatClaims.removeValue(forKey: slot)
                ensemblePhones[slot] = EnsemblePhoneProgress(phase: "Preparing", reason: "Checking local audio and outputs", signature: signature, device: identity, failures: same ? (previous?.failures ?? 0) : 0)
            }
            ensembleTasks[slot] = Task { @MainActor [weak self] in
                guard let self else { return }
                defer { if self.ensembleGeneration == generation, self.slotRouteRevisions[slot] ?? 0 == routeRevision, self.fixedClaimCutoff[slot] == claimCutoff { self.ensembleTasks.removeValue(forKey: slot) } }
                do {
                    // Monona Build 41 clients took 31–34 s to return a terminal Prepare reply.
                    // This per-phone budget does not extend Go, Stop, or readiness freshness.
                    if !assetsCurrent { try await self.beatSend(slot: slot, device: identity, payload: signature, timeout: 40) }
                    try Task.checkCancellation()
                    guard generation == self.ensembleGeneration, session == self.showSessionId, self.slotRouteRevisions[slot] ?? 0 == routeRevision, self.fixedClaimCutoff[slot] == claimCutoff,
                          self.ensembleSignature(slot, run: run) == signature else { throw CancellationError() }
                    self.ensemblePhones[slot]?.preparationStage = "mix"
                    self.ensemblePhones[slot]?.reason = "Prepare accepted · awaiting mix confirmation"
                    let confirmedMix = try await self.sendCurrentPhoneMix(slot:slot, device:identity, updatePrepared:false)
                    guard self.ensembleAdmissionIssue(slot) == nil, generation == self.ensembleGeneration, self.slotRouteRevisions[slot] ?? 0 == routeRevision, self.fixedClaimCutoff[slot] == claimCutoff,
                          self.clientReadiness[slot]?.deviceId == identity,
                          (self.ensembleProfile(slot)["seat"] ?? "") == claimedSeat,
                          self.ensembleSignature(slot, run: run) == signature else { throw CancellationError() }
                    self.preparedSeatClaims[slot] = claimedSeat
                    self.beatPinnedDevices[slot] = identity
                    self.beatPreparedRequests[slot] = signature
                    self.ensemblePhones[slot]?.confirmedMix = confirmedMix
                    self.ensemblePhones[slot]?.confirmedProof = UUID()
                    self.ensemblePhones[slot]?.phase = "Ready"
                    self.ensemblePhones[slot]?.reason = isHotReserve(slot) ? "Hot reserve ready · parked" : "Assets, outputs and clock checked"
                    self.ensemblePhones[slot]?.failures = 0
                    self.ensemblePhones[slot]?.retryAt = Date().addingTimeInterval(3)
                    self.beatPreparedPosition = self.ensemblePosition
                } catch is CancellationError { } catch {
                    guard generation == self.ensembleGeneration, session == self.showSessionId, self.slotRouteRevisions[slot] ?? 0 == routeRevision, self.fixedClaimCutoff[slot] == claimCutoff else { return }
                    PerformanceSessionRecorder.shared.record("device.preparation_error", device:identity, slot:slot, fields:["domain":(error as NSError).domain,"code":String((error as NSError).code)])
                    let failures = (self.ensemblePhones[slot]?.failures ?? 0) + 1
                    self.ensemblePhones[slot]?.phase = "Needs attention"
                    let stage = self.ensemblePhones[slot]?.preparationStage ?? "prepare"
                    self.ensemblePhones[slot]?.failureCode = self.preparationFailureCode(error, stage:stage)
                    self.ensemblePhones[slot]?.reason = error.localizedDescription + (failures >= 3 ? " · press Prepare Phones to retry" : "")
                    self.ensemblePhones[slot]?.failures = failures
                    self.ensemblePhones[slot]?.retryAt = Date().addingTimeInterval(EnsembleRecoveryPolicy.retryDelay(failures: failures, slot: slot))
                }
            }
        }
    }
    private func beatSend(slot: Int, device: String, payload: String, timeout: Double = 4, attempt: String? = nil) async throws {
        try Task.checkCancellation()
        let session = showSessionId
        let routeRevision = slotRouteRevisions[slot] ?? 0
        let action = ((try? JSONSerialization.jsonObject(with: Data(payload.utf8))) as? [String:Any])?["action"] as? String ?? "command"
        let broadcaster = try await broadcasterTask.value
        let identity = await broadcaster.reserveCueIdentity(slot: slot)
        let sent = ProcessInfo.processInfo.systemUptime
        let deadline = sent + timeout
        let trace = attempt.map { FixedCommandReceiptContext(attempt:$0, action:action, sent:sent, deadline:deadline) }
        defer { if trace != nil { Task { await broadcaster.finishFixedCommand(identity.cueId) } } }
        let recorder = PerformanceSessionRecorder.shared
        func note(_ kind: String, _ fields: [String:String], reported: Bool = false) {
            guard let attempt else { return }
            recorder.receipt(kind, attempt: attempt, evidence: reported ? "device-reported" : "controller-observed",
                             device: device, slot: slot, fields: fields.merging(["action":action, "cue":identity.cueId]) { first, _ in first })
        }
        func checkTarget(beforeSend: Bool = false) throws {
            try Task.checkCancellation()
            guard !panicLatched, !isChangingSession, showSessionId == session, identity.sessionId == session else { throw CancellationError() }
            if action == "stop", attempt != nil {
                guard fixedPossibleOutputs[slot] == device else { throw CancellationError() }
            } else {
                guard slotRouteRevisions[slot] ?? 0 == routeRevision, slotRouteIssues[slot] == nil,
                      clientReadiness[slot]?.deviceId == device else { throw CancellationError() }
            }
            if let attempt {
                guard fixedAttempt == attempt, beatStartPending else { throw CancellationError() }
                if beforeSend, action == "go" {
                    guard let run = beatRunID, intendedStartingSlots.contains(slot),
                          let pin = fixedGoAdmissionPins[slot], fixedPin(slot) == pin,
                          readyForStart(slot, run: run) else { throw CancellationError() }
                }
            }
        }
        try checkTarget(beforeSend: true)
        sessionCueTiming[identity.cueId] = (sent, deadline, action)
        if sessionCueTiming.count > 512 { sessionCueTiming = sessionCueTiming.filter { sent - $0.value.sent < 60 } }
        // Build 41 remembers a duplicate cue's original result. A first arrival
        // later than 250 ms is stale, hence the early first retry. Never issue
        // a new Go identity to recover a missing receipt.
        let sendOffsets = attempt == nil ? [0.0] : [0.0, 0.10, 0.85]
        var transmissions = 0
        while ProcessInfo.processInfo.systemUptime < deadline {
            try checkTarget()
            if let (ack, _) = cueAcknowledgements[identity.cueId], ack.matches(identity), ack.deviceId == device {
                let fields = ["action":action, "status":ack.status, "cue":identity.cueId,
                              "controllerObservationDelayMs":String((ProcessInfo.processInfo.systemUptime-sent)*1000),
                              "rejectionCategory":BeatCueRejection.category(ack.detail)]
                recorder.record(ack.successful ? "command.acceptance_observed" : "command.rejected", evidence:"device-reported", device:device, slot:slot, fields:fields)
                note("fixed.command_reply", fields, reported: true)
                guard ack.successful else { throw NSError(domain:"Rehearsal",code:2,userInfo:[NSLocalizedDescriptionKey:ack.detail]) }
                guard action != "go" || ack.status == "scheduled", action != "stop" || ack.status == "stopped",
                      !["prepare","mix"].contains(action) || ack.status == "accepted" else {
                    throw NSError(domain:"Rehearsal",code:4,userInfo:[NSLocalizedDescriptionKey:"Unexpected acknowledgement for " + action])
                }
                return
            }
            let elapsed = ProcessInfo.processInfo.systemUptime - sent
            if transmissions < sendOffsets.count, elapsed >= sendOffsets[transmissions] {
                try checkTarget(beforeSend: true)
                transmissions += 1
                if action == "go", transmissions == 1, attempt != nil {
                    fixedPossibleOutputs[slot] = device
                    fixedGoCues[slot] = identity
                }
                note("fixed.transmission", ["number":String(transmissions), "elapsedMs":String(elapsed*1000),
                     "timeoutSeconds":String(timeout)])
                do {
                    _ = try await broadcaster.sendBeatTransport(slot: slot, deviceId: device, payload: payload, identity: identity, receiptContext: trace, expectedRouteRevision: routeRevision, isFixedPrepare: action == "prepare" && attempt == nil)
                    recorder.record("command.sent", device:device, slot:slot, fields:["action":action, "cue":identity.cueId, "timeoutSeconds":String(timeout), "protocolSession":session, "transmission":String(transmissions)])
                } catch let error as FixedRouteSendError {
                    // This exception is raised before the socket write. An ambiguous
                    // first write or any earlier transmission retains its Stop obligation.
                    if transmissions == 1, action == "go", fixedAttempt == attempt, fixedGoCues[slot] == identity, !priorOutputSlots.contains(slot) {
                        fixedPossibleOutputs.removeValue(forKey:slot)
                        fixedGoCues.removeValue(forKey:slot)
                    }
                    note("fixed.route_rejected_before_write", ["number":String(transmissions)])
                    throw error
                } catch {
                    note("fixed.send_failed", ["number":String(transmissions)])
                    if transmissions == sendOffsets.count { throw error }
                }
            }
            try await Task.sleep(nanoseconds: attempt == nil ? 100_000_000 : 25_000_000)
        }
        let fields = ["action":action,"cue":identity.cueId,"timeoutSeconds":String(timeout),"transmissions":String(transmissions)]
        recorder.record("command.ack_timeout", device:device, slot:slot, fields:fields)
        note("fixed.ack_timeout", fields)
        throw NSError(domain:"Rehearsal",code:3,userInfo:[NSLocalizedDescriptionKey:"Phone acknowledgement timed out"])
    }
    private func ensembleGoPayload(run: String, position: Double, start: Double, rejoin: Bool) throws -> String {
        String(data: try JSONSerialization.data(withJSONObject: ["action":"go", "run":run,
            "position":position, "startAt":start, "rejoin":rejoin]), encoding: .utf8)!
    }
    private var fixedRequestedSlots: Set<Int> {
        if !ensembleAutomaticallyIncludesOnline { return intendedStartingSlots }
        return intendedStartingSlots.union(ensembleOnlineSlots.filter { !ensembleExcluded.contains($0) && !isHotReserve($0) && !displacedFixedClaim($0) })
    }

    private func preparationFailureCode(_ error: Error, stage: String) -> String {
        let failure = error as NSError
        guard failure.domain == "Rehearsal" else { return stage + "-send-failed" }
        if failure.code == 3 { return stage == "mix" ? "mix-ack-timeout" : "preparation-ack-timeout" }
        if failure.code == 4 { return stage + "-unexpected-ack" }
        guard failure.code == 2 else { return stage + "-send-failed" }
        let detail = error.localizedDescription
        let known = BeatCueRejection.category(detail)
        if known != "other-phone-error", known != "none-reported" { return known }
        if detail.contains("Built-in speaker output with nonzero volume is required") { return "speaker-not-ready" }
        if detail.localizedCaseInsensitiveContains("spatial") { return "spatial-plan-mismatch" }
        let assetErrors = ["checksum", "SHA-256 mismatch", "verified current/next audio window", "Required audio asset is missing",
                          "Every required audio asset must be prepared", "validated normal/dry primer manifest", "validated MIDI 37"]
        if assetErrors.contains(where:detail.contains) { return "asset-integrity" }
        if detail.contains("Position outside piece") { return "invalid-score-position" }
        if detail.contains("Choose a valid singer seat") || detail.contains("Invalid electronics route") || detail.contains("Missing primer lane") {
            return "seat-route-invalid"
        }
        if detail.contains("Preparation cancelled") { return "preparation-cancelled" }
        return stage + "-rejected"
    }

    private func fixedEligibilityReason(_ slot: Int, run: String?) -> String {
        if !isBroadcasting { return "network-inactive" }
        if let issue = slotRouteIssues[slot] { return issue }
        if displacedFixedClaim(slot) { return "musical-seat-superseded" }
        let accepted = clientReadiness[slot]
        if accepted?.sessionId != showSessionId || Date().timeIntervalSince(accepted?.receivedAt ?? .distantPast) >= 6 {
            let contacts = discoveredPhones.values.filter { phone in
                phone.slot == slot && (accepted == nil || accepted?.deviceId == phone.deviceID) &&
                    Date().timeIntervalSince(phone.receivedAt) < 6
            }
            if contacts.count == 1, let current = contacts.first, let issue = discoveryIssue(current) { return issue }
        }
        if clientReadiness[slot] == nil {
            if discoveredPhones.values.contains(where:{ $0.slot == slot && Date().timeIntervalSince($0.receivedAt) < 6 }) {
                return "hello-seen-assignment-unconfirmed"
            }
            return lastAcceptedHellos[slot] == nil ? "no-current-session-hello" : "discovery-stale"
        }
        if let issue = ensembleAdmissionIssue(slot) {
            if issue == "Client update required: spatial-light-lanes-1" { return "spatial-capability-missing" }
            for (prefix, code) in [("Phone offline","discovery-stale"), ("Duplicate slot","duplicate-slot"),
                ("Duplicate device","duplicate-device"), ("Two phones","duplicate-seat"), ("Choose a singer","missing-seat"), ("Waiting for fresh seat","seat-refresh-needed"),
                ("Mac waiting","clock-missing"), ("Mac clock expired","clock-stale"),
                ("Phone waiting","phone-clock-unstable"), ("Phone STOP","phone-stop-latched"),
                ("Spatial light plan","spatial-plan-unavailable"), ("Client update","capability-mismatch"),
                ("Native audio","native-audio-unavailable")] where issue.hasPrefix(prefix) { return code }
            return "admission-unavailable"
        }
        guard let run else { return "not-prepared" }
        if let progress = ensemblePhones[slot], progress.confirmedProof != nil, progress.confirmedMix != phoneMixerLevels(for:slot) {
            if progress.pendingMix != nil || progress.phase == "Preparing" { return "mix-pending" }
            return progress.failureCode ?? "mix-changed"
        }
        if let progress = ensemblePhones[slot], progress.phase == "Preparing" {
            return progress.preparationStage == "mix" ? "mix-pending" : "prepare-pending"
        }
        if let progress = ensemblePhones[slot], progress.phase == "Needs attention" {
            if let code = progress.failureCode { return code }
            let reason = BeatCueRejection.category(progress.reason)
            if reason != "other-phone-error" { return reason }
            return progress.reason.contains("timed out") ? "preparation-ack-timeout" : "preparation-failed"
        }
        if let claim = preparedSeatClaims[slot], claim != (ensembleProfile(slot)["seat"] ?? "") { return "seat-changed" }
        guard let device = beatPinnedDevices[slot] else { return "preparation-or-mix-unconfirmed" }
        guard device == clientReadiness[slot]?.deviceId else { return "identity-changed" }
        guard let signature = ensembleSignature(slot, run: run), beatPreparedRequests[slot] == signature else { return "preparation-or-mix-unconfirmed" }
        guard ensembleProfile(slot)["beatRun"] == run else { return "phone-run-mismatch" }
        return ensemblePhones[slot]?.phase == "Ready" && preparedSeatClaims[slot] == (ensembleProfile(slot)["seat"] ?? "") ? "ready" : "not-currently-ready"
    }

    private func beginFixedAttempt(position: Double, allowReadySubset: Bool, slots: Set<Int>, selection: FixedStartSelection? = nil) -> (String, Set<Int>) {
        let recorder = PerformanceSessionRecorder.shared
        let attempt = recorder.beginAttempt(mode: allowReadySubset ? "ensemble-ready-override" : "ensemble",
            fields: ["requestedScoreSeconds":String(position), "protocolSession":showSessionId,
                     "protocolRun":beatRunID ?? "unavailable", "requested":String(slots.count)])
        var ready: Set<Int> = []
        let displaced = beatSelectedSlots.union(ensembleOnlineSlots).filter(displacedFixedClaim)
        for slot in displaced.sorted() {
            let claim = ensembleProfile(slot)["seat"] ?? ""
            var fields = ["reason":"musical-seat-superseded", "go":"never-sent", "stop":"not-required"]
            if PremiereRosterStore.snapshot().namedByID[claim] != nil { fields["musicalSeat"] = claim }
            if let owner = fixedSeatOwnership.owner(for:claim),
               let ownerSlot = clientReadiness.values.first(where:{ $0.deviceId == owner })?.slot { fields["ownerSlot"] = String(ownerSlot) }
            recorder.receipt("fixed.not_requested", attempt:attempt, device:clientReadiness[slot]?.deviceId, slot:slot, fields:fields)
        }
        for slot in slots.sorted() {
            var reason = fixedEligibilityReason(slot, run: beatRunID)
            if reason == "ready", let selection {
                if selection.pins[slot] == nil { reason = "not-ready-in-shown-cohort" }
                else if selection.pins[slot] != fixedPin(slot) { reason = "shown-preparation-changed" }
            }
            if reason == "ready", intendedStartingSlots.contains(slot) { ready.insert(slot) }
            var fields = ["eligibleAtClick":String(ready.contains(slot)), "reason":reason,
                "lastAcceptedHelloUnix":lastAcceptedHellos[slot].map { String($0.timeIntervalSince1970) } ?? "unavailable",
                "lastCalibrationUnix":lastAcceptedCalibrations[slot].map { String($0.timeIntervalSince1970) } ?? "unavailable",
                "routeRevision":String(slotRouteRevisions[slot] ?? 0)]
            if let seen = discoveredPhones.values.filter({ $0.slot == slot }).map(\.receivedAt).max() {
                fields["lastObservedHelloUnix"] = String(seen.timeIntervalSince1970)
            }
            if let target = fixedSeatClaimTarget(slot), fixedSeatOwnership.owner(for:target.seat) == target.device {
                fields["operatorConfirmedMusicalSeat"] = target.seat
            }
            if reason == "duplicate-seat" {
                fields["otherFreshSlots"] = conflictingSeatPeers(for:slot, seat:beatSeat(for:slot), profile:ensembleProfile(slot)).map(String.init).joined(separator:",")
            }
            recorder.receipt("fixed.preflight", attempt: attempt, device: clientReadiness[slot]?.deviceId, slot: slot, fields:fields)
        }
        return (attempt, ready)
    }

    func recordFixedLocalHold(position: Double, allowReadySubset: Bool, reason: String) {
        guard !fixedStopNeedsRenewal, !collectingFixedStop, !finishingFixedStop else { return }
        let slots = fixedRequestedSlots
        let (attempt, _) = beginFixedAttempt(position: position, allowReadySubset: allowReadySubset, slots: slots)
        let code = reason == "mac-mixer-silent" ? reason : "mac-output-unavailable"
        PerformanceSessionRecorder.shared.receipt("fixed.hold", attempt: attempt,
            fields:["reason":code, "successful":"0", "requested":String(slots.count), "goSent":"false"])
        beatStartPrompt = code == "mac-mixer-silent" ? "Start held · Mac mixer is silent" : "Start held · Mac output unavailable"
        beatTransportStatus = "Check Mac audio before starting. No Go was sent."
    }

    func startBeatTransport(position: Double, allowReadySubset: Bool = false, selection: FixedStartSelection? = nil) async {
        let recorder = PerformanceSessionRecorder.shared
        let slots = selection?.requested ?? fixedRequestedSlots
        let (attempt, initiallyReady) = beginFixedAttempt(position: position, allowReadySubset: allowReadySubset, slots: slots, selection:selection)
        func hold(_ code: String, _ prompt: String, _ detail: String, affected: Set<Int> = []) {
            recorder.receipt("fixed.hold", attempt: attempt, fields:["reason":code, "successful":"0",
                "affectedSlots":affected.sorted().map(String.init).joined(separator:",")])
            beatStartPrompt = "Start held · " + prompt
            beatTransportStatus = detail
        }
        if let block = fixedOutputBlock() {
            hold(block.code, block.title, block.remedy, affected:fixedStopNeedsRenewal ? Set(fixedPossibleOutputs.keys) : slots.subtracting(initiallyReady))
            return
        }
        if let selection, selection.session != showSessionId || selection.run != beatRunID || abs(selection.position-position) > 0.001 || (!allowReadySubset && slots != fixedRequestedSlots) {
            hold("shown-cohort-changed", "Review the current flock", "The session, position or requested group changed. Review the current panel and press Play again.")
            return
        }
        if let block = fixedStartBlock(position:position, requested:slots.count, ready:initiallyReady.count, subset:allowReadySubset) {
            hold(block.code, block.title, block.remedy, affected:slots.subtracting(initiallyReady))
            return
        }
        guard let run = beatRunID else { return }
        let frozenPins = Dictionary(uniqueKeysWithValues: initiallyReady.compactMap { slot in fixedPin(slot).map { (slot, $0) } })
        fixedGoAdmissionPins = frozenPins
        fixedAttempt = attempt
        expectedFixedStops.removeAll()
        fixedStopWave = nil
        automaticStopRetried.removeAll()
        recoveryHeldSince = nil
        fixedGoCues.removeAll()
        let request = UUID()
        beatStartRequest = request
        beatStartPending = true
        let generation = ensembleGeneration, session = showSessionId
        defer {
            if beatStartRequest == request { beatStartPending = false; beatTransportBusy = false }
        }
        let requestedAt = ProcessInfo.processInfo.systemUptime
        var gate = FlockStartGate(required: slots)
        var subsetGate = FlockSubsetPreparationGate(required: initiallyReady, requestedAt: requestedAt)
        var chosen = slots
        while true {
            guard !Task.isCancelled, request == beatStartRequest, !panicLatched, !isArmed,
                  !isChangingSession, session == showSessionId, generation == ensembleGeneration,
                  diagnosticSlot == nil, !diagnosticBusy else {
                recorder.receipt("fixed.interrupted", attempt: attempt, fields:["phase":"stability", "successful":"0"])
                return
            }
            let ready = initiallyReady.intersection(intendedStartingSlots).filter { frozenPins[$0] != nil && fixedPin($0) == frozenPins[$0] && readyForStart($0, run: run) }
            let now = ProcessInfo.processInfo.systemUptime
            if allowReadySubset {
                beatStartPrompt = "Verifying \(ready.count) Ready phones"
                if let stable = subsetGate.observe(ready: ready, now: now) { chosen = stable; break }
            } else {
                guard fixedRequestedSlots == slots, ready == slots else {
                    hold("strict-readiness-changed", "flock readiness changed", "No Go was sent. Choose Play with Ready Phones or Play Mac only.", affected:slots.subtracting(ready))
                    return
                }
                beatStartPrompt = "Verifying \(slots.count) ready phones"
                if gate.observe(ready: ready, now: now) { break }
            }
            guard now - requestedAt < 5 else {
                hold("no-stable-ready-phone", "no stable Ready phone", "Retry Play with Ready Phones or choose Play Mac only.")
                return
            }
            do { try await Task.sleep(nanoseconds: 100_000_000) } catch {
                recorder.receipt("fixed.interrupted", attempt: attempt, fields:["phase":"stability", "successful":"0"])
                return
            }
        }
        let candidates = chosen
        let pins = beatPinnedDevices.filter { candidates.contains($0.key) }
        beatTransportBusy = true
        let advance = candidates.map { slot -> Double in
            let config = seatPlaybackConfiguration(beatSeat(for: slot))
            return max(0, -min(config.audioOffsetMs, config.lightOffsetMs))
        }.max() ?? 0
        let lead = Double(max(8000, eventTriggerLeadTimeMs)) + advance
        let start = Date().timeIntervalSince1970 * 1000 + lead
        let startUptime = ProcessInfo.processInfo.systemUptime + lead / 1000
        // Protect the earliest seat offset as well as the Mac start.
        let decisionDeadline = startUptime - advance / 1000 - 0.5
        beatStartPrompt = "Scheduling flock · \(candidates.count) of \(slots.count) ready"
        for slot in slots.subtracting(candidates).sorted() {
            recorder.receipt("fixed.excluded", attempt: attempt, device: clientReadiness[slot]?.deviceId, slot: slot,
                fields:["reason":initiallyReady.contains(slot) ? "readiness-lost-before-go" : "not-ready-at-click", "go":"never-sent", "stop":"not-required"])
        }
        let seatLabels = Dictionary(uniqueKeysWithValues: candidates.map { ($0, preflightSeatLabel($0)) })
        fixedGoReceiptTime = Date()
        fixedGoReceipts = candidates.sorted().map {
            FixedGoReceipt(id: $0, seat: seatLabels[$0] ?? "", status: "Awaiting Go receipt")
        }
        var rejectionReasons: [Int: String] = [:]
        let confirmed = await withTaskGroup(of: (Int, Bool, String).self, returning: Set<Int>.self) { group in
            for slot in candidates {
                guard let device = pins[slot] else { continue }
                group.addTask { @MainActor in
                    do {
                        try await self.beatSend(slot: slot, device: device,
                            payload: self.ensembleGoPayload(run: run, position: position, start: start, rejoin: false), timeout: 3, attempt: attempt)
                        return (slot, true, "")
                    } catch { return (slot, false, self.commandFailureReason(error)) }
                }
            }
            var result: Set<Int> = []
            for await (slot, accepted, reason) in group {
                if accepted { result.insert(slot) } else { rejectionReasons[slot] = reason }
                recorder.receipt("fixed.go_outcome", attempt: attempt, device: pins[slot], slot: slot,
                    fields:["outcome":accepted ? "scheduled" : reason])
                if self.beatStartRequest == request, let index = self.fixedGoReceipts.firstIndex(where: { $0.id == slot }) {
                    self.fixedGoReceipts[index] = FixedGoReceipt(id: slot, seat: seatLabels[slot] ?? "",
                        status: accepted ? "Go accepted · scheduled" : "Go not confirmed · " + reason)
                }
            }
            return result
        }
        func current() -> Bool {
            request == beatStartRequest && !Task.isCancelled && !panicLatched && !isChangingSession &&
                generation == ensembleGeneration && session == showSessionId
        }
        func stillEligible(_ slot: Int) -> Bool {
            guard intendedStartingSlots.contains(slot), fixedPin(slot) == frozenPins[slot], readyForStart(slot, run: run),
                  let cue = fixedGoCues[slot], let (ack, _) = cueAcknowledgements[cue.cueId],
                  ack.matches(cue), ack.deviceId == pins[slot], ack.status == "scheduled" else { return false }
            return true
        }
        guard current() else {
            recorder.receipt("fixed.interrupted", attempt: attempt, fields:["phase":"go", "successful":"0"])
            return
        }
        let eligible = confirmed.filter(stillEligible)
        let sent = Set(fixedPossibleOutputs.keys)
        let uncertain = sent.subtracting(eligible)
        let safelyStopped = await withTaskGroup(of: (Int, Bool, String).self, returning: Set<Int>.self) { group in
            for slot in uncertain {
                guard let device = pins[slot] else { continue }
                group.addTask { @MainActor in
                    do {
                        try await self.beatSend(slot: slot, device: device, payload: "{\"action\":\"stop\"}", timeout: 2, attempt: attempt)
                        return (slot, true, "stopped")
                    } catch { return (slot, false, self.commandFailureReason(error)) }
                }
            }
            var stopped: Set<Int> = []
            for await (slot, ok, reason) in group {
                recorder.receipt("fixed.scoped_stop", attempt: attempt, device: pins[slot], slot: slot, fields:["outcome":reason])
                if ok {
                    stopped.insert(slot)
                    if self.fixedAttempt == attempt { self.fixedPossibleOutputs.removeValue(forKey: slot) }
                }
            }
            return stopped
        }
        guard current() else {
            recorder.receipt("fixed.interrupted", attempt: attempt, fields:["phase":"scoped-stop", "successful":"0"])
            return
        }
        let participants = eligible.filter(stillEligible)
        let refusal = ConfirmedSubsetStartPolicy.hold(requested:slots, currentRequested:fixedRequestedSlots,
            sent:sent, eligible:eligible, stillEligible:participants, safelyStopped:safelyStopped,
            allowSubset:allowReadySubset, beforeDeadline:ProcessInfo.processInfo.systemUptime < decisionDeadline)
        if let (code, message, affected) = refusal {
            let suffix = affected.isEmpty ? "" : " · slots " + affected.sorted().map(String.init).joined(separator:", ")
            hold(code, message + suffix, "Stopping the attempted flock.", affected: affected)
            let reasonPrompt = beatStartPrompt
            await stopBeatTransport()
            if !panicLatched {
                beatStartPrompt = reasonPrompt
                if !fixedPhoneOutputOutstanding { beatTransportStatus = "Flock stopped. Prepare Phones to retry or choose Play Mac only." }
            }
            return
        }
        let excluded = slots.subtracting(participants)
        let exclusionText = excluded.isEmpty ? "" : " · excluded phones " + excluded.sorted().map(String.init).joined(separator:", ")
        for slot in excluded {
            ensembleTasks[slot]?.cancel(); ensembleTasks.removeValue(forKey: slot)
            ensemblePhones[slot]?.phase = "Excluded"
            ensemblePhones[slot]?.reason = rejectionReasons[slot] ?? "Not eligible at start cutoff"
            if candidates.contains(slot) {
                recorder.receipt("fixed.excluded", attempt: attempt, device: pins[slot], slot: slot,
                    fields:["reason":rejectionReasons[slot] ?? "eligibility-changed", "stop":safelyStopped.contains(slot) ? "stopped" : "not-required"])
            }
        }
        // Only now may the Mac follow the shared start timestamp.
        recorder.receipt("ensemble.subset_selected", attempt:attempt, fields:["requested":String(slots.count), "confirmed":String(participants.count),
            "excludedSlots":excluded.sorted().map(String.init).joined(separator:",")])
        recorder.receipt("ensemble.schedule_confirmed", attempt:attempt, evidence:"scheduled", fields:["scheduledUnixMs":String(start),
            "scheduledMonotonicSeconds":String(startUptime), "participants":String(participants.count)])
        recorder.receipt("fixed.schedule", attempt: attempt, evidence:"scheduled", fields:["successful":String(participants.count),
            "confirmedSlots":participants.sorted().map(String.init).joined(separator:","), "scheduledUnixMs":String(start), "scheduledUptime":String(startUptime)])
        ensembleAnchor = (position, startUptime)
        beatScheduledStart = (position, start, slots.count, participants)
        for slot in participants {
            ensemblePhones[slot]?.phase = "Joining"
            ensemblePhones[slot]?.reason = "Confirmed · scheduled on the shared clock"
        }
        while ProcessInfo.processInfo.systemUptime < startUptime {
            guard current() else { return }
            let lost = participants.filter { slot in
                guard let cue = fixedGoCues[slot] else { return true }
                return !intendedStartingSlots.contains(slot) || fixedPin(slot) != frozenPins[slot] || ensembleAdmissionIssue(slot) != nil ||
                    pins[slot] != clientReadiness[slot]?.deviceId ||
                    preparedSeatClaims[slot] != (ensembleProfile(slot)["seat"] ?? "") ||
                    ensembleProfile(slot)["beatRun"] != run ||
                    beatPreparedRequests[slot] != ensembleSignature(slot, run: run) ||
                    cueAcknowledgements[cue.cueId]?.0.status != "scheduled"
            }
            if !lost.isEmpty {
                hold("countdown-readiness-changed","readiness changed for slots " + lost.sorted().map(String.init).joined(separator:", "),
                     "Canceling scheduled outputs.", affected:lost)
                let reasonPrompt = beatStartPrompt
                await stopBeatTransport()
                if !panicLatched { beatStartPrompt = reasonPrompt }
                return
            }
            beatStartPrompt = "Starting in \(Int(ceil(max(0, startUptime - ProcessInfo.processInfo.systemUptime)))) · \(participants.count) confirmed" + exclusionText + " · spacebar cancels"
            do { try await Task.sleep(nanoseconds: 100_000_000) } catch {
                await stopBeatTransport(); return
            }
        }
        guard current() else { return }
        for slot in participants { ensemblePhones[slot]?.phase = "Playing" }
        beatStartPrompt = "Press spacebar to pause"
        beatPreparedPosition = nil
        beatTransportStatus = "Flock started · \(participants.count) of \(slots.count) confirmed" + exclusionText
        recorder.receipt("ensemble.start_time_reached", attempt:attempt, fields:["participants":String(participants.count),"physicalOutputOnset":"unavailable"])
        recordSessionDevices(force: true)
    }

    private func commandFailureReason(_ error: Error) -> String {
        if error is FixedRouteSendError { return "route-changed-before-write" }
        if error is CancellationError { return "target-or-session-changed" }
        let value = error as NSError
        guard value.domain == "Rehearsal" else { return "send-error" }
        if value.code == 3 { return "ack-timeout" }
        if value.code == 4 { return "unexpected-ack-status" }
        return BeatCueRejection.category(value.localizedDescription)
    }
    /// A completed score is a normal stop, never an emergency requiring recovery.
    func finishBeatTransport() async {
        PerformanceSessionRecorder.shared.receipt("ensemble.end", attempt:fixedAttempt)
        guard ensembleAnchor != nil, !panicLatched, !isChangingSession else { return }
        beatTransportBusy = true
        defer { beatTransportBusy = false }
        await stopBeatTransport()
        if !panicLatched && !fixedPhoneOutputOutstanding { beatTransportStatus = "Piece complete · ready to replay" }
    }

    // The wire all-stop is addressed to slot zero. Each phone replies with its
    // own slot, so validate both the shared command and the original Go pin.
    private func stopAndConfirmFixedPhones(forceGlobal: Bool = false, automaticSlots: Set<Int>? = nil, priorFailureSlots: Set<Int>? = nil) async -> Bool {
        guard let attempt = fixedAttempt else { return !fixedPhoneOutputOutstanding }
        if collectingFixedStop {
            if forceGlobal {
                // If the collector has not yet reserved its cue, it will start
                // globally. If its directed wave is already in flight, send
                // the very same cue globally so its genuine replies still count.
                emergencyEscalationRequested = true
                if let wave = activeStopForEscalation {
                    activeStopForEscalation = nil
                    for slot in fixedPossibleOutputs.keys { expectedFixedStops[slot] = wave }
                    let recorder = PerformanceSessionRecorder.shared
                    if let broadcaster = try? await broadcasterTask.value, wave.sessionId == showSessionId {
                        do {
                            try await broadcaster.broadcastPanicAllStop(identity:wave) { pass in
                                recorder.receipt("fixed.emergency_expansion", attempt:attempt,
                                    fields:["cue":wave.cueId, "pass":String(pass), "scope":"all-stop"])
                            }
                        } catch {
                            recorder.receipt("fixed.emergency_send_error", attempt:attempt, fields:["cue":wave.cueId])
                        }
                    }
                }
            }
            return !fixedPhoneOutputOutstanding
        }
        let selection = forceGlobal ? nil : (priorFailureSlots ?? automaticSlots)
        let targets = fixedPossibleOutputs.filter { selection?.contains($0.key) ?? true }
        guard !targets.isEmpty || forceGlobal else { return !fixedPhoneOutputOutstanding }
        let onlyPriorOutput = !targets.isEmpty && targets.keys.allSatisfy { priorOutputSlots.contains($0) && fixedGoCues[$0]?.sessionId != showSessionId }
        let directed = (fixedStopWave != nil || priorFailureSlots != nil || onlyPriorOutput) && !forceGlobal
        collectingFixedStop = true
        if automaticSlots != nil { automaticStopRetried.formUnion(targets.keys) }
        emergencyEscalationRequested = false
        defer {
            activeStopForEscalation = nil
            collectingFixedStop = false
            schedulePriorOutputStop()
            scheduleAutomaticStopRetry()
        }
        // Countdown cancellation cannot cancel the Stop sends or the observation window.
        return await Task { @MainActor in
            await performFixedStopWave(attempt:attempt, targets:targets, directed:directed, automatic:automaticSlots != nil, priorFailure:priorFailureSlots != nil)
        }.value
    }

    private func performFixedStopWave(attempt: String, targets: [Int: String], directed requestedDirected: Bool, automatic: Bool, priorFailure: Bool) async -> Bool {
        let recorder = PerformanceSessionRecorder.shared
        do {
            let broadcaster = try await broadcasterTask.value
            let wave = await broadcaster.reserveCueIdentity(slot: 0)
            guard wave.sessionId == showSessionId, fixedAttempt == attempt else { throw CancellationError() }
            // A late reply can settle its current pin while we reserve the new wave.
            let directed = requestedDirected && !emergencyEscalationRequested
            let requested = directed ? targets : fixedPossibleOutputs
            let outstanding = requested.filter { fixedPossibleOutputs[$0.key] == $0.value }
            guard !outstanding.isEmpty || !directed else { return !fixedPhoneOutputOutstanding }
            fixedStopWave = wave
            pendingPriorOutputStops.subtract(outstanding.keys)
            activeStopForEscalation = wave
            for slot in outstanding.keys {
                expectedFixedStops[slot] = wave
                fixedFailedStopSlots.remove(slot)
            }
            let sent = ProcessInfo.processInfo.systemUptime
            let priorSlots = Set(outstanding.keys).intersection(priorOutputSlots)
            let scope = !directed ? "all-stop" : (priorSlots.isEmpty ? "original-go-pins" : "original-output-pins")
            recorder.receipt("fixed.stop_wave", attempt:attempt, fields:["cue":wave.cueId, "targets":String(outstanding.count),
                "targetSlots":outstanding.keys.sorted().map(String.init).joined(separator:","),
                "priorOutputSlots":priorSlots.sorted().map(String.init).joined(separator:","),
                "scope":scope, "trigger":priorFailure ? "prepare-reported-uncleared" : (automatic ? "original-route-hello" : "operator-or-teardown"),
                "timeoutSeconds":"2", "passes":"3", "minimumIntervalMs":"50"])
            try await broadcaster.broadcastPanicAllStop(identity: wave, recoveryTargets: directed ? outstanding : nil, requireCurrentRecoveryRoute: directed && automatic) { pass in
                recorder.receipt("fixed.stop_pass", attempt:attempt, fields:["cue":wave.cueId, "pass":String(pass),
                    "elapsedMs":String((ProcessInfo.processInfo.systemUptime - sent)*1000)])
            }
            let deadline = ProcessInfo.processInfo.systemUptime + 2
            while outstanding.contains(where: { fixedPossibleOutputs[$0.key] == $0.value }) && ProcessInfo.processInfo.systemUptime < deadline {
                try await Task.sleep(nanoseconds: 25_000_000)
            }
        } catch {
            recorder.receipt("fixed.stop_send_error", attempt:attempt, fields:["stillOutstanding":String(fixedPossibleOutputs.count)])
        }
        for (slot, device) in targets where fixedPossibleOutputs[slot] == device {
            recorder.receipt("fixed.stop_unconfirmed", attempt:attempt, device:device, slot:slot, fields:["reason":"no-matching-stopped-ack"])
        }
        if fixedPhoneOutputOutstanding {
            if recoveryHeldSince == nil { recoveryHeldSince = Date() }
            let slots = fixedPossibleOutputs.keys.sorted().map(String.init).joined(separator:", ")
            beatStartPrompt = "Stop unconfirmed · slots " + slots
            beatTransportStatus = "Mac stopped. Restore the listed original phone routes and retry Stop. Mac-only waits for confirmation."
        } else if automatic || priorFailure {
            beatStartPrompt = "Stop confirmed"
            beatTransportStatus = "All original phones confirmed Stop. Press Stop to finish recovery or choose Play Mac only."
        }
        return !fixedPhoneOutputOutstanding
    }

    private func receivePriorOutputFailure(_ ack: ClientCueAck) {
        let alreadyRecovering = fixedStopNeedsRenewal || fixedPhoneOutputOutstanding || beatStartPending || beatScheduledStart != nil
        let reporterSentGo = fixedPossibleOutputs[ack.slot] == ack.deviceId && fixedGoCues[ack.slot]?.sessionId == showSessionId
        let recorder = PerformanceSessionRecorder.shared
        let attempt = (alreadyRecovering ? fixedAttempt : nil) ?? recorder.beginAttempt(mode:"prepare-output-recovery",
            fields:["protocolSession":showSessionId, "source":"prepare-reported-uncleared"])
        fixedAttempt = attempt
        fixedPossibleOutputs[ack.slot] = ack.deviceId
        priorOutputSlots.insert(ack.slot)
        pendingPriorOutputStops.insert(ack.slot)
        expectedFixedStops.removeValue(forKey:ack.slot)
        fixedStopNeedsRenewal = true
        recorder.receipt("fixed.prior_output_unresolved", attempt:attempt, evidence:"device-reported",
            device:ack.deviceId, slot:ack.slot, fields:["source":"prepare-reported-uncleared", "cue":ack.cueId,
                "sequence":String(ack.sequence), "goSentToReporter":String(reporterSentGo), "localWasPlaying":String(localScorePlaying)])
        // A real failed native stop can arrive after the silent Prepare waiter
        // was retired, including while an explicitly chosen local mix is running.
        if localScorePlaying || beatScheduledStart != nil { stopLegacyPlayback?(); localScorePlaying = false }
        phoneMixTask?.cancel()
        fixedFlockPreparationRequested = false
        cancelEnsembleWork()
        beatScheduledStart = nil
        beatPreparedPosition = nil
        beatRunID = nil
        beatStartPrompt = "Stop unconfirmed · slot " + String(ack.slot)
        beatTransportStatus = "The phone could not confirm its previous output stopped. Waiting for a positive Stop on the original route."
        schedulePriorOutputStop()
    }

    private func schedulePriorOutputStop() {
        guard !pendingPriorOutputStops.isEmpty, !collectingFixedStop, !finishingFixedStop, !priorStopCheckQueued,
              let attempt = fixedAttempt else { return }
        priorStopCheckQueued = true
        Task { @MainActor in
            priorStopCheckQueued = false
            guard fixedAttempt == attempt, !collectingFixedStop, !finishingFixedStop else { return }
            let reported = pendingPriorOutputStops.intersection(fixedPossibleOutputs.keys)
            pendingPriorOutputStops.subtract(reported)
            guard !reported.isEmpty else { return }
            // A concurrent possible Go keeps the full first emergency wave. A
            // pre-Go refusal alone needs a Stop only at the reporting origins.
            let global = fixedStopWave == nil && fixedPossibleOutputs.keys.contains { fixedGoCues[$0]?.sessionId == showSessionId }
            _ = await stopAndConfirmFixedPhones(forceGlobal:global, priorFailureSlots:reported)
        }
    }

    private func scheduleAutomaticStopRetry() {
        guard recoveryHeldSince != nil, fixedStopNeedsRenewal, !collectingFixedStop, !finishingFixedStop,
              !isChangingSession, !automaticCheckQueued, let attempt = fixedAttempt,
              !fixedPossibleOutputs.isEmpty else { return }
        automaticCheckQueued = true
        Task { @MainActor in
            automaticCheckQueued = false
            guard fixedAttempt == attempt, !collectingFixedStop, !finishingFixedStop, !isChangingSession,
                  let heldSince = recoveryHeldSince else { return }
            let now = Date()
            // Batch accepted original routes. A later obsolete callback, a moved
            // address or an expired hello cannot reserve an automatic attempt.
            let targets = Set(fixedPossibleOutputs.compactMap { slot, device -> Int? in
                guard !automaticStopRetried.contains(slot), let current = clientReadiness[slot],
                      current.sessionId == showSessionId, current.deviceId == device, current.fixedGoOriginMatches == true,
                      current.receivedAt > heldSince, now.timeIntervalSince(current.receivedAt) < 6,
                      slotRouteIssues[slot] == nil, !conflictingSlots.contains(slot) else { return nil }
                return slot
            })
            guard !targets.isEmpty else { return }
            _ = await stopAndConfirmFixedPhones(automaticSlots:targets)
        }
    }

    func stopBeatTransport() async {
        guard !collectingFixedStop, !finishingFixedStop, !isChangingSession else { return }
        guard hasBeatTransportWork || fixedStopNeedsRenewal else { return }
        if fixedStopNeedsRenewal && !fixedPhoneOutputOutstanding && localScorePlaying { return }
        finishingFixedStop = true
        defer { finishingFixedStop = false; schedulePriorOutputStop() }
        let previouslyStopped = fixedStopNeedsRenewal && fixedStopWave != nil
        let stoppingGeneration = stopGeneration
        let hadOutstanding = fixedPhoneOutputOutstanding
        PerformanceSessionRecorder.shared.receipt("ensemble.stop_requested", attempt:fixedAttempt)
        beatScheduledStart = nil
        beatRunID = nil
        beatPreparedPosition = nil
        fixedFlockPreparationRequested = false
        fixedStopNeedsRenewal = true
        cancelEnsembleWork()
        if hadOutstanding {
            guard await stopAndConfirmFixedPhones() else { return }
        }
        guard stoppingGeneration == stopGeneration, !panicLatched else { return }
        await restartSession(roster: benchRoster, fixedWaveCompleted: hadOutstanding || previouslyStopped)
        if !panicLatched && !fixedPhoneOutputOutstanding {
            beatTransportStatus = "Stopped · press Prepare Phones before replay or choose Play Mac only."
        }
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
        guard !isArmed, (1...DeviceAssignmentRegistry.capacity).contains(slot), ["left", "stereo", "right", "off", "default"].contains(route) else { return }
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
    @Published var durableLogError = ""
    private var lastDeviceDiagnostic: [String: String] = [:]
    @Published var discoveredPhones: [String: DiscoveredPhone] = [:]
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
        return (1...DeviceAssignmentRegistry.capacity).map { slot in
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
            if (!experimentalPhoneModesEnabled || fixedPhoneOutputOutstanding || panicLatched || isChangingSession || liveTapOwnsOutputs) && isArmed { isArmed = false }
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

    @Published private(set) var singerRosterResendStatus = ""
    @Published private(set) var singerRosterResendInProgress = false

    var canResendSingerRoster: Bool {
        isBroadcasting && !isArmed && !isChangingSession && !beatStartPending &&
        !fixedPhoneOutputOutstanding && !singerRosterResendInProgress
    }

    func resendSingerRoster() async {
        guard canResendSingerRoster else { return }
        singerRosterResendInProgress = true
        defer { singerRosterResendInProgress = false }
        do {
            let broadcaster = try await broadcasterTask.value
            guard isBroadcasting, !isArmed, !isChangingSession, !beatStartPending, !fixedPhoneOutputOutstanding else { return }
            singerRosterResendStatus = await broadcaster.resendSingerRoster()
        } catch {
            singerRosterResendStatus = "Could not send names. Check the performance network."
        }
    }

    public func applyPerformanceNetwork() async {
        guard !fixedPhoneOutputOutstanding, !beatStartPending, !isArmed, !isChangingSession else { return }
        guard await stopForTermination(endingApplication: false) else { return }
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
        guard !liveTapOwnsOutputs, isArmed && !panicLatched else {
            lastLog = "⚠️ SAFE mode: arm before \(action)"
            return false
        }
        return true
    }

    private func ensureCueAuthorized(_ action: String, allowWhenDisarmed: Bool) -> Bool {
        if !liveTapOwnsOutputs && isArmed && !panicLatched {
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
        PerformanceSessionRecorder.shared.record("manual.slots_request",fields:["slotCount":String(realSlots.count),"armed":String(isArmed)])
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
        PerformanceSessionRecorder.shared.record("manual.audio_request",device:clientReadiness[device.listeningSlot]?.deviceId,slot:device.listeningSlot,fields:["armed":String(isArmed)])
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
        PerformanceSessionRecorder.shared.record("manual.all_tones_request",fields:["armed":String(isArmed)])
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
        guard !fixedPhoneOutputOutstanding, !beatStartPending, !isBenchSession, !isChangingSession, !isArmed, ensembleAnchor == nil,
              beatScheduledStart == nil, !beatTransportBusy, !device.udid.isEmpty else {
            lastLog = "Stop playback and disarm before replacing a phone route."
            return
        }
        Task {
            let broadcaster = try await broadcasterTask.value
            guard !isChangingSession else { return }
            isChangingSession = true
            defer { isChangingSession = false }
            let generation = stopGeneration
            guard await stopForTermination(endingApplication: false) else { return }
            guard generation == stopGeneration else { return }
            await broadcaster.transferAssignment(to: device.udid, slot: slot)
            clientReadiness.removeAll()
            slotSyncCalibrations.removeAll()
            await startNetwork()
        }
    }

    func physicalPhoneStatus(_ phone: DiscoveredPhone) -> String {
        guard Date().timeIntervalSince(phone.receivedAt) < 6 else { return "Heartbeat stale / offline" }
        guard phone.status.hasPrefix("Assigned") else { return phone.status }
        return ensembleAdmissionIssue(phone.slot) ?? ensemblePhones[phone.slot]?.reason ?? phone.status
    }

    func replacePhoneRoute(deviceID: String, slot: Int) {
        assignSlot(device: ChoirDevice(id: -1, udid: deviceID), slot: slot)
    }

    /// Update device info when a /hello is received from a client
    @MainActor
    func deviceDiscovered(slot: Int, ip: String, deviceId: String?) {
        guard slot > 0 && slot <= devices.count else { return }
        guard (1...DeviceAssignmentRegistry.capacity).contains(slot) else {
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
        guard !fixedPhoneOutputOutstanding, networkingAllowed else { return }
        guard !isBroadcasting else { return }
        isBroadcasting = true
        fixedStopNeedsRenewal = false
        fixedAttempt = nil
        fixedStopWave = nil
        fixedGoCues.removeAll()
        fixedGoAdmissionPins.removeAll()
        priorOutputSlots.removeAll()
        pendingPriorOutputStops.removeAll()
        expectedFixedStops.removeAll()
        automaticStopRetried.removeAll()
        recoveryHeldSince = nil
        lastAcceptedHellos.removeAll(); lastAcceptedCalibrations.removeAll(); fixedClaimCutoff.removeAll()
        slotRouteRevisions.removeAll(); slotRouteIssues.removeAll(); singerDeviceReports.removeAll()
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
            let callbackFence = broadcaster.callbackFence
            if transportCallbackFence !== callbackFence { transportCallbackFence = callbackFence; acceptedTransportEpoch = nil }
            await broadcaster.registerEndpointInvalidation { [weak self] slot, revision, session, issue in
                let stamp = callbackFence.current
                Task { @MainActor in
                    guard let self, self.acceptTransportCallback(stamp, from:callbackFence), self.showSessionId == session,
                          revision > self.slotRouteRevisions[slot] ?? 0 else { return }
                    self.invalidateSlotProof(slot)
                    self.slotRouteRevisions[slot] = revision
                    self.slotRouteIssues[slot] = issue
                    PerformanceSessionRecorder.shared.record("device.route_invalidated", slot:slot, fields:["reason":issue, "routeRevision":String(revision)])
                }
            }
            await broadcaster.registerTransportInvalidationHandler { [weak self] in
                let stamp = callbackFence.current
                Task { @MainActor in
                    guard let self, self.acceptTransportCallback(stamp, from: callbackFence) else { return }
                    self.lastLog = "Discovery recovering; phone admission and clocks invalidated. Fresh preparation required."
                }
            }
            await broadcaster.registerDiscoveryHandler { [weak self] phone in
                let stamp = callbackFence.current
                Task { @MainActor in
                    guard let self, self.acceptTransportCallback(stamp, from: callbackFence) else { return }
                    let old = self.discoveredPhones[phone.id]
                    self.discoveredPhones[phone.id] = phone
                    if old?.status != phone.status || old?.slot != phone.slot {
                        await self.diagnostics.record(.slotAssignmentAdjusted, slot: phone.slot, ipAddress: phone.ip,
                            message: "Device \(phone.id): \(phone.status)")
                    }
                }
            }
            await broadcaster.registerHelloHandler { [weak self] slot, ip, udid in
                let stamp = callbackFence.current
                Task { @MainActor in
                    guard let self, self.acceptTransportCallback(stamp, from: callbackFence) else { return }
                    self.deviceDiscovered(slot: slot, ip: ip, deviceId: udid)
                }
            }
            await broadcaster.registerAckHandler { [weak self] ack in
                let stamp = callbackFence.current
                Task { @MainActor in
                    guard let self, self.acceptTransportCallback(stamp, from: callbackFence) else { return }
                    self.receiveCueAck(ack)
                }
            }
            await broadcaster.registerReadinessHandler { [weak self] readiness in
                let stamp = callbackFence.current
                Task { @MainActor in
                    guard let self, self.acceptTransportCallback(stamp, from: callbackFence) else { return }
                    self.receiveReadiness(readiness)
                }
            }
            await broadcaster.registerOutputStatusHandler { [weak self] status in
                let stamp = callbackFence.current
                Task { @MainActor in
                    guard let self, self.acceptTransportCallback(stamp, from: callbackFence), status.sessionId == self.showSessionId,
                          !self.conflictingSlots.contains(status.slot),
                          self.clientReadiness[status.slot]?.deviceId == status.deviceId else { return }
                    if let previous = self.phoneOutputStatus[status.slot], previous.sequence >= status.sequence { return }
                    let previous = self.phoneOutputStatus[status.slot]
                    if previous?.torchStatus != status.torchStatus || previous?.audioActive != status.audioActive || previous?.stopped != status.stopped {
                        PerformanceSessionRecorder.shared.record("device.output_state_changed", evidence:"device-reported API acceptance; not physical onset",device:status.deviceId,slot:status.slot,
                            fields:["torchStatus":status.torchStatus,"audioActive":String(status.audioActive),"stopped":String(status.stopped),"sequence":String(status.sequence)])
                    }
                    self.phoneOutputStatus[status.slot] = status
                }
            }
            await broadcaster.registerTapHandler { [weak self] in
                let stamp = callbackFence.current
                Task { @MainActor in
                    guard let self, self.acceptTransportCallback(stamp, from: callbackFence) else { return }
                    self.tapReceived()
                }
            }
            await broadcaster.registerSyncReplyHandler { [weak self] reply, ip, receivedAtMs, filteredOffset in
                let stamp = callbackFence.current
                Task { @MainActor in
                    guard let self, self.acceptTransportCallback(stamp, from: callbackFence) else { return }
                    self.handleSyncReply(reply, ip: ip, receivedAtMs: receivedAtMs, filteredOffset: filteredOffset)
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
            do { try await broadcaster.start() }
            catch {
                // Keep discovery timers alive after a transient initial send or
                // absent-route failure. Recovery cannot authorize performance.
                latestNetworkFailure = String(reflecting: error)
            }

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
        let closingSession = showSessionId
        Task { [weak self] in
            guard let self else { return }
            let broadcaster = try? await self.broadcasterTask.value
            await broadcaster?.stopClockProbes(expectedSession: closingSession)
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
        guard slotRouteRevisions[reply.slot] ?? 0 == reply.routeRevision, slotRouteIssues[reply.slot] == nil,
              let device = reply.deviceId, clientReadiness[reply.slot]?.deviceId == device else { return }
        if let cutoff = fixedClaimCutoff[reply.slot], Double(reply.conductorSentAtMs) < cutoff.timeIntervalSince1970 * 1000 { return }
        let conductorReceivedAtMs = receivedAtMs
        let t1 = Double(reply.conductorSentAtMs)
        let t2 = Double(reply.clientReceivedAtMs)
        let t3 = Double(reply.clientSentAtMs)
        let t4 = conductorReceivedAtMs

        let measuredRTT = (t4 - t1) - (t3 - t2)
        if measuredRTT.isFinite {
            PerformanceSessionRecorder.shared.record("clock.sample", device:clientReadiness[reply.slot]?.deviceId, slot:reply.slot,
                fields:["rttMs":String(measuredRTT),"filteredOffsetMs":filteredOffset.map { String($0) } ?? "unavailable", "uncertaintyMs":"unavailable", "calibrationEligible":String(filteredOffset != nil && EnsembleRecoveryPolicy.clockUsable(age:0,rtt:measuredRTT))])
        }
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

        lastAcceptedCalibrations[reply.slot] = Date(timeIntervalSince1970:receivedAtMs / 1000)
        slotSyncCalibrations[reply.slot] = SlotSyncCalibration(
            slot: reply.slot,
            offsetMs: offsetMs,
            rttMs: rttMs,
            updatedAt: Date(timeIntervalSince1970: receivedAtMs / 1000)
        )
        refreshSyncMetrics()
        refreshPreparationStatus()

    }

    private func recordSessionDevices(force: Bool = false) {
        let now = ProcessInfo.processInfo.systemUptime
        let online = Set(ensembleOnlineSlots)
        for (slot, readiness) in clientReadiness {
            let device = readiness.deviceId
            let profile = ensembleProfile(slot)
            let phase = ensemblePhones[slot]?.phase ?? "Unknown"
            let fresh = online.contains(slot)
            let signature = "\(fresh)|\(phase)|\(slot)|\(beatSeat(for:slot))|\(profile["beatStarted"] ?? "")"
            if force || sessionDeviceStates[device] != signature {
                let kind = !fresh ? "device.disconnected" : sessionDeviceStates[device]?.hasPrefix("false|") == true ? "device.reconnected" : "device.state"
                PerformanceSessionRecorder.shared.record(kind, device:device, slot:slot, fields:["online":String(fresh),"phase":phase,"selected":String(beatSelectedSlots.contains(slot)),"protocolSession":showSessionId])
                sessionDeviceStates[device] = signature
            }
            guard force || now - (sessionDeviceSampleTime[device] ?? 0) >= 5 else { continue }
            sessionDeviceSampleTime[device] = now
            var fields: [String:String] = [:]
            for key in ["platform","appVersion","appBuild","buildNumber","version","build","beatAudio","resilience","lightRouting","clockReady","beatStarted"] {
                fields["metadata." + key] = profile[key] ?? "unavailable: not reported"
            }
            let native = profile["metadataSource"] == "native-platform-1"
            fields["metadata.model"] = native ? profile["detectedModel"] ?? "unavailable" : "unavailable: no native model metadata"
            fields["metadata.osVersion"] = native ? profile["osVersion"] ?? "unavailable" : "unavailable: not reported"
            fields["metadata.provenance"] = native ? "device-reported/native-platform-1; not independently verified" : "legacy model is user-entered; free text omitted"
            fields["metadata.appVersionBuild"] = readiness.appVersionBuild.isEmpty ? "unavailable: not reported" : readiness.appVersionBuild
            fields["metadata.capability"] = readiness.capability
            fields["heartbeatAgeSeconds"] = String(Date().timeIntervalSince(readiness.receivedAt))
            if let seat = PremiereRosterStore.snapshot().namedByID[beatSeat(for: slot)] {
                fields["assignment.row"] = String(seat.row); fields["assignment.column"] = String(seat.column)
                fields["assignment.part"] = seat.part
            }
            if let clock = slotSyncCalibrations[slot] {
                fields["clockAgeSeconds"] = String(Date().timeIntervalSince(clock.updatedAt))
                fields["clockOffsetMs"] = String(clock.offsetMs)
                fields["clockRTTMs"] = String(clock.rttMs)
            } else { fields["clockAgeSeconds"] = "unavailable: no calibration" }
            fields["clockUncertaintyMs"] = "unavailable: not reported"
            PerformanceSessionRecorder.shared.record("device.telemetry", evidence:"device-reported + controller-observed freshness", device:device,slot:slot,fields:fields)
            if let output = phoneOutputStatus[slot] {
                PerformanceSessionRecorder.shared.record("device.output_report", evidence:"device-reported API acceptance; not physical onset",device:device,slot:slot,
                    fields:["torchStatus":output.torchStatus,"torchLevel":String(output.torchLevel),"audioActive":String(output.audioActive),"stopped":String(output.stopped),"ageSeconds":String(Date().timeIntervalSince(output.receivedAt)),"sequence":String(output.sequence)])
            }
        }
        // Bound observer bookkeeping independently of the writer's pseudonym map.
        if sessionDeviceStates.count > 512 { sessionDeviceStates.removeAll(); sessionDeviceSampleTime.removeAll() }
    }

    private func refreshMetricsSnapshot() {
        recordSessionDevices()
        if let slot = diagnosticSlot, phoneOutputStatus[slot]?.isFresh(at: Date()) != true {
            diagnosticMessage = "TEST stopped · phone feedback disconnected or stale"
            panicAllStop()
        }
        refreshPreparationStatus()
        refreshSingerDeviceReports()
        for phone in discoveredPhones.values {
            let fresh = Date().timeIntervalSince(phone.receivedAt) < 6
            let phase = ensemblePhones[phone.slot]
            let summary = !fresh ? "Heartbeat stale / offline" : phone.status + " · " + (ensembleAdmissionIssue(phone.slot) ?? phase?.reason ?? "Waiting for preparation")
            if lastDeviceDiagnostic[phone.id] != summary {
                lastDeviceDiagnostic[phone.id] = summary
                Task { [diagnostics] in
                    await diagnostics.record(.deviceStateChanged, slot: phone.slot, message: "Device \(phone.id): \(summary)")
                }
            }
        }
        Task.detached { [weak self] in
            guard let self else { return }
            let diagnosticsSnapshot = await self.diagnostics.snapshot()
            let persistenceError = await self.diagnostics.persistenceError
            let broadcaster = try? await self.broadcasterTask.value
            let routeMetrics: CueSendMetricsSnapshot?
            if let broadcaster {
                routeMetrics = await broadcaster.metricsSnapshot()
            } else {
                routeMetrics = nil
            }

            await MainActor.run {
                self.durableLogError = persistenceError ?? ""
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
        experimentalPhoneModesEnabled && !beatStartPending && !fixedPhoneOutputOutstanding && !liveTapOwnsOutputs && diagnosticSlot == nil && !diagnosticBusy && isBroadcasting && !isChangingSession && !panicLatched && rehearsalShow?.canPerform == true &&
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
        stopLiveTap?()
        stopLegacyPlayback?()
        stopKeyboardMIDI?()
        PerformanceSessionRecorder.shared.receipt("transport.emergency_stop", attempt:fixedAttempt)
        fixedFlockPreparationRequested = false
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
        if fixedPhoneOutputOutstanding {
            fixedStopNeedsRenewal = true
            Task { @MainActor in _ = await stopAndConfirmFixedPhones(forceGlobal:true) }
            return
        }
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

    /// Explicit Prepare authorizes a new safe session after STOP, not playback.
    func ensureLiveTapPreparationSession(request: UUID) async -> Bool {
        guard !isArmed, !isChangingSession else { return false }
        // A previous phone/local STOP can be latched even without a global Mac
        // panic. One explicit Prepare creates one fresh authority; the bounded
        // discovery wait never repeatedly resets that session.
        await restartSession(roster: benchRoster, preparationRequest: request)
        return isBroadcasting && !fixedPhoneOutputOutstanding && !panicLatched && !isChangingSession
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

    private func restartSession(roster: BenchRoster?, preparationRequest: UUID? = nil, fixedWaveCompleted: Bool = false) async {
        guard !isChangingSession else { return }
        let stoppingGeneration = stopGeneration
        isChangingSession = true
        defer { isChangingSession = false }
        // Stop the old session before changing the roster. No missing phones are fabricated.
        var alreadyStopped = fixedWaveCompleted
        if fixedPhoneOutputOutstanding {
            beatScheduledStart = nil
            fixedFlockPreparationRequested = false
            cancelEnsembleWork()
            guard await stopAndConfirmFixedPhones() else { return }
            alreadyStopped = true
        }
        guard await stopForTermination(latchEmergency: false, preparationRequest: preparationRequest,
                                     fixedWaveCompleted: alreadyStopped, endingApplication: false) else { return }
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

    @discardableResult
    public func stopForTermination(latchEmergency: Bool = true, preparationRequest: UUID? = nil, fixedWaveCompleted: Bool = false, endingApplication: Bool = true) async -> Bool {
        if endingApplication && (collectingFixedStop || finishingFixedStop || isChangingSession) {
            lastLog = "Quit held · wait for the current Stop or session change, then quit again."
            return false
        }
        if endingApplication { isChangingSession = true }
        defer { if endingApplication { isChangingSession = false } }
        if let request = preparationRequest { stopLiveTapForPreparationSession?(request) } else { stopLiveTap?() }
        stopLegacyPlayback?()
        stopKeyboardMIDI?()
        PerformanceSessionRecorder.shared.record(endingApplication ? "controller.termination_requested" : "controller.network_session_end")
        fixedFlockPreparationRequested = false
        beatScheduledStart = nil
        beatRunID = nil
        beatPreparedPosition = nil
        cancelEnsembleWork()
        ensembleTimer?.invalidate(); ensembleTimer = nil
        diagnosticSlot = nil
        diagnosticDeviceId = nil
        stageLightEvent = nil
        stageLightStart = nil
        primerAudioEngine.stopAll()
        isArmed = false
        cancelPerformanceWork()
        if fixedPhoneOutputOutstanding {
            fixedStopNeedsRenewal = true
            guard await stopAndConfirmFixedPhones() else {
                lastLog = "Quit held · reconnect missing phones and press Stop again."
                PerformanceSessionRecorder.shared.receipt("fixed.shutdown_held", attempt:fixedAttempt,
                    fields:["unconfirmed":String(fixedPossibleOutputs.count)])
                PerformanceSessionRecorder.shared.flush()
                return false
            }
        } else if networkingAllowed, !fixedWaveCompleted, !(fixedStopNeedsRenewal && fixedStopWave != nil), let broadcaster = try? await broadcasterTask.value {
            try? await broadcaster.broadcastPanicAllStop()
        }
        if networkingAllowed, let broadcaster = try? await broadcasterTask.value {
            guard !fixedPhoneOutputOutstanding, await broadcaster.retireFixedPreparation(), !fixedPhoneOutputOutstanding else {
                lastLog = "Session held · confirm the phone's previous output stopped on its original route."
                PerformanceSessionRecorder.shared.receipt("fixed.shutdown_held", attempt:fixedAttempt,
                    fields:["reason":"prior-output-unconfirmed", "unconfirmed":String(fixedPossibleOutputs.count)])
                PerformanceSessionRecorder.shared.flush()
                return false
            }
        }
        panicLatched = panicLatched || latchEmergency
        shutdown()
        if endingApplication { _ = await PerformanceSessionRecorder.shared.closeAndFlush() }
        else { PerformanceSessionRecorder.shared.flush() }
        return true
    }

    private func receiveCueAck(_ ack: ClientCueAck) {
        guard ack.sessionId == showSessionId, ack.terminal else {
            PerformanceSessionRecorder.shared.record("device.ack_ignored",evidence:"device-reported",device:ack.deviceId,slot:ack.slot,fields:["currentSession":String(ack.sessionId == showSessionId),"terminal":String(ack.terminal)])
            return
        }
        if ack.unresolvedPriorOutput { receivePriorOutputFailure(ack) }
        if let wave = expectedFixedStops[ack.slot], ack.cueId == wave.cueId, ack.sessionId == wave.sessionId,
           ack.sequence == wave.sequence, ack.epoch == RehearsalProtocol.epoch,
           ack.protocolVersion == Int(ConcertProtocol.version), let attempt = fixedAttempt,
           fixedPossibleOutputs[ack.slot] == ack.deviceId {
            if ack.status == "stopped" || fixedFailedStopSlots.insert(ack.slot).inserted {
                PerformanceSessionRecorder.shared.receipt("fixed.stop_reply", attempt:attempt, evidence:"device-reported",
                    device:ack.deviceId, slot:ack.slot, fields:["cue":wave.cueId, "status":ack.status])
            }
            if ack.status == "stopped" {
                fixedPossibleOutputs.removeValue(forKey: ack.slot)
                priorOutputSlots.remove(ack.slot)
                pendingPriorOutputStops.remove(ack.slot)
                expectedFixedStops.removeValue(forKey: ack.slot)
                if !collectingFixedStop && !fixedPhoneOutputOutstanding { beatTransportStatus = "Late Stop confirmed · press Stop to finish recovery or choose Play Mac only." }
            }
        }
        let now = Date()
        var fields = ["status":ack.status,"cue":ack.cueId,"protocolSession":ack.sessionId,"successful":String(ack.successful)]
        if let timing = sessionCueTiming[ack.cueId] {
            let uptime = ProcessInfo.processInfo.systemUptime
            fields["ackObservedDelayMs"] = String((uptime-timing.sent)*1000)
            fields["lateRelativeToCommandTimeout"] = String(uptime > timing.deadline)
            fields["action"] = timing.action
        } else { fields["ackObservedDelayMs"] = "unavailable: no retained send correlation" }
        PerformanceSessionRecorder.shared.record("device.ack", evidence:"device-reported", device:ack.deviceId, slot:ack.slot, fields:fields)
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
        guard readiness.sessionId == showSessionId, (1...DeviceAssignmentRegistry.capacity).contains(readiness.slot) else { return }
        let slot = readiness.slot
        let revision = slotRouteRevisions[slot] ?? 0
        guard readiness.routeRevision >= revision,
              clientReadiness[slot].map({ $0.receivedAt <= readiness.receivedAt }) ?? true else { return }
        if readiness.routeRevision > revision {
            invalidateSlotProof(slot)
            slotRouteRevisions[slot] = readiness.routeRevision
        }
        if let known = clientReadiness[slot]?.deviceId, known != readiness.deviceId {
            PerformanceSessionRecorder.shared.record("device.assignment_conflict",device:readiness.deviceId,slot:slot,fields:["reason":"different device already occupies slot"])
            conflictingSlots.insert(slot)
            return
        }
        if slotRouteIssues.removeValue(forKey:slot) != nil || readiness.routeRevision > revision {
            conflictingSlots.remove(slot)
        }
        for other in clientReadiness.values where other.slot != slot && other.deviceId == readiness.deviceId {
            guard readiness.receivedAt.timeIntervalSince(other.receivedAt) < 6 else { continue }
            PerformanceSessionRecorder.shared.record("device.assignment_conflict",device:readiness.deviceId,slot:slot,fields:["reason":"same current device claims multiple slots"])
            conflictingSlots.formUnion([other.slot,slot])
        }
        lastAcceptedHellos[slot] = readiness.receivedAt
        clientReadiness[readiness.slot] = readiness
        if readiness.fixedGoOriginMatches == true, fixedPossibleOutputs[slot] == readiness.deviceId { scheduleAutomaticStopRetry() }
        if let index = devices.firstIndex(where: { $0.listeningSlot == readiness.slot && $0.udid == readiness.deviceId }),
           let data = readiness.singerProfile.data(using: .utf8),
           let profile = try? JSONSerialization.jsonObject(with: data) as? [String: String],
           let seat = PremiereRosterStore().draft.seats.first(where: { $0.id == profile["seat"] }) {
            devices[index].name = seat.name
        }
        refreshPreparationStatus()
    }

    private func refreshSingerDeviceReports() {
        var grouped: [String:[Int]] = [:]
        for slot in ensembleOnlineSlots {
            guard let claim = ensembleProfile(slot)["seat"], !claim.isEmpty else { continue }
            grouped[claim, default:[]].append(slot)
        }
        let reports = grouped.mapValues { slots -> String in
            if slots.count > 1 { return "Fresh claims · phones " + slots.sorted().map(String.init).joined(separator:", ") }
            let slot = slots[0], profile = ensembleProfile(slot)
            return "Phone \(slot) · reported \(profile["platform"] ?? "Unknown") · \(profile["model"] ?? "") · identity claim only"
        }
        if reports != singerDeviceReports { singerDeviceReports = reports }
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
        guard experimentalPhoneModesEnabled, !beatStartPending, !fixedPhoneOutputOutstanding, diagnosticSlot == nil, !diagnosticBusy, isBroadcasting, !isChangingSession, !panicLatched, let rehearsalShow, rehearsalShow.valid,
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
        PerformanceSessionRecorder.shared.beginAttempt(mode:"legacy-section",fields:["eventIndex":String(currentEventIndex),"armed":String(isArmed)])
        defer { PerformanceSessionRecorder.shared.record("legacy.dispatch_attempt_result",fields:["dispatching":String(isCueDispatching),"armed":String(isArmed)]) }
        guard !spatialLightingActive || componentMode == .audioOnly else {
            lastLog = "Spatial lights use the main score transport; legacy section-light GO is disabled."
            return
        }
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
        PerformanceSessionRecorder.shared.record("legacy.scheduled", evidence:"scheduled",fields:["event":String(event.id),"scheduledUnixMs":String(startAtMs),"leadMs":String(eventTriggerLeadTimeMs)])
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
