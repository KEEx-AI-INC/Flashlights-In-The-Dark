import SwiftUI

struct PremiereStageView: View {
    @Environment(\.consoleLayout) private var layout
    @EnvironmentObject var state: ConsoleState
    @ObservedObject var participation: ParticipationRegistry
    @Binding var showDirectorWorkspace: Bool
    @Binding var directorTab: Int
    var referenceOnly = false
    @StateObject private var roster = PremiereRosterStore()
    @State private var editing = false
    @State private var showSeatDetails = false
    @State private var compactSeat: String?
    @State private var hoveredSeat: String?
    @State private var selectedSeat = "r1c1"
    @State private var previewStart: Date?
    @State private var previewEvent: EventRecipe?

    private func cardHeight(reserve: Bool) -> CGFloat {
        referenceOnly ? 48 : (showSeatDetails ? 148 + layout.seatExpansion : max(56, (reserve ? layout.reserveHeight : layout.seatHeight) + 12))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if referenceOnly {
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text("Choir’s Seating Chart").font(.headline)
                        Spacer()
                        Text("SEATING REFERENCE").font(.system(size: 10, weight: .bold)).foregroundStyle(.secondary)
                    }
                    Text("Phone links and saved parts · Live Tap readiness is in Phones")
                        .font(.caption).foregroundStyle(.orange).lineLimit(1).minimumScaleFactor(0.8)
                    HStack { Text("Stage left · column 1"); Spacer(); Text("Stage right · column 15") }
                        .font(.system(size: 10, weight: .medium)).foregroundStyle(.secondary)
                }.padding(10).frame(height: 68).background(Color.forestRaised, in: RoundedRectangle(cornerRadius: 12))
            } else {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Choir’s Seating Chart").font(.headline)
                    Text(previewStart == nil
                         ? "INTENDED LIGHT · phone reports shown separately · not physical confirmation"
                         : "OFFLINE PREVIEW · no cues transmitted · not phone output")
                        .font(.caption.bold()).foregroundStyle(.orange)
                    if roster.approved == nil {
                        Text("DRAFT seating · live phone claims and acknowledged routes are shown below; review names and seating separately.")
                            .font(.caption).foregroundStyle(.yellow)
                    }
                    Text("Stage left · column 1")
                        .font(.caption.bold())
                }.frame(maxWidth: .infinity, alignment: .leading)
                DirectorModule(showWorkspace: $showDirectorWorkspace, tab: $directorTab)
                    .frame(width: 440, height: 120)
                VStack(alignment: .trailing, spacing: 6) {
                    Toggle("Show seat details", isOn: $showSeatDetails).toggleStyle(.checkbox)
                    Button("Full calibration & roster") { editing = true }.disabled(state.isArmed)
                    Button(previewStart == nil ? "Offline preview" : "End preview") {
                        if previewStart != nil { previewStart = nil; previewEvent = nil }
                        else if state.eventRecipes.indices.contains(state.currentEventIndex) {
                            previewEvent = state.eventRecipes[state.currentEventIndex]
                            previewStart = Date()
                        }
                    }.disabled(state.isArmed || roster.approved == nil)
                        .help("Offline animation requires reviewed, approved seat assignments; never transmits cues.")
                    Text("Stage right · column 15")
                        .font(.caption.bold())
                }.frame(maxWidth: .infinity, alignment: .trailing)
            }
            .padding(8)
            .background(Color.forestRaised, in: RoundedRectangle(cornerRadius: 12))
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Choir seating controls panel")
            }
            GeometryReader { geometry in
            let cellWidth = max(20, (geometry.size.width - 102) / 15)
            let seats = roster.seatsByPosition
            let validApproval = roster.hasValidApproval(endpoints: state.rehearsalEndpoints)
            TimelineView(.periodic(from: .now, by: 1)) { timeline in
                // Freshness is low-rate; identities and routing are rebuilt on state changes.
                let routesBySeat = Dictionary(grouping: state.ensembleOnlineSlots, by: { state.beatSeat(for: $0) })
                VStack(spacing: 4) {
                    ForEach(1...5, id: \.self) { row in
                        if row == 5 {
                            Text("HOT RESERVES · parked until deliberately reassigned")
                                .font(.caption.bold()).frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.leading, 42).padding(.top, 2)
                        }
                        HStack(spacing: 4) {
                            Text("Row \(row)").font(.caption2).frame(width: 38)
                            ForEach(1...15, id: \.self) { column in
                                if let seat = seats["\(row):\(column)"] {
                                    seatView(seat, routes: routesBySeat[seat.id] ?? [], at: timeline.date, validApproval: validApproval).frame(width: cellWidth)
                                } else { Color.clear.frame(width: cellWidth, height: cardHeight(reserve: row == 5)) }
                            }
                        }
                    }
                }
                .backgroundPreferenceValue(SeatLightBoundsKey.self) { lights in
                    GeometryReader { proxy in
                        SeatLightSurface(lights: lights.map {
                            SeatLightSurface.Light(rect: proxy[$0.bounds], frames: $0.frames, spatialFrames: $0.spatialFrames, start: $0.start, intensity: $0.intensity, reserve: $0.reserve)
                        })
                    }.allowsHitTesting(false)
                }
            }
            }.frame(height: 4 * cardHeight(reserve: false) + cardHeight(reserve: true) + 48)
            if !layout.small && !referenceOnly {
                Text("Seat position ≠ phone identity ≠ light route ≠ audio lane. Reserves stay inactive until deliberately reassigned.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !referenceOnly && !participation.message.isEmpty { Text(participation.message).font(.caption).foregroundStyle(.orange) }
        }
        .padding(6)
        .background(Color.forestPanel, in: RoundedRectangle(cornerRadius: 16))
        .sheet(isPresented: $editing) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Seat configuration").font(.title2)
                Text("Singer and device records stay private. Save roster edits; routing and timing changes require a new Prepare.")
                HStack {
                    Button("Import private JSON…") { roster.importDraft() }
                    Button("Save draft") { roster.saveDraft(); participation.save() }
                    Button("Approve seating assignments") { roster.approve(endpoints: state.rehearsalEndpoints) }
                        .disabled(state.isArmed)
                    Spacer()
                    Button("Done") { roster.saveDraft(); participation.save(); editing = false }
                }
                HStack {
                    ForEach(["L", "C", "R"], id: \.self) { region in
                        VStack {
                            Text(region == "L" ? "Left seats" : region == "C" ? "Center seats" : "Right seats").font(.headline)
                            HStack {
                                ForEach(["master", "electronics", "primers"], id: \.self) { component in
                                    ConsoleFader(title: component.capitalized, value: Binding(
                                        get: { state.phoneGroupLevels[component + "." + region] ?? 1 },
                                        set: { state.setPhoneGroupLevel(component + "." + region, value: $0) }), color: .green)
                                }
                            }
                        }
                    }
                }
                Text("Group levels apply to selected rehearsal phones. Seat levels remain relative to these group controls.").font(.caption)
                Text(roster.message).font(.caption).foregroundStyle(.orange)
                Picker("Seat to review", selection: $selectedSeat) {
                    ForEach(roster.draft.seats) { seat in
                        Text("\(seat.id) · \(seat.name.isEmpty ? "Unnamed" : seat.name)").tag(seat.id)
                    }
                }.frame(width: 450)
                ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                        ForEach($roster.draft.seats) { $seat in
                            if seat.id == selectedSeat {
                                Text("Row \(seat.row) · Column \(seat.column) · stable seat \(seat.id)").font(.headline)
                                TextField("Singer name", text: $seat.name).frame(width: 400)
                                if let report = state.singerDeviceReports[seat.id] {
                                    Text(report).font(.caption).foregroundStyle(.cyan)
                                    Text("Reported details are separate from operator records below. A name claim does not approve a musical route.").font(.caption)
                                }
                                Text("Official choir part: \(seat.choirVoicePart ?? "Not recorded")").font(.headline)
                                Picker("Composition audio part", selection: $seat.part) {
                                    ForEach(["unreviewed", "soprano_shadow", "alto_shadow", "baritone_shadow", "soprano_l1", "soprano_l2", "alto_l1", "alto_l2", "tenor_l", "bass_l"], id: \.self) { Text($0).tag($0) }
                                }.frame(width: 400)
                                Picker("Phone", selection: $seat.endpoint) {
                                    Text("Unassigned").tag(Int?.none)
                                    ForEach(state.rehearsalEndpoints) { endpoint in
                                        Text("\(endpoint.slot) · \(endpoint.role) · \(endpoint.audioLane ?? "reserve")")
                                            .tag(Optional(endpoint.slot))
                                    }
                                }.frame(width: 400)
                                Toggle("Reviewed", isOn: $seat.reviewed)
                                Picker("Phone platform (operator record)", selection: Binding(get: { seat.phonePlatform ?? "Unknown" }, set: { seat.phonePlatform = $0 })) {
                                    ForEach(["Unknown", "iOS", "Android", "Other"], id: \.self) { Text($0).tag($0) }
                                }.frame(width: 400)
                                TextField("Phone model / operator note (optional)", text: Binding(get: { seat.phoneModel ?? "" }, set: { seat.phoneModel = $0 })).frame(width: 400)
                                Divider()
                                Picker("Registration status", selection: Binding(
                                    get: { participation.record(for: seat.id).status },
                                    set: { participation.document.seats[seat.id, default: ParticipationRecord()].status = $0 }
                                )) {
                                    ForEach(ParticipationStatus.allCases) { Text($0.label).tag($0) }
                                }.frame(width: 400)
                                TextField("Setup attention", text: Binding(
                                    get: { participation.record(for: seat.id).setupNote },
                                    set: { participation.document.seats[seat.id, default: ParticipationRecord()].setupNote = $0 }
                                )).frame(width: 650)
                                TextField("Status evidence / witness note", text: Binding(
                                    get: { participation.record(for: seat.id).evidence },
                                    set: { participation.document.seats[seat.id, default: ParticipationRecord()].evidence = $0 }
                                )).frame(width: 650)
                                Text("These symbols record participation, not live readiness. They never authorize cues.").font(.caption)
                                SeatPlaybackConfigurationView(seatID: seat.id)
                                if let slot = seat.endpoint {
                                    Text("Device status: \(state.readinessLabel(for: slot))").font(.caption)
                                }
                            }
                        }
                }
                }
                Spacer()
            }.padding(24).frame(width: max(760, (NSScreen.main?.visibleFrame.width ?? 1000) - 80), height: max(650, (NSScreen.main?.visibleFrame.height ?? 800) - 100))
            .onAppear { state.isTransportShortcutSuspended = true }
            .onDisappear { state.isTransportShortcutSuspended = false }
        }
        .onChange(of: state.isArmed) { _, armed in
            if armed { previewStart = nil; previewEvent = nil }
        }
        .onChange(of: state.panicLatched) { _, stopped in
            if stopped { previewStart = nil; previewEvent = nil }
        }
    }

    @ViewBuilder private func seatRouteControls(_ routes: [Int]) -> some View {
        ForEach(routes, id: \.self) { route in
            let identity = state.acknowledgedDeviceIdentity(for: route) ?? "unknown"
            VStack(alignment: .leading) {
                Text("Route \(route) · Device \(identity)").font(.caption).textSelection(.enabled)
                Toggle("Include in playback", isOn: Binding(
                    get: { state.beatSelectedSlots.contains(route) },
                    set: { state.setBeatIncluded(route, included: $0) }))
                Picker("Singer / seat", selection: Binding(
                    get: { state.beatSeat(for: route) },
                    set: { state.beatSeatOverrides[route] = $0 })) {
                    Text("Select singer").tag("")
                    ForEach(state.beatSeatChoices) { Text($0.name).tag($0.id) }
                }
            }.disabled(state.beatScheduledStart != nil || state.beatTransportBusy)
        }
    }

    private func seatView(_ seat: PremiereSeat, routes: [Int], at now: Date, validApproval: Bool) -> some View {
        let event = referenceOnly ? nil : (previewStart == nil ? state.stageLightEvent : previewEvent)
        let start = referenceOnly ? nil : (previewStart ?? state.stageLightStart)
        let slot = routes.count == 1 ? routes.first : nil
        let status = referenceOnly ? (routes.count > 1 ? "Conflict" : slot == nil ? "Unconnected" : "Linked") : (routes.count > 1 ? "Conflict" : slot.map { state.panicLatched ? "Stopped" : (state.ensemblePhones[$0]?.phase ?? "Preparing") } ?? "Unconnected")
        let detail = referenceOnly ? (routes.count > 1 ? "Multiple phone links claim this seat. This is not Live Tap readiness." : "Seating link only. Check Phones for Live Tap readiness.") : (routes.count > 1 ? "Multiple phones claim this seat. Open each phone’s seat configuration to resolve." : slot.map { state.ensemblePhones[$0]?.reason ?? "Awaiting preparation" } ?? "No online acknowledged device claims this seat.")
        let previewSlot = validApproval ? seat.endpoint : nil
        let part = (previewStart != nil ? previewSlot : slot).flatMap { slot in
            (previewStart != nil || state.stageLightTargetSlots.contains(slot))
                ? event?.lighting?.slotParts[slot] : nil
        }
        let intensity = previewStart == nil ? state.stageLightIntensity : 1
        let reserve = seat.row == 5
        let registration = participation.record(for: seat.id)
        let liveOutput = slot.flatMap { state.phoneOutputStatus[$0] }
        let audioReported = !referenceOnly && previewStart == nil &&
            liveOutput?.isFresh(at: now) == true &&
            liveOutput?.audioActive == true && liveOutput?.stopped == false
        let roleKey = state.seatPlaybackConfiguration(seat.id).smartphoneRole ?? seat.part
        let role = roleKey.replacingOccurrences(of: "_", with: " ")
        let brightParticipant = registration.status == .confirmed || registration.status == .proven
        let colorRole = SmartphoneLanePalette.seatingColorRole(for: roleKey) != nil ? roleKey : seat.part
        let tones = SmartphoneLanePalette.seatingTones(for: colorRole)
        let roleColor = brightParticipant ? tones.bright : tones.bright.opacity(0.62)
        let borderColor = brightParticipant ? tones.bright : tones.dim
        // No phone is a neutral participation state, not an error or a judgment.
        let statusColor: Color = referenceOnly ? (routes.count > 1 ? .orange : Color(white: slot == nil ? 0.45 : 0.75))
            : status == "Unconnected" ? Color(white: 0.45)
            : ["Ready", "Playing"].contains(status) && routes.count == 1 ? .green
            : ["Preparing", "Joining"].contains(status) ? .orange : .red
        let participationHelp = brightParticipant
            ? "Confirmed light-show participation. Brightness does not indicate live phone readiness."
            : "Light-show participation is not confirmed. The quieter color does not reflect the singer’s musical role or contribution."
        let familyHelp = roleKey.hasSuffix("_shadow")
            ? " Outline shows voice family only. Light assignment follows seat position when spatial routing is active." : ""
        let card = VStack(spacing: 2) {
            HStack(spacing: 4) {
                Circle().fill(statusColor.gradient).frame(width: 16, height: 16)
                    .overlay(Circle().stroke(statusColor.opacity(0.6), lineWidth: 1))
                    .accessibilityLabel(status).help(detail)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 2) {
                        Text(seat.name.isEmpty ? seat.id : seat.name).font(.caption.bold()).lineLimit(1)
                            .foregroundStyle(roleColor)
                        if !registration.setupNote.isEmpty {
                            Image(systemName: "wrench.and.screwdriver.fill").font(.system(size: 8)).foregroundStyle(.orange)
                                .help(registration.setupNote).accessibilityLabel("Setup attention: \(registration.setupNote)")
                        }
                    }
                    Text("Choir: " + (seat.choirVoicePart ?? "Not recorded"))
                        .font(.system(size: 9, weight: .semibold)).lineLimit(1)
                        .foregroundStyle(.primary)
                        .accessibilityLabel("Official choir part: " + (seat.choirVoicePart ?? "Not recorded"))
                    Text("Flashlights: " + role)
                        .font(.system(size: 9)).lineLimit(1).foregroundStyle(roleColor)
                        .accessibilityLabel("Flashlights composition part: " + roleKey)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.padding(.top, 12)
            if !referenceOnly && state.spatialLightingActive {
                Text(state.spatialLane(for: seat)?.label ?? "Lights off · unassigned/reserve")
                    .font(.system(size: 9)).foregroundStyle(.white)
            }
            if showSeatDetails {
            Button { selectedSeat = seat.id; compactSeat = seat.id } label: {
                Image(systemName: "slider.horizontal.3").font(.system(size: 10))
            }.buttonStyle(.plain).accessibilityLabel("Configure \(seat.name.isEmpty ? seat.id : seat.name)")
            }
            if !layout.small || showSeatDetails {
            HStack(spacing: 3) {
            Text(slot.map { reserve ? "Reserve \($0)" : "Phone \($0)" } ?? "—")
                .font(.system(size: 9))
            Text(status == "Unconnected" ? "No phone linked" : status).font(.system(size: 10, weight: .bold))
                .foregroundStyle(statusColor)
                .help(detail)
            }
            }
            if showSeatDetails { Text(detail).font(.system(size: 8)).lineLimit(2).help(detail) }
            if let slot, previewStart == nil, showSeatDetails {
                if let report = state.phoneOutputStatus[slot], report.isFresh(at: now) {
                    Text("\(report.audioActive && !report.stopped ? "Audio active · " : "")\(report.torchStatus == "accepted" ? "light \(Int(report.torchLevel * 100))%" : "light \(report.torchStatus)")")
                        .font(.system(size: 8)).foregroundStyle(report.torchStatus == "failed" ? .red : .secondary)
                } else { Text("Feedback missing / stale").font(.system(size: 8)).foregroundStyle(.orange) }
            }
        }
        return AnyView(card)
        .padding(.horizontal, 5)
        .frame(maxWidth: .infinity).frame(height: cardHeight(reserve: reserve))
        .anchorPreference(key: SeatLightBoundsKey.self, value: .bounds) {
            referenceOnly ? [] : [SeatLightBounds(bounds: $0, frames: state.spatialLightingActive ? [] : part?.keyframes ?? [], spatialFrames: state.spatialLightFrames(for: seat, slot: slot), start: state.spatialLightingActive ? state.spatialLightStart : start, intensity: state.spatialLightingActive ? 1 : intensity, reserve: reserve)]
        }
        .background(roleColor.opacity(brightParticipant ? 0.10 : 0.025), in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(borderColor, lineWidth: audioReported ? 3 : brightParticipant ? 1.8 : 1.5))
        .help(participationHelp + familyHelp)
        .overlay(alignment: .topLeading) {
            ParticipationBadge(status: registration.status, size: ParticipationBadge.seatSize, registeredGlow: true)
                .padding(4)
        }
        .overlay(alignment: .topTrailing) {
            let lane = state.spatialLane(for: seat)
            let explicit = state.seatPlaybackConfiguration(seat.id).spatialLaneOverride
            Text(lane.map { "L\($0.number)" } ?? "L—")
                .font(.system(size: 7, weight: .bold, design: .rounded)).fixedSize()
                .foregroundStyle(Color.consoleSilver)
                .frame(width: ParticipationBadge.seatSize, height: ParticipationBadge.seatSize)
                .overlay(RoundedRectangle(cornerRadius: 2).stroke(explicit == nil ? Color.clear : Color.consoleSilver, lineWidth: 0.7))
                .accessibilityLabel("Spatial light lane " + (lane.map { "L\($0.number)" } ?? "unassigned") + (explicit == nil ? ", automatic" : ", explicit preference"))
                .help(state.stageOrientation == .unconfirmed ? "Orientation unconfirmed · no spatial lane active"
                    : reserve ? "Reserve parked · no spatial output" : lane.map { "Spatial L\($0.number) · " + (explicit == nil ? "automatic seat mapping" : "explicit assignment") } ?? "No spatial lane assigned")
                .padding(4)
        }
        .contentShape(Rectangle())
        .onTapGesture { guard !referenceOnly else { return }; selectedSeat = seat.id; compactSeat = seat.id }
        .onHover { hovering in hoveredSeat = hovering ? seat.id : nil }
        .overlay(RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(hoveredSeat == seat.id ? 0.07 : 0)).allowsHitTesting(false))
        .disabled(referenceOnly)
        .popover(isPresented: Binding(get: { !referenceOnly && compactSeat == seat.id }, set: { if !$0 { compactSeat = nil } }), arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(seat.name.isEmpty ? seat.id : seat.name).font(.headline)
                    Spacer()
                    Button("Done") { roster.saveDraft(); participation.save(); compactSeat = nil }
                }
                if let index = roster.draft.seats.firstIndex(where: { $0.id == seat.id }) {
                    TextField("Singer name", text: $roster.draft.seats[index].name)
                    Text("Official choir part: \(roster.draft.seats[index].choirVoicePart ?? "Not recorded")")
                        .font(.subheadline)
                    Text("The audio role below is separate from the official choir part and spatial light lane.")
                        .font(.caption).foregroundStyle(.secondary)
                    Picker("Composition audio part", selection: $roster.draft.seats[index].part) {
                        ForEach(["unreviewed", "soprano_shadow", "alto_shadow", "baritone_shadow", "soprano_l1", "soprano_l2", "alto_l1", "alto_l2", "tenor_l", "bass_l"], id: \.self) { Text($0.replacingOccurrences(of: "_", with: " ")).tag($0) }
                    }
                    Picker("Registration", selection: Binding(get: { participation.record(for: seat.id).status }, set: {
                        participation.document.seats[seat.id, default: ParticipationRecord()].status = $0
                        participation.save()
                    })) {
                        ForEach(ParticipationStatus.allCases) { Text($0.label).tag($0) }
                    }
                }
                Text(status).font(.headline)
                Text(detail).font(.caption).textSelection(.enabled)
                seatRouteControls(routes)
                SeatPlaybackConfigurationView(seatID: seat.id)
                Button("Open full calibration…") {
                    roster.saveDraft(); participation.save(); compactSeat = nil; editing = true
                }
            }.padding(14).frame(width: 430)
                .onAppear { state.isTransportShortcutSuspended = true }
                .onDisappear { roster.saveDraft(); participation.save(); state.isTransportShortcutSuspended = editing }
        }
        .accessibilityAddTraits(referenceOnly ? .isStaticText : .isButton)
        .help("\(seat.id) · \(seat.name) · \(role) · \(status)\n\(detail)\n\(registration.setupNote)\nIntended light only; phone reports are not physical confirmation.")
    }


}

/// Layout anchors keep the shared light layer aligned with the actual cards.
private struct SeatLightBounds {
    let bounds: Anchor<CGRect>
    let frames: [EventLightKeyframe]
    let spatialFrames: [[Double]]
    let start: Date?
    let intensity: Double
    let reserve: Bool
}
private struct SeatLightBoundsKey: PreferenceKey {
    static var defaultValue: [SeatLightBounds] { [] }
    static func reduce(value: inout [SeatLightBounds], nextValue: () -> [SeatLightBounds]) { value += nextValue() }
}
private struct SeatLightSurface: View {
    struct Light {
        let rect: CGRect
        let frames: [EventLightKeyframe]
        let spatialFrames: [[Double]]
        let start: Date?
        let intensity: Double
        let reserve: Bool
    }
    let lights: [Light]
    @State private var visible = true
    @State private var anchorDate = Date()
    @State private var anchorUptime = ProcessInfo.processInfo.systemUptime
    var body: some View {
        let animated = lights.contains { !$0.reserve && $0.start != nil && (!$0.frames.isEmpty || !$0.spatialFrames.isEmpty) }
        TimelineView(.animation(minimumInterval: 1.0 / 60, paused: !visible || !animated)) { _ in
            Canvas { context, _ in
                let now = anchorDate.addingTimeInterval(ProcessInfo.processInfo.systemUptime - anchorUptime)
                for light in lights {
                    let elapsed = light.start.map { now.timeIntervalSince($0) * 1000 } ?? -1
                    let level = light.spatialFrames.isEmpty ? StageLightLevel.value(light.frames, elapsedMs: elapsed) : SpatialLightPlan.level(frames: light.spatialFrames, at: elapsed / 1000)
                    context.fill(Path(roundedRect: light.rect, cornerRadius: 6), with: .color(.yellow.opacity(light.reserve ? 0.03 : 0.04 + level * light.intensity * 0.8)))
                }
            }
        }
        .onAppear { anchorDate = Date(); anchorUptime = ProcessInfo.processInfo.systemUptime }
        .onScrollVisibilityChange(threshold: 0.01) { visible = $0 }
    }
}

/// Both console locations open the same Director workspace and share its selected tab.
struct DirectorModule: View {
    var accent: Color = .consoleSilver
    @Binding var showWorkspace: Bool
    @Binding var tab: Int
    var playbackPrompt: String? = nil
    var playbackDetail: String? = nil
    var playbackDisabled = false
    var togglePlayback: () -> Void = {}

    var body: some View {
        VStack(spacing: 6) {
            Label("DIRECTOR", systemImage: "person.crop.rectangle.fill").font(.headline).foregroundStyle(accent)
            if let playbackPrompt {
                Button(action: togglePlayback) {
                    Text(playbackPrompt)
                        .font(.system(size: 36, weight: .bold))
                        .multilineTextAlignment(.center)
                        .minimumScaleFactor(0.6)
                        .frame(maxWidth: .infinity, minHeight: 58)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(accent)
                .disabled(playbackDisabled)
                .help("Click here or press spacebar to toggle musical playback.")
            } else {
                Text("Score · rehearsal · performance").font(.caption).foregroundStyle(.secondary)
            }
            if let playbackDetail {
                Text(playbackDetail).font(.caption).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center).lineLimit(3)
                    .help(playbackDetail)
            }
            HStack(spacing: 8) {
                ForEach(Array(["Rehearsal", "MusicXML", "Settings"].enumerated()), id: \.offset) { index, title in
                    Button(title) { tab = index; showWorkspace = true }.controlSize(.small)
                }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.forestRaised, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(accent.opacity(0.8), lineWidth: 1.5))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Director control module")
    }
}
