import SwiftUI

struct SeatPlaybackConfigurationView: View {
    @EnvironmentObject var state: ConsoleState
    let seatID: String

    private func field<T>(_ key: WritableKeyPath<SeatPlaybackConfiguration, T>) -> Binding<T> {
        Binding(get: { state.seatPlaybackConfiguration(seatID)[keyPath: key] }, set: { value in
            var config = state.seatPlaybackConfiguration(seatID)
            config[keyPath: key] = value
            state.saveSeatPlaybackConfiguration(seatID, config)
        })
    }
    private func gain(_ title: String, _ key: WritableKeyPath<SeatPlaybackConfiguration, Double>) -> some View {
        HStack {
            Text(title).frame(width: 130, alignment: .leading)
            Slider(value: field(key), in: 0...1).accessibilityLabel("Seat \(title)")
            Text("\(Int(state.seatPlaybackConfiguration(seatID)[keyPath: key] * 100))%").monospacedDigit().frame(width: 50)
        }
    }
    var body: some View {
        GroupBox("Phone output · this seat") {
            VStack(alignment: .leading, spacing: 10) {
                Picker("Smartphone role", selection: field(\.smartphoneRole)) {
                    Text("Follow singer part").tag(String?.none)
                    ForEach(MacAuditionMixer.vocalParts, id: \.self) { part in
                        Text(part.replacingOccurrences(of: "_", with: " ")).tag(Optional(part))
                    }
                }
                Text("Smartphone role selects primer notes and the matching Cantamus stem. Electronics follows seat location separately.").font(.caption).foregroundStyle(.secondary)
                Picker("Electronics route", selection: field(\.electronicsRoute)) {
                    Text("Automatic · seat group").tag("default")
                    Text("Left").tag("left")
                    Text("Stereo").tag("stereo")
                    Text("Right").tag("right")
                    Text("Off").tag("off")
                }
                gain("Master", \.master)
                gain("Electronics", \.electronics)
                gain("Primers", \.primers)
                HStack {
                    Toggle("Primer tones", isOn: field(\.primersEnabled))
                    Toggle("Lights", isOn: field(\.lightsEnabled))
                }
                HStack {
                    Text("Audio offset (ms)")
                    TextField("Audio milliseconds", value: field(\.audioOffsetMs), format: .number).frame(width: 90)
                }
                HStack {
                    Text("Light offset (ms)")
                    TextField("Light milliseconds", value: field(\.lightOffsetMs), format: .number).frame(width: 90)
                }
                Text("Negative = earlier · positive = later · range −2000 to +2000 ms. Routing, enable switches and timing apply on next Prepare. Seat gains multiply the phone mixer levels.")
                    .font(.caption).foregroundStyle(.secondary)
                Button("Apply levels to selected rehearsal phones") { Task { await state.applyPhoneMix() } }
                    .disabled(state.beatSelectedSlots.isEmpty || state.panicLatched)
                Text(state.phoneMixStatus).font(.caption).foregroundStyle(.secondary)
            }.padding(8)
        }
    }
}
