import SwiftUI

/// Presentation only: the existing ConsoleState owns saved phone settings.
struct LiveTapFlockMixerPanel: View {
    let levels: [String: Double]
    let muted: Set<String>
    let soloed: Set<String>
    let canEdit: Bool
    let setLevel: (String, Double) -> Void
    let toggleMute: (String) -> Void
    let toggleSolo: (String) -> Void
    var rehearsalGain: Double = 1
    var boostSupported: Bool = false
    var setRehearsalGain: (Double) -> Void = { _ in }
    private let tracks = [("Core", "electronics"), ("Primers", "primers"), ("Cantamus · assigned voice", "cantamus"),
                          ("Metronome", "metronome"), ("Reference", "reference")]
    private func level(_ key: String) -> Double { levels[key] ?? PhoneMixerPolicy.defaultLevel(key) }
    private func channel(_ title: String, _ key: String, component: Bool = true) -> some View {
        VStack(spacing: 4) {
            HStack {
                Text(title).font(.system(size: 12, weight: .medium))
                Spacer(minLength: 4)
                Text("\(Int((level(key) * 100).rounded()))%")
                    .font(.system(size: 12, design: .monospaced)).frame(width: 42, alignment: .trailing)
            }
            Slider(value: Binding(get: { level(key) }, set: { if canEdit { setLevel(key, $0) } }), in: 0...FlockMixerLevels.maximumGain)
                .accessibilityLabel("Flock " + title)
            if component {
                HStack(spacing: 8) {
                    Button(muted.contains(key) ? "Muted" : "Mute") { if canEdit { toggleMute(key) } }
                        .tint(muted.contains(key) ? .orange : .secondary)
                        .accessibilityLabel("Flock " + title + (muted.contains(key) ? " muted" : " mute"))
                    Button(soloed.contains(key) ? "Solo on" : "Solo") { if canEdit { toggleSolo(key) } }
                        .tint(soloed.contains(key) ? .mint : .secondary)
                        .accessibilityLabel("Flock " + title + (soloed.contains(key) ? " solo on" : " solo"))
                    Spacer()
                    if !MixerAudibility.allows(key, muted: muted, soloed: soloed) {
                        Text("Silent in mix").font(.caption2).foregroundStyle(.orange)
                    }
                }.controlSize(.small).buttonStyle(.bordered)
            }
        }.disabled(!canEdit)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 0) {
                ForEach(Array(LiveTapChrome.signature.enumerated()), id: \.offset) { _, hex in
                    Color(.sRGB, red: Double((hex >> 16) & 255)/255, green: Double((hex >> 8) & 255)/255,
                          blue: Double(hex & 255)/255, opacity: 1)
                }
            }.frame(height: 3).accessibilityHidden(true)
            Text("Flock Mixer · phones only").font(.headline)
            Text("Uses the same saved Flock mix as fixed playback.").font(.caption).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 4) {
                Text("Rehearsal boost · \(Int(rehearsalGain * 100))%" + (rehearsalGain > 1 ? " BOOST" : ""))
                Slider(value: Binding(get: { rehearsalGain }, set: { setRehearsalGain($0) }), in: 0...2)
                    .disabled(!canEdit || !boostSupported)
                if !boostSupported {
                    Text("200% requires all selected phones to advertise gain support. iPhone 31 stays at 100%; return boost to 100% before preparing legacy phones.")
                    Button("Return boost to 100%") { setRehearsalGain(1) }.disabled(!canEdit)
                }
                Text("Session only; starts at 100%. Maximum 2× (+6 dB) after the saved mix. May clip. Stop and re-prepare to change.")
            }
                .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            Text(canEdit ? "Edit while stopped. New levels apply on the next Prepare & ARM."
                         : "Mix locked. Stop and wait for confirmation, edit, then Prepare & ARM again.")
                .font(.caption).foregroundStyle(canEdit ? Color.secondary : .orange)
                .fixedSize(horizontal: false, vertical: true)
            channel("Flock Master", "master", component: false)
            Divider()
            ForEach(tracks, id: \.1) { title, key in channel(title, key) }
            Text("Liquid Strings is included in Core; no separate Live Tap track.")
                .font(.caption).foregroundStyle(.secondary)
            Text("Seat and L/C/R region levels, mutes and primer-enable settings still apply. These are saved levels, not measured phone output.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }.padding(14).frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .contain).accessibilityLabel("Live Tap Flock Mixer, phones only")
    }
}
