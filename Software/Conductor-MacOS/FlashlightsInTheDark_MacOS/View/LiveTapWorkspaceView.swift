import SwiftUI

/// View navigation is independent of output ownership and never changes the
/// playback mode. This workspace does not instantiate the fixed-tempo transport.
struct LiveTapWorkspaceView: View {
    @EnvironmentObject var console: ConsoleState
    @ObservedObject var tap: LocalPracticeState
    @ObservedObject var flock: LiveTapFlockCoordinator
    @StateObject private var participation = ParticipationRegistry()
    @State private var section: LiveTapToolSection = .mix
    @State private var seatingExpanded = false

    private var display: LiveTapConsoleDisplay {
        let actual = tap.actualPlayback
        let playback: String
        if let measure = actual.measure, let beat = actual.quarterInMeasure { playback = "M\(measure) · q\(beat)" }
        else if let q = actual.quarter, q < 0 { playback = "Count \(max(1, Int(floor(q)) + 29)) / 32" }
        else if let q = actual.quarter, q >= 535 { playback = "Final tail" }
        else { playback = "—" }
        var phase: String
        var tone: LiveTapConsoleDisplay.Tone = .positive
        if tap.stopping { phase = "Stopping · waiting for confirmation"; tone = .warning }
        else if tap.preparing { phase = "Preparing silently"; tone = .neutral }
        else {
            switch tap.core.phase {
            case .stopped: phase = "Stopped"; tone = .neutral
            case .armed: phase = "Mac prepared"
            case .beginPending: phase = "Starting count-in"
            case .counting: phase = "Count-in"
            case .scheduled: phase = "Music start scheduled"
            case .running: phase = "Playing · Live Tap"
            case .locatorPending, .relocating: phase = "Measure jump pending"; tone = .warning
            case .tailPending, .tail: phase = "Final tail · no taps needed"
            }
        }
        var notice = tap.core.message
        if !tap.error.isEmpty { notice = tap.error }
        if flock.preparing { phase = "Preparing Mac + phones"; notice = flock.status; tone = .neutral }
        else if tap.core.phase == .stopped && !flock.status.isEmpty { notice = flock.status }
        if tap.core.phase == .stopped && tap.error.hasPrefix("Native players confirmed stopped") { notice = "Playback stopped. Prepare when ready; phone readiness is separate in Phones." }
        if tap.selectedOutput == nil && !flock.preparing { notice = "Mix → Mac audio: choose an available stereo output before preparing." }
        if tap.core.phase == .armed && flock.localRehearsal {
            phase = "Mac-only rehearsal ready"; notice = "Phones are excluded. First deliberate Space starts count 1."
        } else if tap.core.phase == .armed && !flock.preparing {
            let readiness = flock.readiness(at: tap.now)
            if readiness.permitted {
                phase = "Mac + \(readiness.required.count) phones ready"
                notice = flock.status + " Focus Space before tapping; acoustic alignment is not yet verified."
            } else {
                phase = "Waiting for phones · \(readiness.qualified.count) / \(readiness.required.count) ready"; tone = .warning
                notice = "Do not tap yet. " + readiness.blockers.joined(separator: " · ")
            }
        }
        if tap.core.active && !tap.hasTapInputFocus { notice = "Space input is not focused. Playback continues while editing here; click Focus Space to resume tapping."; tone = .warning }
        if tap.core.follower?.hasUnverifiedReentry == true && tap.core.active {
            phase = tap.core.phase == .tail || tap.core.phase == .tailPending ? "Final tail · score uncertain" : "Playing · score estimate uncertain"; tone = .warning
            notice = "The tap-based score estimate is uncertain. Playback position is shown separately; open Details for recovery options."
        }
        if let staged = tap.core.locator?.staged { notice = "NEXT SPACE JUMPS TO MEASURE \(staged.target.measure). Open Locate to cancel the staged target."; tone = .warning }
        if tap.backgrounded { notice += " Controller is not focused. Playback continues; return and click Focus Space to resume tapping."; tone = .warning }
        if tap.diagnosticsIncomplete { notice += " Diagnostic record incomplete; see Details." }
        let playbackDetail = actual.quarter == nil ? "No confirmed playback position" : "Audio-player position · separate from tap estimate"
        return LiveTapConsoleDisplay(phase: phase, playback: playback, playbackDetail: playbackDetail,
                     actualTaps: String(tap.core.registeredTaps), notice: notice, tone: tone,
                     focused: tap.hasTapInputFocus, canPrepare: tap.canPrepare && !flock.preparing, preparing: tap.preparing || flock.preparing,
                     noticeDetail: [notice, "Local Mac engine only: " + tap.core.message, tap.error].filter { !$0.isEmpty }.joined(separator: "\n"))
            .applyingStopState(coreStopped: tap.core.phase == .stopped, stopping: tap.stopping, error: tap.error)
    }

    var body: some View {
        LiveTapWorkspaceFrame(
            header: LiveTapPerformanceHeader(display: display, prepare: { flock.prepare() }, focus: { tap.focusKeys() },
                                             stop: { tap.stop() }, details: { section = .details }),
            choir: ScrollView(.vertical) {
                if section == .mix { LiveTapPracticeView(state: tap, section: .mix) }
                DisclosureGroup("Choir seating reference", isExpanded: $seatingExpanded) {
                    if seatingExpanded {
                        LiveTapSeatingReference(participation: participation)
                            .equatable()
                            .frame(minWidth: 620, maxWidth: .infinity)
                    }
                }.padding(12)
                if !seatingExpanded {
                    Text("Open the seating reference when needed. Live phone readiness is shown in Phones.")
                        .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 12)
                }
            }.background(LiveTapChrome.panel, in: RoundedRectangle(cornerRadius: 12)),
            tools: LiveTapToolbox(section: $section, content: Group {
                if section == .phones { LiveTapFlockPanel(flock: flock, local: tap) }
                else if section == .mix {
                    LiveTapFlockMixerPanel(levels: console.phoneMixLevels,
                        muted: console.phoneMutedComponents, soloed: console.phoneSoloedComponents,
                        canEdit: flock.canEditPhoneMix,
                        setLevel: { console.setPhoneMixLevel($0, value: $1) },
                        toggleMute: { console.togglePhoneMute($0) }, toggleSolo: { console.togglePhoneSolo($0) },
                        rehearsalGain: console.phoneRehearsalGain, boostSupported: console.phoneRehearsalBoostSupported,
                        setRehearsalGain: { console.setPhoneRehearsalGain($0) })
                }
                else { LiveTapPracticeView(state: tap, section: section) }
            }))
        .background(LocalTapBridge(state: tap).frame(width: 1, height: 1).accessibilityHidden(true))
        .preferredColorScheme(.dark)
    }
}


/// The reference has its own roster/console observations and one-second
/// freshness clock. Parent tap-display ticks must not rebuild all75 seat cards.
/// Equality only suppresses ancestor-driven updates; the child still observes
/// its own participation, roster and ConsoleState changes.
private struct LiveTapSeatingReference: View, Equatable {
    let participation: ParticipationRegistry
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.participation === rhs.participation }
    var body: some View {
        PremiereStageView(participation: participation, showDirectorWorkspace: .constant(false), directorTab: .constant(0), referenceOnly: true)
            .environment(\.consoleLayout, ConsoleLayout(size: CGSize(width: 1000, height: 720), seatExpansionOverride: 0))
    }
}
