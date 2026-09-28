import SwiftUI

struct MusicalPlaybackView: View {
    @EnvironmentObject var state: ConsoleState
    @StateObject private var transport = MusicalPlayback()
    @State private var autoPrepareSignature = ""
    @State private var lastPreparedSignature = ""
    @State private var playRequested = false
    @State private var selectedSection = 1
    @State private var measure = 1
    @State private var widthInQuarters = 96.0
    @State private var viewportStartQuarter: Double?
    private let colors: [Color] = [.purple, .pink, .cyan, .orange, .green, .yellow]

    private var preparationSignature: String {
        let seats = state.beatSelectedSlots.sorted().map { "\($0):\(state.beatSeat(for: $0))" }.joined(separator: ",")
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let configs = (try? encoder.encode(state.seatPlaybackConfigurations))?.base64EncodedString() ?? ""
        return "\(transport.position)|\(seats)|\(state.primerPlaybackEnabled)|\(state.dryPrimerTones)|\(state.electronicsRouteOverrides.sorted { $0.key < $1.key })|\(configs)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Musical playback · V36").font(.title2.bold())
            Text("Mac preview is local · Live GO requires approved phone assets and preparation").font(.headline).foregroundStyle(.cyan)
            if let doc = transport.document {
                DisclosureGroup("Live playback · available ensemble") {
                    ForEach(state.beatSelectableSlots, id: \.self) { slot in
                        HStack {
                            Toggle(state.singerLabel(for:slot),isOn:Binding(get:{state.beatSelectedSlots.contains(slot)},set:{on in
                                state.setBeatIncluded(slot, included: on)
                            }))
                            VStack(alignment: .leading, spacing: 2) {
                                Text(state.ensemblePhones[slot]?.phase ?? "Waiting").font(.caption)
                                if state.ensemblePhones[slot]?.phase == "Needs attention" {
                                    Text(state.ensemblePhones[slot]?.reason ?? "Waiting for discovery")
                                        .font(.caption2).foregroundStyle(.orange)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            .help(state.ensemblePhones[slot]?.reason ?? "Waiting for discovery")
                            Picker("Singer / seat",selection:Binding(get:{state.beatSeat(for:slot)},set:{state.beatSeatOverrides[slot]=$0})) {
                                Text("Select singer").tag("")
                                ForEach(state.beatSeatChoices) { seat in Text(seat.name).tag(seat.id) }
                            }
                        }.disabled(state.beatTransportBusy || transport.followingLiveCue)
                    }
                    HStack {
                        Button(playRequested ? "Preparing…" : "Play phones") {
                            playRequested = true
                            transport.pause()
                            Task { @MainActor in
                                defer { playRequested = false }
                                while state.beatTransportBusy {
                                    try? await Task.sleep(nanoseconds: 100_000_000)
                                }
                                guard !state.panicLatched else { return }
                                if state.beatPreparedPosition != transport.position || lastPreparedSignature != preparationSignature {
                                    await state.prepareBeatTransport(position: transport.position)
                                    lastPreparedSignature = preparationSignature
                                }
                                await state.startBeatTransport(position: transport.position)
                            }
                        }
                        .disabled(playRequested || state.beatSelectedSlots.isEmpty || state.panicLatched || state.isArmed || transport.followingLiveCue)
                        Button("Fresh session") { state.recoverWithFreshSession() }
                            .disabled(state.isChangingSession || transport.followingLiveCue)
                        Button("Stop rehearsal") { transport.pause(); Task { await state.stopBeatTransport() } }
                        Text(state.beatTransportStatus).font(.caption)
                    }
                    Text("Online phones prepare independently · Play starts ready phones · returning phones join a future beat · STOP stays latched.").font(.caption)
                }
                DisclosureGroup("Advanced · legacy section transport") {
                HStack {
                    Button("Prepare selected section") {
                        transport.pause()
                        state.focusOnEvent(id: selectedSection)
                        state.prepareCurrentEvent()
                    }.disabled(!state.hasRehearsalPackage || !state.isBroadcasting || state.panicLatched)
                    Button("GO selected section · phones") {
                        transport.pause()
                        state.focusOnEvent(id: selectedSection)
                        state.triggerCurrentEvent(advanceAfterTrigger: false)
                    }.disabled(!state.isArmed || !state.canArmCurrentSession ||
                               state.preparedEventId != selectedSection || state.isCueDispatching)
                    Text(state.preparationStatus).font(.caption).foregroundStyle(.secondary)
                }
                Text("Live GO uses the approved package and phone clock checks. The playhead follows the scheduled phone cue; Mac preview sound remains separate.")
                    .font(.caption).foregroundStyle(.secondary)
                }
                DisclosureGroup("Electronics routing · Demon Core") {
                    Text("Seating-chart columns 1–5: Left (20 seats) · 6–10: Stereo (20 seats) · 11–15: Right (19 seats). Choose a singer or approve a seat assignment to resolve each phone. Unassigned phones default Off.")
                        .font(.caption).foregroundStyle(.secondary)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 250))], alignment: .leading) {
                        ForEach(1...36, id: \.self) { slot in
                            Picker(state.singerLabel(for: slot), selection: Binding(
                                get: { state.electronicsRouteOverrides[String(slot)] ?? "default" },
                                set: { state.setElectronicsRoute($0, for: slot) })) {
                                Text("Seat group · \(state.electronicsRoute(for: slot))").tag("default")
                                Text("Left only").tag("left")
                                Text("Full stereo").tag("stereo")
                                Text("Right only").tag("right")
                                Text("Off").tag("off")
                            }.disabled(state.isArmed)
                        }
                    }
                    Text("Routes are sent by Prepare at playhead. Changing a route requires preparing again.")
                        .font(.caption).foregroundStyle(.orange)
                }
                PairedOutputMixerView(mixer: transport.audition, state: state) { transport.refreshAudio() }
                HStack {
                    Text("Mac audio & playhead delay")
                    Slider(value: Binding(get: { transport.monitorDelayMs }, set: { transport.setMonitorDelay($0) }), in: 0...2000, step: 1)
                        .frame(maxWidth: 240).accessibilityLabel("Mac monitoring delay in milliseconds")
                    TextField("Milliseconds", value: Binding(get: { transport.monitorDelayMs }, set: { transport.setMonitorDelay($0) }), format: .number)
                        .frame(width: 70).textFieldStyle(.roundedBorder)
                    Text("ms")
                    Button("Reset") { transport.setMonitorDelay(0) }
                }.disabled(transport.playing)
                Text("Positive values delay only Mac audio and playback visuals. Set while stopped; saved for next playback. Phone timing and STOP are unchanged.")
                    .font(.caption).foregroundStyle(.secondary)

                DisclosureGroup("Mac monitoring · individual stems") {
                    MacAuditionMixerView(mixer: transport.audition) { transport.refreshAudio() }
                }
                HStack {
                    Button("⏮ Start") { viewportStartQuarter = nil; transport.stop() }
                        .disabled(transport.followingLiveCue)
                    Button("‹ Beat") { viewportStartQuarter = nil; transport.step(-1) }
                        .disabled(transport.followingLiveCue)
                    Button(transport.followingLiveCue ? "Live cue running" : transport.playing ? "Pause" : "▶ Play preview") {
                        togglePlayback()
                    }.disabled(state.isArmed)
                    Button("Beat ›") { viewportStartQuarter = nil; transport.step(1) }
                        .disabled(transport.followingLiveCue)
                    Button("STOP ALL") { transport.stop(); state.panicAllStop() }.tint(.red)
                    Text(positionLabel(doc)).monospacedDigit().font(.headline)
                    Spacer()
                    Stepper("Measure \(measure)", value: $measure, in: 1...141).frame(width: 160)
                    Button("Locate") {
                        viewportStartQuarter = nil
                        transport.pause()
                        if let beat = doc.beats.first(where: { $0.measure == measure }) { transport.seek(beat.seconds) }
                    }.disabled(transport.followingLiveCue)
                }
                HStack {
                    Picker("Section", selection: $selectedSection) {
                        ForEach(doc.sections) { Text($0.label).tag($0.id) }
                    }.frame(maxWidth: 550)
                    Button("Locate section") {
                        viewportStartQuarter = nil
                        transport.pause()
                        if let section = doc.sections.first(where: { $0.id == selectedSection }) { transport.seek(section.startSeconds) }
                    }.disabled(transport.followingLiveCue)
                    Spacer()
                    Picker("View", selection: $widthInQuarters) {
                        Text("Close · 24 quarters").tag(24.0)
                        Text("Phrase · 48 quarters").tag(48.0)
                        Text("Overview · 96 quarters").tag(96.0)
                        Text("Wide · 128 quarters").tag(128.0)
                        Text("Wide · 256 quarters").tag(256.0)
                    }.frame(width: 250)
                }
                Slider(value: Binding(get: { transport.monitorPosition }, set: { viewportStartQuarter = nil; transport.seek($0) }), in: 0...doc.durationSeconds,
                       onEditingChanged: { editing in if editing { transport.pause() } })
                    .accessibilityLabel("Playback position in seconds")
                    .disabled(transport.followingLiveCue)
                Text("Scroll sideways to browse · click to place playhead · Space to play/pause · ←/→ step a beat · Escape stops all output").font(.caption).foregroundStyle(.secondary)
                timeline(doc).frame(height: 530).clipped()
                    .overlay(PlaybackGestureSurface(locate: { pixel, width in
                        guard !transport.followingLiveCue else { return }
                        guard pixel >= 110, width > 110 else { return }
                        transport.pause()
                        let start = visibleStart(doc)
                        viewportStartQuarter = start
                        transport.seek(doc.seconds(atQuarter: start + (pixel - 110) / (width - 110) * widthInQuarters))
                    }, scroll: { delta, width in
                        guard width > 110 else { return }
                        // Browsing changes only the viewport, never the transport or audio.
                        let proposed = visibleStart(doc) - delta / (width - 110) * widthInQuarters
                        viewportStartQuarter = min(doc.quarter(at: doc.durationSeconds), max(doc.quarter(at: 0) - widthInQuarters * 0.2, proposed))
                    }, toggle: { togglePlayback() }, step: { direction in
                        guard !transport.followingLiveCue else { return }
                        viewportStartQuarter = nil; transport.step(direction)
                    }))
                Text("Grand-staff MIDI reduction: all six choral score parts. Colored noteheads show source parts; horizontal tails show exact durations. Not a newly engraved piano arrangement. Electronics remain a separate audio layer.").font(.caption).foregroundStyle(.secondary)
                Text("Legacy section playback: \(doc.audioStatus). Use Live rehearsal for the new selected-phone transport.").font(.callout).foregroundStyle(.orange)
            } else { Text(transport.error).foregroundStyle(.orange) }
        }
        .padding(18)
        .background(.black.opacity(0.22), in: RoundedRectangle(cornerRadius: 16))
        .onReceive(Timer.publish(every: 0.5, on: .main, in: .common).autoconnect()) { _ in
            guard !playRequested else { return }
            state.serviceAvailableEnsemble(position: transport.position)
        }
        .onReceive(state.$beatScheduledStart) { start in
            if let start { transport.followBeatTransport(position:start.position,startAtUnixMs:start.unixMs) }
            else if transport.followingLiveCue { transport.pause() }
        }
        .onAppear { transport.audition.dryPrimers = state.dryPrimerTones }
        .onChange(of: state.dryPrimerTones) { _, dry in
            transport.audition.dryPrimers = dry
            transport.audition.updateLevels()
        }
        .onChange(of: state.stopGeneration) { _, _ in viewportStartQuarter = nil; transport.stop() }
        .onChange(of: state.isArmed) { _, armed in if armed { transport.pause() } }
        .onReceive(state.$scheduledRehearsalStart) { scheduled in
            guard let scheduled else { return }
            transport.followLiveCue(sectionId: scheduled.eventId, startAtUnixMs: scheduled.unixMs)
        }
        .onDisappear { transport.pause() }
    }

    private func visibleStart(_ doc: MusicalPlaybackDocument) -> Double {
        viewportStartQuarter ?? (doc.quarter(at: transport.monitorPosition) - widthInQuarters * 0.2)
    }

    private func togglePlayback() {
        guard !state.isArmed else { return }
        if transport.playing { transport.pause() }
        else { viewportStartQuarter = nil; transport.play() }
    }

    private func positionLabel(_ doc: MusicalPlaybackDocument) -> String {
        let clock = String(format: "%02d:%05.2f", Int(transport.monitorPosition) / 60, transport.monitorPosition.truncatingRemainder(dividingBy: 60))
        if transport.monitorPosition >= doc.scoreEndSeconds { return "Final decay · \(clock)" }
        guard let beat = doc.beat(at: transport.monitorPosition) else { return "Opening / preroll · \(clock)" }
        return "M\(beat.measure) · beat \(beat.beat) · \(beat.meter)   \(clock)"
    }

    private func timeline(_ doc: MusicalPlaybackDocument) -> some View {
        Canvas { context, size in
            let left = 110.0
            let usable = max(1, size.width - left)
            let startQ = visibleStart(doc)
            func x(_ seconds: Double) -> Double { left + (doc.quarter(at: seconds) - startQ) / widthInQuarters * usable }
            func line(_ x1: Double, _ y1: Double, _ x2: Double, _ y2: Double, _ color: Color, _ width: Double = 1) {
                var path = Path(); path.move(to: CGPoint(x: x1, y: y1)); path.addLine(to: CGPoint(x: x2, y: y2))
                context.stroke(path, with: .color(color), lineWidth: width)
            }
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.black.opacity(0.3)))
            for beat in doc.beats {
                let px = x(beat.seconds)
                if px >= left && px <= size.width {
                    line(px, 22, px, size.height, .white.opacity(beat.beat == 1 ? 0.3 : 0.08))
                    context.draw(Text(beat.beat == 1 ? "M\(beat.measure)" : "\(beat.beat)").font(.system(size: 10)).foregroundColor(.white.opacity(0.8)), at: CGPoint(x: px + 3, y: 10), anchor: .topLeading)
                }
            }
            for (i, lane) in doc.formationLanes.enumerated() {
                let laneColor = colors[doc.lanes.firstIndex(where: { $0.key == lane.key }) ?? 0]
                let y = 30.0 + Double(i) * 39
                context.draw(Text(lane.label).font(.system(size: 12, weight: .semibold)).foregroundColor(laneColor), at: CGPoint(x: 5, y: y + 12), anchor: .leading)
                for span in lane.spans {
                    let a = max(left, x(span.startSeconds)), b = min(size.width, x(span.endSeconds))
                    if b > a {
                        context.fill(Path(CGRect(x: a, y: y, width: max(1, b - a), height: 26)), with: .color(laneColor.opacity(0.15 + span.level * 0.85)))
                    }
                }
                line(left, y + 30, size.width, y + 30, .white.opacity(0.12))
            }
            // Treble bottom E4 = diatonic 30; bass bottom G2 = 18.
            for (staff, bottom, base) in [("treble", 365.0, 30), ("bass", 480.0, 18)] {
                for index in 0..<5 { line(left, bottom - Double(index) * 10, size.width, bottom - Double(index) * 10, .white.opacity(0.4)) }
                context.draw(Text(staff == "treble" ? "𝄞" : "𝄢").font(.system(size: 46)).foregroundColor(.white), at: CGPoint(x: 75, y: bottom - 20))
                for note in doc.notes where note.staff == staff {
                    let start = x(note.startSeconds), end = x(note.endSeconds)
                    guard end >= left && start <= size.width else { continue }
                    let y = bottom - Double(note.diatonic - base) * 5
                    let color = colors[min(5, max(0, (Int(note.part.dropFirst()) ?? 1) - 1))]
                    line(max(left, start), y, min(size.width, end), y, color.opacity(0.55), 3)
                    if start >= left {
                        if note.diatonic < base {
                            for d in stride(from: base - 2, through: note.diatonic, by: -2) { let ly = bottom - Double(d - base) * 5; line(start - 8, ly, start + 8, ly, .white.opacity(0.7)) }
                        } else if note.diatonic > base + 8 {
                            for d in stride(from: base + 10, through: note.diatonic, by: 2) { let ly = bottom - Double(d - base) * 5; line(start - 8, ly, start + 8, ly, .white.opacity(0.7)) }
                        }
                        context.fill(Path(ellipseIn: CGRect(x: start - 4, y: y - 3, width: 8, height: 6)), with: .color(color))
                        let accidental = note.accidental == 0 ? "♮" : note.accidental == -1 ? "♭" : note.accidental == 1 ? "♯" : "\(note.accidental)"
                        context.draw(Text(accidental).font(.system(size: 10)).foregroundColor(color), at: CGPoint(x: start - 10, y: y))
                    }
                }
            }
            let playhead = x(transport.monitorPosition)
            if playhead >= left && playhead <= size.width { line(playhead, 0, playhead, size.height, .white, 2) }
        }
        .accessibilityLabel("Six beat-aligned light piano rolls above a scrolling treble and bass MIDI reduction")
    }
}
