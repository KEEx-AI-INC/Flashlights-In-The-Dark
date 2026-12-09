import SwiftUI

extension Color {
    static let consoleSilver = Color(red: 0.76, green: 0.80, blue: 0.84)
    static let consoleGold = Color(red: 0.88, green: 0.70, blue: 0.32)
}

/// Keep both six-channel banks readable when they share the score sidebar.
enum ConsoleMixerLayout {
    static let minimumBankWidth: CGFloat = 268
    static let bankSpacing: CGFloat = 10
    static let minimumPairWidth = minimumBankWidth * 2 + ConsoleSplitGeometry.handleThickness
}

struct ConsoleMeter: View {
    @Environment(\.consoleLayout) private var layout
    let side: String
    let peak: Double?
    var heldPeak: Double = 0
    let clipped: Bool
    let reset: () -> Void
    private var db: Double { 20 * log10(max(0.001, peak ?? 0)) }
    var body: some View {
        VStack(spacing: 3) {
            Button(action: reset) {
                Circle().fill(peak == nil ? Color.gray.opacity(0.25) : clipped ? .red : .red.opacity(0.15)).frame(width: 8, height: 8)
            }.buttonStyle(.plain).disabled(peak == nil)
                .accessibilityLabel("\(side) clip \(peak == nil ? "unavailable" : clipped ? "latched; click to reset" : "clear")")
                .help("Click to reset latched Mac clipping indicators")
            GeometryReader { geometry in
                let fill = min(1, max(0, (db + 60) / 60))
                let held = min(1, max(0, (20 * log10(max(0.001, heldPeak)) + 60) / 60))
                ZStack(alignment: .bottom) {
                    Rectangle().fill(.gray.opacity(0.15))
                    LinearGradient(stops: [.init(color: .consoleGold, location: 0), .init(color: .consoleGold, location: 0.69), .init(color: .yellow, location: 0.7), .init(color: .yellow, location: 0.89), .init(color: .red, location: 0.9), .init(color: .red, location: 1)], startPoint: .bottom, endPoint: .top)
                        .mask(alignment: .bottom) { Rectangle().frame(height: peak == nil ? 0 : geometry.size.height * fill) }
                    if peak != nil && held > 0 {
                        Rectangle().fill(.white).frame(height: 1).offset(y: -geometry.size.height * held)
                    }
                }
            }.frame(width: layout.compactMixerStrips ? 5 : 7, height: 62 + layout.faderExpansion)
            Text(side).font(.system(size: 8, weight: .bold))
        }.accessibilityElement(children: .contain)
          .help(peak.map { String(format: "\(side) %.1f dBFS sample peak", 20 * log10(max($0, 0.000001))) } ?? "Phone summed-output telemetry unavailable")
    }
}

struct MacMasterStrip: View {
    @ObservedObject var display: AuditionMeterDisplay
    @Binding var value: Double
    let reset: () -> Void
    var body: some View {
        ConsoleFader(title: "Master", value: $value, showMeters: true, peaks: display.peaks, heldPeaks: display.heldPeaks, clips: display.clips, resetClip: reset, fixedFlockHitArea: true)
    }
}

/// Maps only this fader's local coordinate to a unit level; keeps the
/// hit rectangle and track endpoints independent of surrounding controls.
enum FlockFaderPosition {
    static let trackInset: CGFloat = 6

    static func value(at y: CGFloat, height: CGFloat) -> Double? {
        let span = height - 2 * trackInset
        guard y.isFinite, height.isFinite, span > 0 else { return nil }
        return Double(1 - min(1, max(0, (y - trackInset) / span)))
    }

    static func y(for value: Double, height: CGFloat) -> CGFloat {
        trackInset + (1 - CGFloat(min(1, max(0, value)))) * max(0, height - 2 * trackInset)
    }
}

private struct FixedFlockFader: View {
    @Binding var value: Double
    let title: String
    let color: Color

    private func update(at y: CGFloat, height: CGFloat) {
        if let next = FlockFaderPosition.value(at: y, height: height), next != value {
            value = next
        }
    }

    var body: some View {
        GeometryReader { geometry in
            let height = geometry.size.height
            let thumb = FlockFaderPosition.y(for: value, height: height)
            ZStack {
                Capsule().fill(color.opacity(0.22))
                    .frame(width: 4, height: max(0, height - 2 * FlockFaderPosition.trackInset))
                Circle().fill(color)
                    .frame(width: 10, height: 10)
                    .position(x: geometry.size.width / 2, y: thumb)
            }
            .frame(width: geometry.size.width, height: height)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .local)
                    .onChanged { update(at: $0.location.y, height: height) }
                    .onEnded { update(at: $0.location.y, height: height) }
            )
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(title))
        .accessibilityValue(Text("\(Int(value * 100)) percent"))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: value = min(1, value + 0.05)
            case .decrement: value = max(0, value - 0.05)
            @unknown default: break
            }
        }
    }
}

struct ConsoleFader: View {
    @Environment(\.consoleLayout) private var layout
    let title: String
    @Binding var value: Double
    var available = true
    var color: Color = .consoleSilver
    var showMeters = false
    var peaks: [Double]? = nil
    var heldPeaks: [Double] = [0, 0]
    var clips: [Bool] = [false, false]
    var resetClip: () -> Void = {}
    var muted = false
    var soloed = false
    var toggleMute: (() -> Void)? = nil
    var toggleSolo: (() -> Void)? = nil
    var regions: ((String) -> Bool)? = nil
    var toggleRegion: ((String) -> Void)? = nil
    var fixedFlockHitArea = false
    var body: some View {
        VStack(spacing: 2) {
            Capsule().fill(available ? color : .gray).frame(height: 3)
            ViewThatFits(in: .horizontal) {
                Text(title).fixedSize()
                Text(["Cantamus": "Cant.", "Demon Core": "Core", "Metronome": "Metro", "Reference": "Ref.", "Concert Mix": "Mix"][title] ?? title).fixedSize()
            }
            .font(.system(size: layout.compactMixerStrips ? 9 : 10, weight: .bold)).frame(height: 20)
            .help(title).accessibilityLabel(title)
            if let regions, let toggleRegion {
                if layout.compactMixerStrips {
                    Menu {
                        ForEach(["L", "C", "R"], id: \.self) { region in
                            Button { toggleRegion(region) } label: {
                                Label("\(region) \(regions(region) ? "enabled" : "muted")", systemImage: regions(region) ? "checkmark.circle.fill" : "circle")
                            }
                        }
                    } label: { Text("L/C/R").font(.system(size: 9, weight: .bold)).frame(maxWidth: .infinity) }
                    .menuStyle(.borderlessButton).frame(height: 22).disabled(!available)
                    .accessibilityLabel("\(title) seating regions")
                } else {
                HStack(spacing: 2) {
                    ForEach(["L", "C", "R"], id: \.self) { region in
                        Button(region) { toggleRegion(region) }.buttonStyle(.plain)
                            .font(.system(size: 9, weight: .bold))
                            .frame(maxWidth: .infinity).padding(.vertical, 4)
                            .background(regions(region) ? color.opacity(0.35) : .gray.opacity(0.15), in: RoundedRectangle(cornerRadius: 3))
                            .accessibilityLabel("\(title) \(region) \(regions(region) ? "enabled" : "muted")")
                    }
                }.frame(height: 22).disabled(!available)
                }
            } else { Color.clear.frame(height: 22) }
            HStack(spacing: layout.compactMixerStrips ? 1 : 2) {
                if showMeters { ConsoleMeter(side: "L", peak: peaks?.first, heldPeak: heldPeaks[0], clipped: clips[0], reset: resetClip) }
                if fixedFlockHitArea {
                    FixedFlockFader(value: $value, title: title, color: color)
                        .frame(width: layout.compactMixerStrips ? 28 : 30, height: 76 + layout.faderExpansion)
                        .disabled(!available)
                } else {
                Slider(value: $value, in: 0...1).tint(color).frame(width: 72 + layout.faderExpansion).rotationEffect(.degrees(-90))
                    .frame(width: layout.compactMixerStrips ? 18 : 24, height: 76 + layout.faderExpansion).disabled(!available).accessibilityLabel(title)
                }
                if showMeters { ConsoleMeter(side: "R", peak: peaks.flatMap { $0.count > 1 ? $0[1] : $0.first }, heldPeak: heldPeaks[1], clipped: clips[1], reset: resetClip) }
            }
            HStack(spacing: layout.compactMixerStrips ? 0 : 3) {
                if let toggleMute {
                    Button(action: toggleMute) { Text("M").frame(minWidth: layout.compactMixerStrips ? 20 : nil, maxWidth: .infinity, minHeight: 24).contentShape(Rectangle()) }.foregroundStyle(muted ? .black : .primary)
                        .background(muted ? Color.orange : .gray.opacity(0.15), in: RoundedRectangle(cornerRadius: 4))
                        .overlay(RoundedRectangle(cornerRadius: 4).stroke(muted ? Color.orange : .white.opacity(0.55), lineWidth: 1))
                        .help("Mute \(title)")
                        .accessibilityLabel("\(title) mute \(muted ? "on" : "off")")
                }
                if let toggleSolo {
                    Button(action: toggleSolo) { Text("S").frame(minWidth: layout.compactMixerStrips ? 20 : nil, maxWidth: .infinity, minHeight: 24).contentShape(Rectangle()) }.foregroundStyle(soloed ? .black : .primary)
                        .background(soloed ? Color.yellow : .gray.opacity(0.15), in: RoundedRectangle(cornerRadius: 4))
                        .overlay(RoundedRectangle(cornerRadius: 4).stroke(soloed ? Color.yellow : .white.opacity(0.55), lineWidth: 1))
                        .help("Solo \(title)")
                        .accessibilityLabel("\(title) solo \(soloed ? "on" : "off")")
                }
                if toggleMute == nil && toggleSolo == nil {
                    Text(showMeters && peaks == nil ? "N/A" : " ").foregroundStyle(.secondary)
                }
            }.font(.system(size: 10, weight: .bold)).lineLimit(1).minimumScaleFactor(0.8).buttonStyle(.plain).frame(height: 24)
            Text(available ? "\(Int(value * 100))%" : "Not ready").font(.system(size: 10).monospacedDigit())
        }.padding(layout.compactMixerStrips ? 1 : 3).frame(minWidth: 0, maxWidth: .infinity)
            .background(color.opacity(available ? 0.04 : 0.01), in: RoundedRectangle(cornerRadius: 6))
    }
}

struct PairedOutputMixerView<Utilities: View, Director: View>: View {
    @Environment(\.consoleLayout) private var consoleLayout
    @ObservedObject var mixer: MacAuditionMixer
    @ObservedObject var state: ConsoleState
    let referenceClock: PlaybackVisualClock
    var besideScore = false
    var outputSelectionAllowed = true
    let utilities: Utilities
    let director: Director
    let changed: () -> Void
    private let channels = [("Cantamus", "cantamus"), ("Demon Core", "electronics"), ("Primers", "primers"), ("Metronome", "metronome"), ("Reference", "reference")]
    private func local(_ id: String) -> Binding<Double> {
        switch id {
        case "cantamus": return Binding(get: { mixer.cantamusLevel }, set: { mixer.cantamusLevel = $0; mixer.updateLevels() })
        case "metronome": return Binding(get: { mixer.metronomeEnabled ? mixer.metronomeLevel : 0 }, set: { mixer.metronomeEnabled = $0 > 0; mixer.metronomeLevel = $0; mixer.updateLevels() })
        default:
            let key = id == "electronics" ? "concrete" : id
            return Binding(get: { mixer.channelLevels[key] ?? 1 }, set: {
                mixer.channelLevels[key] = $0
                if key == "concrete" { mixer.concreteEnabled = $0 > 0 }
                if key == "strings" { mixer.stringsEnabled = $0 > 0 }
                mixer.updateLevels()
            })
        }
    }
    private func phone(_ id: String) -> Binding<Double> {
        Binding(get: { state.phoneMixLevels[id] ?? (id == "metronome" || id == "reference" || id == "cantamus" || id == "strings" ? 0 : 1) }, set: { state.setPhoneMixLevel(id, value: $0) })
    }
    @State private var showConcertEQ = false

    private func macBank(height: CGFloat) -> some View {
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text("Mac Mixer").font(.headline).foregroundStyle(Color.consoleSilver)
                    Spacer(minLength: 4)
                    Button(mixer.concertEQSettings.enabled ? "EQ On" : "EQ") { showConcertEQ = true }
                        .accessibilityLabel("Concert Mix EQ")
                        .help("Graphic EQ for the Mac stereo Concert Mix only")
                        .disabled(mixer.layered || !mixer.ready)
                        .popover(isPresented: $showConcertEQ, arrowEdge: .bottom) {
                            ConcertOutputEQView(mixer: mixer)
                        }
                }
                HStack(spacing: 4) {
                    Toggle("Mac output", isOn: $mixer.enabled).disabled(!mixer.ready)
                    Spacer(minLength: 2)
                    Menu(mixer.layered ? "Stems" : "Concert Mix") {
                        Button("Concert Mix · stereo only") {
                            mixer.layered = false; mixer.describeSelection(); changed()
                        }
                        Button("Separate stems") {
                            mixer.layered = true; mixer.describeSelection(); changed()
                        }
                    }.disabled(!outputSelectionAllowed)
                    .help("Concert Mix plays the bundled stereo master alone. Phone audio is unchanged.")
                }.frame(height: 20)
                Menu {
                    ForEach(mixer.outputDevices) { device in
                        Button { mixer.selectOutput(device.id) } label: {
                            Label(device.name, systemImage: mixer.selectedOutputUID == device.id ? "checkmark" : "speaker.wave.2")
                        }
                    }
                    Divider()
                    Button("Refresh outputs") { mixer.refreshOutputs() }
                } label: {
                    Text(mixer.outputStatus.isEmpty ? "Select audio output…" : mixer.outputStatus)
                        .font(.caption).lineLimit(2)
                }
                .frame(height: 32)
                .disabled(!outputSelectionAllowed)
                .help(mixer.outputStatus + " · Select the Mac Mixer output while stopped. Does not change system or phone audio.")
                .onAppear { mixer.refreshOutputs() }
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(minimum: 0), spacing: 1), count: 6), spacing: 0) {
                    MacMasterStrip(display: mixer.meterDisplay, value: $mixer.volume, reset: { mixer.resetClip() })
                    ForEach(channels, id: \.1) { label, id in
                        let key = id == "reference" ? "concert" : id
                        ConsoleFader(title: key == "concert" ? "Concert Mix" : label, value: local(key),
                            available: (key == "concert") != mixer.layered && (key != "electronics" || mixer.hasConcreteStem),
                            muted: mixer.mutedComponents.contains(key), soloed: mixer.soloedComponents.contains(key),
                            toggleMute: { mixer.toggleMute(key) }, toggleSolo: key == "concert" ? nil : { mixer.toggleSolo(key) },
                            fixedFlockHitArea: true)
                    }
                }
            }.frame(minWidth: 0, maxWidth: .infinity).padding(4)
                .frame(height: height, alignment: .topLeading)
                .background(Color.forestRaised, in: RoundedRectangle(cornerRadius: 12))
                .accessibilityElement(children: .contain).accessibilityLabel("Mac Mixer panel")
    }
    private func flockBank(height: CGFloat) -> some View {
            VStack(alignment: .leading, spacing: 5) {
                Text("Flock Mixer").font(.headline).foregroundStyle(Color.consoleGold)
                Text("\(state.beatSelectedSlots.count) selected phones · L/C/R = seating regions").font(.caption).frame(height: 20)
                Color.clear.frame(height: 32) // Keep all six strips aligned with the Mac output selector.
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(minimum: 0), spacing: 1), count: 6), spacing: 0) {
                    let fixedHitArea = !state.liveTapOwnsOutputs
                    ConsoleFader(title: "Master", value: phone("master"), color: .consoleGold,
                                 showMeters: !fixedHitArea, fixedFlockHitArea: fixedHitArea)
                    ForEach(channels, id: \.1) { label, id in
                        ConsoleFader(title: label, value: phone(id), available: true, color: .consoleGold,
                            muted: state.phoneMutedComponents.contains(id), soloed: state.phoneSoloedComponents.contains(id),
                            toggleMute: { state.togglePhoneMute(id) }, toggleSolo: { state.togglePhoneSolo(id) },
                            regions: { state.phoneRegionMutes[id + "." + $0] != true },
                            toggleRegion: { state.togglePhoneRegion(id, region: $0) },
                            fixedFlockHitArea: fixedHitArea)
                    }
                }
                Text("Phone meters unavailable · no summed-output telemetry").font(.caption2).foregroundStyle(.secondary)
                Text(state.phoneMixStatus).font(.caption).fixedSize(horizontal: false, vertical: true)
                Button("Apply saved mix") { Task { await state.applyPhoneMix() } }.disabled(state.beatSelectedSlots.isEmpty)
            }.frame(minWidth: 0, maxWidth: .infinity).padding(4)
                .frame(height: height, alignment: .topLeading)
                .background(Color.forestRaised, in: RoundedRectangle(cornerRadius: 12))
                .accessibilityElement(children: .contain).accessibilityLabel("Flock Mixer panel")
    }

    private func bankLayout(height: CGFloat, width: CGFloat) -> ConsoleLayout {
        var result = consoleLayout
        result.faderExpansionOverride = max(-20, height - 325)
        result.compactMixerStrips = width < 310
        return result
    }

    @State private var rowFraction = ConsoleLayoutPreferences.banksFraction
    @State private var rowDragStart: CGFloat?
    @State private var rowCoordinateID = UUID()

    var body: some View {
        GeometryReader { area in
            let handle = ConsoleSplitGeometry.handleThickness
            let available = max(1, area.size.height - handle)
            let bankHeight = ConsoleSplitGeometry.firstLength(total: area.size.height, fraction: rowFraction,
                                                              firstMinimum: 284, secondMinimum: 166)
            let controlsHeight = max(0, available - bankHeight)
            ZStack(alignment: .topLeading) {
                ConsoleSplitPane(axis: .horizontal, key: "referenceMixersWidthFraction",
                                 label: "Reference video and linked mixers divider", defaultFraction: 0.20,
                                 firstMinimum: ReferenceVideoPanel.width,
                                 secondMinimum: ConsoleMixerLayout.minimumBankWidth * 2 + ConsoleMixerLayout.bankSpacing) { columnWidth in
                    VStack(spacing: 0) {
                        ReferenceVideoPanel(clock: referenceClock, height: bankHeight, panelWidth: columnWidth)
                            .frame(height: bankHeight).clipped()
                        Color.clear.frame(height: handle)
                        utilities
                            .padding(12)
                            .frame(width: columnWidth, height: controlsHeight, alignment: .topLeading)
                            .background(Color.forestRaised, in: RoundedRectangle(cornerRadius: 12))
                            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.consoleSilver.opacity(0.25)))
                            .tint(Color.consoleSilver)
                            .accessibilityElement(children: .contain).accessibilityLabel("Performance controls panel")
                            .clipped()
                    }
                } second: { pairWidth in
                    let bankWidth = max(0, (pairWidth - ConsoleMixerLayout.bankSpacing) / 2)
                    VStack(spacing: 0) {
                        HStack(alignment: .top, spacing: ConsoleMixerLayout.bankSpacing) {
                            macBank(height: bankHeight).frame(width: bankWidth)
                            flockBank(height: bankHeight).frame(width: bankWidth)
                        }
                        .environment(\.consoleLayout, bankLayout(height: bankHeight, width: bankWidth))
                        .frame(height: bankHeight).clipped()
                        Color.clear.frame(height: handle)
                        director.padding(4)
                            .frame(width: pairWidth, height: controlsHeight, alignment: .topLeading).clipped()
                    }
                }
                ZStack {
                    Rectangle().fill(Color.gray.opacity(0.55)).frame(height: 1)
                    ConsoleResizeGrip(axis: .vertical)
                }
                .frame(height: handle).frame(maxWidth: .infinity)
                .contentShape(Rectangle())
                .onHover { hovering in
                    if hovering { NSCursor.resizeUpDown.set() } else { NSCursor.arrow.set() }
                }
                .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named(rowCoordinateID))
                    .onChanged { value in
                        if rowDragStart == nil { rowDragStart = bankHeight }
                        rowFraction = ConsoleSplitGeometry.firstLength(total: area.size.height,
                            fraction: ((rowDragStart ?? bankHeight) + value.translation.height) / available,
                            firstMinimum: 284, secondMinimum: 166) / available
                    }
                    .onEnded { _ in rowDragStart = nil })
                .onTapGesture(count: 2) { rowFraction = ConsoleLayoutPreferences.banksFraction; rowDragStart = nil }
                .accessibilityElement()
                .accessibilityLabel("Mixers and performance controls divider")
                .accessibilityValue("Upper row \(Int(bankHeight / available * 100)) percent")
                .accessibilityAdjustableAction { direction in
                    rowFraction = ConsoleSplitGeometry.firstLength(total: area.size.height,
                        fraction: (bankHeight + (direction == .increment ? 24 : -24)) / available,
                        firstMinimum: 284, secondMinimum: 166) / available
                }
                .help("Resize both rows together. The vertical divider controls both columns. Double-click to reset row heights.")
                .offset(y: bankHeight)
            }
            .coordinateSpace(name: rowCoordinateID)
            .onReceive(NotificationCenter.default.publisher(for: ConsoleLayoutPreferences.resetNotification)) { _ in
                rowFraction = ConsoleLayoutPreferences.banksFraction; rowDragStart = nil
            }
        }
        .frame(height: besideScore ? consoleLayout.timelineHeight : max(480, consoleLayout.timelineHeight))
        .onChange(of: mixer.volume) { _, _ in mixer.updateLevels() }
        .onChange(of: mixer.enabled) { _, _ in mixer.describeSelection(); changed() }
    }
}
