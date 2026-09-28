import SwiftUI

struct MacAuditionMixerView: View {
    @ObservedObject var mixer: MacAuditionMixer
    let changed: () -> Void

    private func level(_ id: String) -> Binding<Double> {
        Binding(get: { mixer.channelLevels[id] ?? 1 }, set: { mixer.channelLevels[id] = $0 })
    }
    private func vocalEnabled(_ part: String) -> Binding<Bool> {
        Binding(get: { !mixer.mutedVocalParts.contains(part) }, set: { on in
            if on { mixer.mutedVocalParts.remove(part) } else { mixer.mutedVocalParts.insert(part) }
        })
    }
    private func strip(_ title: String, id: String, subtitle: String, on: Binding<Bool>, level: Binding<Double>, available: Bool, color: Color) -> some View {
        AuditionChannelStrip(title: title, subtitle: subtitle, on: on, level: level,
                             available: available && mixer.ready, color: color,
                             signal: { mixer.signalLevel(for: id) })
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Playback mixer").font(.headline)
                Text("LOCAL MAC AUDIO").font(.caption.bold()).foregroundStyle(.cyan)
                Spacer()
                Toggle("MacBook speakers", isOn: $mixer.enabled).toggleStyle(.switch).disabled(!mixer.ready)
                Text("Master")
                Slider(value: $mixer.volume, in: 0...1).frame(width: 110).accessibilityLabel("Master level")
                Text("\(Int(mixer.volume * 100))%").monospacedDigit().frame(width: 42)
            }
            HStack {
                Picker("Source", selection: $mixer.layered) {
                    Text("Full reference · fixed mix").tag(false)
                    Text("Separate stems · partial mix").tag(true)
                }.pickerStyle(.segmented).frame(maxWidth: 530)
                Toggle("Audience-position panning", isOn: $mixer.seatPanning).disabled(!mixer.layered)
                if !mixer.ready { Button("Load audio") { Task { await mixer.load() } } }
            }
            ScrollView(.horizontal) {
                HStack(alignment: .top, spacing: 8) {
                    strip("Reference", id: "reference", subtitle: "Fixed full mix", on: $mixer.referenceEnabled, level: level("reference"), available: !mixer.layered, color: .purple)
                    strip("Liquid Strings", id: "strings", subtitle: "Instrument stem", on: $mixer.stringsEnabled, level: level("strings"), available: mixer.layered, color: .cyan)
                    strip("Demon Core", id: "concrete", subtitle: mixer.hasConcreteStem ? "Electronics stereo" : "Stem unavailable", on: $mixer.concreteEnabled, level: level("concrete"), available: mixer.layered && mixer.hasConcreteStem, color: .orange)
                    strip("Primers", id: "primers", subtitle: "Dry · score stereo", on: $mixer.primersEnabled, level: level("primers"), available: mixer.layered && mixer.hasPrimerStem, color: .mint)
                    strip("Metronome", id: "metronome", subtitle: "Score beats", on: $mixer.metronomeEnabled, level: $mixer.metronomeLevel, available: true, color: .yellow)
                    Divider().frame(height: 230)
                    ForEach(MacAuditionMixer.vocalParts, id: \.self) { part in
                        strip(Self.partLabel(part), id: part, subtitle: part.hasSuffix("_shadow") ? "Shadow Chorus" : "Light Chorus", on: vocalEnabled(part), level: level(part), available: mixer.layered && mixer.vocalsEnabled && (part.hasSuffix("_shadow") ? mixer.shadowEnabled : mixer.lightEnabled), color: part.hasSuffix("_shadow") ? .purple : .green)
                    }
                }.padding(.vertical, 4)
            }
            HStack {
                Text("Choir groups:").font(.caption)
                Toggle("All vocals", isOn: $mixer.vocalsEnabled)
                Toggle("Shadow", isOn: $mixer.shadowEnabled)
                Toggle("Light", isOn: $mixer.lightEnabled)
                Spacer()
                Text("● Signal · ○ Silent / muted · local audio, not phone-light feedback").font(.caption).foregroundStyle(.secondary)
            }.toggleStyle(.checkbox)
            Text("100% is unity gain. Channel and master faders control the mix without hidden channel trims. Full reference contains baked-in vocals, effects and primers; use separate stems for independent control. Dry score primers are a local stereo render; clean effects and phone score scheduling remain unavailable.").font(.caption).foregroundStyle(.secondary)
            Text(mixer.status).font(.caption).foregroundStyle(.secondary)
            if mixer.layered { Text(mixer.panSummary).font(.caption).foregroundStyle(.secondary) }
        }
        .padding(12).background(.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 12))
        .task { await mixer.load() }
        .onChange(of: mixer.enabled) { _, _ in mixer.describeSelection(); changed() }
        .onChange(of: mixer.layered) { _, _ in mixer.describeSelection(); changed() }
        .onChange(of: mixer.channelLevels) { _, _ in mixer.updateLevels() }
        .onChange(of: mixer.referenceEnabled) { _, _ in mixer.updateLevels() }
        .onChange(of: mixer.stringsEnabled) { _, _ in mixer.updateLevels() }
        .onChange(of: mixer.vocalsEnabled) { _, _ in mixer.updateLevels() }
        .onChange(of: mixer.seatPanning) { _, _ in mixer.updateLevels() }
        .onChange(of: mixer.volume) { _, _ in mixer.updateLevels() }
        .onChange(of: mixer.metronomeEnabled) { _, _ in mixer.updateLevels() }
        .onChange(of: mixer.metronomeLevel) { _, _ in mixer.updateLevels() }
        .onChange(of: mixer.primersEnabled) { _, _ in mixer.updateLevels() }
        .onChange(of: mixer.concreteEnabled) { _, _ in mixer.updateLevels() }
        .onChange(of: mixer.shadowEnabled) { _, _ in mixer.updateLevels() }
        .onChange(of: mixer.lightEnabled) { _, _ in mixer.updateLevels() }
        .onChange(of: mixer.mutedVocalParts) { _, _ in mixer.updateLevels() }
    }
    private static func partLabel(_ part: String) -> String {
        ["soprano_shadow": "Soprano", "alto_shadow": "Alto", "baritone_shadow": "Baritone", "soprano_l1": "Soprano 1", "soprano_l2": "Soprano 2", "alto_l1": "Alto 1", "alto_l2": "Alto 2", "tenor_l": "Tenor", "bass_l": "Bass"][part] ?? part
    }
}

private struct AuditionChannelStrip: View {
    let title: String
    let subtitle: String
    @Binding var on: Bool
    @Binding var level: Double
    let available: Bool
    let color: Color
    let signal: () -> Double

    var body: some View {
        VStack(spacing: 7) {
            Capsule().fill(available ? color : .gray).frame(height: 3)
            Text(title).font(.caption.bold()).lineLimit(1)
            Text(subtitle).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
            Button(on ? "ON" : "OFF") { on.toggle() }
                .buttonStyle(.bordered).tint(on ? color : .gray).disabled(!available)
                .accessibilityLabel("\(subtitle) \(title) \(on ? "on" : "off")")
            Slider(value: $level, in: 0...1)
                .frame(width: 108).rotationEffect(.degrees(-90)).frame(width: 30, height: 112)
                .disabled(!available).accessibilityLabel("\(subtitle) \(title) level")
            Text("\(Int(level * 100))%").font(.caption.monospacedDigit())
            TimelineView(.periodic(from: .now, by: 0.1)) { _ in
                let value = available && on ? signal() : 0
                HStack(spacing: 5) {
                    Circle().fill(value > 0.001 ? color : Color.gray.opacity(0.25)).frame(width: 10, height: 10)
                    Text(!available ? "Unavailable" : !on ? "Muted" : value > 0.001 ? "Signal" : "Silent").font(.system(size: 10))
                }.accessibilityElement(children: .combine)
            }
        }
        .padding(9).frame(width: 108)
        .background(color.opacity(available ? 0.09 : 0.02), in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).stroke(color.opacity(available ? 0.3 : 0.08)))
    }
}
