import SwiftUI

struct PremiereStageView: View {
    @EnvironmentObject var state: ConsoleState
    @ObservedObject var participation: ParticipationRegistry
    @StateObject private var roster = PremiereRosterStore()
    @State private var editing = false
    @State private var compactSeat: String?
    @State private var hoveredSeat: String?
    @State private var selectedSeat = "r1c1"
    @State private var previewStart: Date?
    @State private var previewEvent: EventRecipe?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Clare’s premiere arrangement").font(.title2.bold())
                Spacer()
                Button("Full calibration & roster") { editing = true }
                    .disabled(state.isArmed)
                Button(previewStart == nil ? "Offline preview" : "End preview") {
                    if previewStart != nil { previewStart = nil; previewEvent = nil }
                    else if state.eventRecipes.indices.contains(state.currentEventIndex) {
                        previewEvent = state.eventRecipes[state.currentEventIndex]
                        previewStart = Date()
                    }
                }.disabled(state.isArmed || roster.approved == nil)
                    .help("Offline animation requires reviewed, approved seat assignments; never transmits cues.")
            }
            Text(previewStart == nil
                 ? "INTENDED LIGHT · phone reports shown separately · not physical confirmation"
                 : "OFFLINE PREVIEW · no cues transmitted · not phone output")
                .font(.caption.bold()).foregroundStyle(.orange)
            if roster.approved == nil {
                Text("DRAFT · Review names and assign phones explicitly. No seat-to-phone mapping is active.")
                    .font(.caption).foregroundStyle(.yellow)
            }
            HStack {
                Text("Wall / Windows of Church")
                Spacer()
                Text("Director")
                Spacer()
                Text("Church Hallway")
            }.font(.caption.bold())
            GeometryReader { geometry in
            let cellWidth = max(40, (geometry.size.width - 102) / 15)
            TimelineView(.animation(minimumInterval: 0.1, paused: editing || (previewStart == nil && state.stageLightStart == nil && state.phoneOutputStatus.isEmpty))) { timeline in
                let seats = (roster.approved ?? roster.draft).seats
                let validApproval = roster.approved?.issues(endpoints: state.rehearsalEndpoints, requireAssignments: true).isEmpty == true
                VStack(spacing: 8) {
                    ForEach(1...4, id: \.self) { row in
                        HStack(spacing: 4) {
                            Text("Row \(row)").font(.caption2).frame(width: 38)
                            ForEach(1...15, id: \.self) { column in
                                if let seat = seats.first(where: { $0.row == row && $0.column == column }) {
                                    seatView(seat, at: timeline.date, validApproval: validApproval).frame(width: cellWidth)
                                } else { Color.clear.frame(width: cellWidth, height: 104) }
                            }
                        }
                    }
                }
            }
            }.frame(height: 440)
            Text("Seat position ≠ phone identity ≠ light route ≠ audio lane. Reserves stay inactive until deliberately reassigned.")
                .font(.caption).foregroundStyle(.secondary)
            ParticipationLegend()
            if !participation.message.isEmpty { Text(participation.message).font(.caption).foregroundStyle(.orange) }
        }
        .padding(18)
        .background(.black.opacity(0.25), in: RoundedRectangle(cornerRadius: 16))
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
                                Picker("Part", selection: $seat.part) {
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

    private func seatView(_ seat: PremiereSeat, at now: Date, validApproval: Bool) -> some View {
        let event = previewStart == nil ? state.stageLightEvent : previewEvent
        let start = previewStart ?? state.stageLightStart
        let slot = validApproval ? seat.endpoint : nil
        let part = slot.flatMap { slot in
            (previewStart != nil || state.stageLightTargetSlots.contains(slot))
                ? event?.lighting?.slotParts[slot] : nil
        }
        let elapsed = start.map { now.timeIntervalSince($0) * 1000 } ?? -1
        let level = part.map { StageLightLevel.value($0.keyframes, elapsedMs: elapsed) } ?? 0
        let intensity = previewStart == nil ? state.stageLightIntensity : 1
        let reserve = state.rehearsalEndpoints.first(where: { $0.slot == slot })?.role == "reserve"
        let registration = participation.record(for: seat.id)
        let liveOutput = slot.flatMap { state.phoneOutputStatus[$0] }
        let audioReported = previewStart == nil &&
            liveOutput?.isFresh(at: now) == true &&
            liveOutput?.audioActive == true && liveOutput?.stopped == false
        return VStack(spacing: 3) {
            HStack(spacing: 3) {
                if registration.status != .unrecorded { ParticipationBadge(status: registration.status, size: 17) }
                Text(seat.name.isEmpty ? seat.id : seat.name).font(.caption.bold()).lineLimit(2)
                    .foregroundStyle(partColor(seat.part))
                if !registration.setupNote.isEmpty {
                    Image(systemName: "wrench.and.screwdriver.fill").font(.system(size: 10)).foregroundStyle(.orange)
                        .help(registration.setupNote).accessibilityLabel("Setup attention: \(registration.setupNote)")
                }
            }
            Text("Singer part: " + seat.part.replacingOccurrences(of: "_", with: " ")).font(.system(size: 9)).lineLimit(2)
            Text("Smartphone role: " + (state.seatPlaybackConfiguration(seat.id).smartphoneRole ?? seat.part).replacingOccurrences(of: "_", with: " "))
                .font(.system(size: 9)).lineLimit(2)
            Button { selectedSeat = seat.id; compactSeat = seat.id } label: {
                Image(systemName: "slider.horizontal.3").font(.system(size: 10))
            }.buttonStyle(.plain).accessibilityLabel("Configure \(seat.name.isEmpty ? seat.id : seat.name)")
            Text(slot.map { reserve ? "Reserve \($0)" : "Phone \($0)" } ?? "Unassigned")
                .font(.system(size: 9))
            if let slot { Text(state.readinessLabel(for: slot)).font(.system(size: 8)).lineLimit(1) }
            if let slot, previewStart == nil {
                if let report = state.phoneOutputStatus[slot], report.isFresh(at: now) {
                    Text("\(report.audioActive && !report.stopped ? "Audio active · " : "")\(report.torchStatus == "accepted" ? "light \(Int(report.torchLevel * 100))%" : "light \(report.torchStatus)")")
                        .font(.system(size: 8)).foregroundStyle(report.torchStatus == "failed" ? .red : .secondary)
                } else { Text("Feedback missing / stale").font(.system(size: 8)).foregroundStyle(.orange) }
            }
        }
        .frame(maxWidth: .infinity).frame(height: 104)
        .background(Color.yellow.opacity(reserve ? 0.03 : 0.04 + level * intensity * 0.8), in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(audioReported ? Color.cyan : (seat.reviewed ? Color.gray : Color.orange), lineWidth: audioReported ? 3 : 1))
        .contentShape(Rectangle())
        .onTapGesture { selectedSeat = seat.id; compactSeat = seat.id }
        .onHover { hovering in hoveredSeat = hovering ? seat.id : nil }
        .overlay(RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(hoveredSeat == seat.id ? 0.07 : 0)).allowsHitTesting(false))
        .popover(isPresented: Binding(get: { compactSeat == seat.id }, set: { if !$0 { compactSeat = nil } }), arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(seat.name.isEmpty ? seat.id : seat.name).font(.headline)
                    Spacer()
                    Button("Done") { roster.saveDraft(); participation.save(); compactSeat = nil }
                }
                if let index = roster.draft.seats.firstIndex(where: { $0.id == seat.id }) {
                    TextField("Singer name", text: $roster.draft.seats[index].name)
                    Picker("Voice part", selection: $roster.draft.seats[index].part) {
                        ForEach(["unreviewed", "soprano_shadow", "alto_shadow", "baritone_shadow", "soprano_l1", "soprano_l2", "alto_l1", "alto_l2", "tenor_l", "bass_l"], id: \.self) { Text($0.replacingOccurrences(of: "_", with: " ")).tag($0) }
                    }
                    Picker("Registration", selection: Binding(get: { participation.record(for: seat.id).status }, set: {
                        participation.document.seats[seat.id, default: ParticipationRecord()].status = $0
                        participation.save()
                    })) {
                        ForEach(ParticipationStatus.allCases) { Text($0.label).tag($0) }
                    }
                }
                SeatPlaybackConfigurationView(seatID: seat.id)
                Button("Open full calibration…") {
                    roster.saveDraft(); participation.save(); compactSeat = nil; editing = true
                }
            }.padding(14).frame(width: 430)
                .onAppear { state.isTransportShortcutSuspended = true }
                .onDisappear { roster.saveDraft(); participation.save(); state.isTransportShortcutSuspended = editing }
        }
        .accessibilityAddTraits(.isButton)
        .help("\(seat.id) · \(seat.name) · \(seat.part) · \(registration.status.label)\n\(registration.setupNote)\n\(registration.evidence)\nIntended light only; participation does not establish live readiness.")
    }

    private func partColor(_ part: String) -> Color {
        switch part {
        case "soprano_shadow": return .pink
        case "alto_shadow": return .purple
        case "baritone_shadow": return Color(red: 0.75, green: 0.65, blue: 1)
        case "tenor_l": return .green
        case "bass_l": return .mint
        case "alto_l2": return .orange
        case "alto_l1": return .blue
        case "soprano_l2": return .pink
        default: return .white
        }
    }
}
