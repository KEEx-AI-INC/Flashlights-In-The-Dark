import SwiftUI

struct ConsoleMeter: View {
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
                    LinearGradient(stops: [.init(color: .green, location: 0), .init(color: .green, location: 0.69), .init(color: .yellow, location: 0.7), .init(color: .yellow, location: 0.89), .init(color: .red, location: 0.9), .init(color: .red, location: 1)], startPoint: .bottom, endPoint: .top)
                        .mask(alignment: .bottom) { Rectangle().frame(height: peak == nil ? 0 : geometry.size.height * fill) }
                    if peak != nil && held > 0 {
                        Rectangle().fill(.white).frame(height: 1).offset(y: -geometry.size.height * held)
                    }
                }
            }.frame(width: 7, height: 110)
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
        ConsoleFader(title: "Master", value: $value, showMeters: true, peaks: display.peaks, heldPeaks: display.heldPeaks, clips: display.clips, resetClip: reset)
    }
}

struct ConsoleFader: View {
    let title: String
    @Binding var value: Double
    var available = true
    var color: Color = .cyan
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
    var body: some View {
        VStack(spacing: 7) {
            Capsule().fill(available ? color : .gray).frame(height: 3)
            Text(title).font(.system(size: 10, weight: .bold)).lineLimit(2).frame(height: 28)
            if let regions, let toggleRegion {
                HStack(spacing: 2) {
                    ForEach(["L", "C", "R"], id: \.self) { region in
                        Button(region) { toggleRegion(region) }.buttonStyle(.plain)
                            .font(.system(size: 9, weight: .bold))
                            .frame(maxWidth: .infinity).padding(.vertical, 4)
                            .background(regions(region) ? color.opacity(0.35) : .gray.opacity(0.15), in: RoundedRectangle(cornerRadius: 3))
                            .accessibilityLabel("\(title) \(region) \(regions(region) ? "enabled" : "muted")")
                    }
                }.disabled(!available)
            } else { Color.clear.frame(height: 20) }
            HStack(spacing: 2) {
                if showMeters { ConsoleMeter(side: "L", peak: peaks?.first, heldPeak: heldPeaks[0], clipped: clips[0], reset: resetClip) }
                Slider(value: $value, in: 0...1).frame(width: 120).rotationEffect(.degrees(-90))
                    .frame(width: 24, height: 124).disabled(!available).accessibilityLabel(title)
                if showMeters { ConsoleMeter(side: "R", peak: peaks.flatMap { $0.count > 1 ? $0[1] : $0.first }, heldPeak: heldPeaks[1], clipped: clips[1], reset: resetClip) }
            }
            HStack(spacing: 3) {
                if let toggleMute, let toggleSolo {
                    Button(action: toggleMute) { Text("MUTE").frame(maxWidth: .infinity, minHeight: 28).contentShape(Rectangle()) }.foregroundStyle(muted ? .black : .primary)
                        .background(muted ? Color.orange : .gray.opacity(0.15), in: RoundedRectangle(cornerRadius: 4))
                        .overlay(RoundedRectangle(cornerRadius: 4).stroke(muted ? Color.orange : .white.opacity(0.55), lineWidth: 1))
                        .accessibilityLabel("\(title) mute \(muted ? "on" : "off")")
                    Button(action: toggleSolo) { Text("SOLO").frame(maxWidth: .infinity, minHeight: 28).contentShape(Rectangle()) }.foregroundStyle(soloed ? .black : .primary)
                        .background(soloed ? Color.yellow : .gray.opacity(0.15), in: RoundedRectangle(cornerRadius: 4))
                        .overlay(RoundedRectangle(cornerRadius: 4).stroke(soloed ? Color.yellow : .white.opacity(0.55), lineWidth: 1))
                        .accessibilityLabel("\(title) solo \(soloed ? "on" : "off")")
                } else { Text(showMeters && peaks == nil ? "N/A" : " ").foregroundStyle(.secondary) }
            }.font(.system(size: 10, weight: .bold)).lineLimit(1).minimumScaleFactor(0.8).buttonStyle(.plain).frame(height: 32)
            Text(available ? "\(Int(value * 100))%" : "Not ready").font(.system(size: 10).monospacedDigit())
        }.padding(5).frame(minWidth: 0, maxWidth: .infinity)
            .background(color.opacity(available ? 0.08 : 0.02), in: RoundedRectangle(cornerRadius: 6))
    }
}

struct PairedOutputMixerView: View {
    @ObservedObject var mixer: MacAuditionMixer
    @ObservedObject var state: ConsoleState
    let changed: () -> Void
    private let channels = [("Cantamus", "cantamus"), ("Demon Core", "electronics"), ("Primers", "primers"), ("Metronome", "metronome"), ("Liquid Strings", "strings"), ("Reference", "reference")]
    private func local(_ id: String) -> Binding<Double> {
        switch id {
        case "cantamus": return Binding(get: { mixer.cantamusLevel }, set: { mixer.cantamusLevel = $0; mixer.updateLevels() })
        case "metronome": return Binding(get: { mixer.metronomeEnabled ? mixer.metronomeLevel : 0 }, set: { mixer.metronomeEnabled = $0 > 0; mixer.metronomeLevel = $0; mixer.updateLevels() })
        default:
            let key = id == "electronics" ? "concrete" : id
            return Binding(get: { mixer.channelLevels[key] ?? (id == "reference" ? 0 : 1) }, set: {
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
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 10) {
                Text("Mac monitoring").font(.headline)
                Toggle("MacBook speakers", isOn: $mixer.enabled).disabled(!mixer.ready)
                HStack(spacing: 3) {
                    MacMasterStrip(display: mixer.meterDisplay, value: $mixer.volume, reset: { mixer.resetClip() })
                    ForEach(channels, id: \.1) { label, id in
                        ConsoleFader(title: label, value: local(id), available: id != "electronics" || mixer.hasConcreteStem,
                            muted: mixer.mutedComponents.contains(id), soloed: mixer.soloedComponents.contains(id),
                            toggleMute: { mixer.toggleMute(id) }, toggleSolo: { mixer.toggleSolo(id) })
                    }
                }
            }.frame(minWidth: 0, maxWidth: .infinity).padding(10).background(.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 12))
            VStack(alignment: .leading, spacing: 10) {
                Text("Phone output").font(.headline)
                Text("\(state.beatSelectedSlots.count) selected phones · L/C/R = seating regions").font(.caption)
                HStack(spacing: 3) {
                    ConsoleFader(title: "Master", value: phone("master"), color: .green, showMeters: true)
                    ForEach(channels, id: \.1) { label, id in
                        ConsoleFader(title: label, value: phone(id), available: true, color: .green,
                            muted: state.phoneMutedComponents.contains(id), soloed: state.phoneSoloedComponents.contains(id),
                            toggleMute: { state.togglePhoneMute(id) }, toggleSolo: { state.togglePhoneSolo(id) },
                            regions: { state.phoneRegionMutes[id + "." + $0] != true },
                            toggleRegion: { state.togglePhoneRegion(id, region: $0) })
                    }
                }
                Text("Phone meters unavailable · no summed-output telemetry").font(.caption2).foregroundStyle(.secondary)
                Text(state.phoneMixStatus).font(.caption).fixedSize(horizontal: false, vertical: true)
                Button("Apply saved mix") { Task { await state.applyPhoneMix() } }.disabled(state.beatSelectedSlots.isEmpty)
            }.frame(minWidth: 0, maxWidth: .infinity).padding(10).background(.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 12))
        }
        .help("Solo buttons add channels together; Mute takes priority. Mac and phone banks are independent. Fader levels are preserved.")
        .task { await mixer.load() }
        .onChange(of: mixer.volume) { _, _ in mixer.updateLevels() }
        .onChange(of: mixer.enabled) { _, _ in mixer.describeSelection(); changed() }
    }
}
