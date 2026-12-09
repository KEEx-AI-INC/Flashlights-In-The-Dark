import SwiftUI

struct DiscoveredPhonesView: View {
    @EnvironmentObject var state: ConsoleState
    @State private var replacement: String?
    @State private var route = 1
    var body: some View {
        DisclosureGroup("Physical phones · \(state.discoveredPhones.count) discovered") {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Each installation has its own persistent identity. Routes survive reconnects. Stop playback before replacing a retired phone.")
                        .font(.caption).foregroundStyle(.secondary)
                    if !state.durableLogError.isEmpty { Text("Log write failed: " + state.durableLogError).foregroundStyle(.red) }
                    ForEach(state.discoveredPhones.values.sorted { $0.id < $1.id }) { phone in
                        HStack {
                            VStack(alignment: .leading) {
                                Text("\(phone.singerName.isEmpty ? "Phone" : phone.singerName) · route \(phone.slot)")
                                Text("Last hello \(phone.receivedAt.formatted(date: .omitted, time: .standard))").font(.caption.monospacedDigit())
                                Text("Device \(phone.deviceID)").font(.caption).textSelection(.enabled)
                                Text("\(phone.ip) · \(state.physicalPhoneStatus(phone))")
                                    .font(.caption).foregroundStyle(.secondary)
                                if state.ensembleOnlineSlots.contains(phone.slot) {
                                    if state.beatSeat(for: phone.slot).isEmpty {
                                        Text("No saved singer claim received. Select your name and press Save on the phone.")
                                            .font(.caption).foregroundStyle(.orange)
                                    }
                                    if let progress = state.ensemblePhones[phone.slot] {
                                        Text("\(progress.phase): \(progress.reason)")
                                            .font(.caption).textSelection(.enabled)
                                    }
                                    if [2, 6, 15, 19, 27, 31].contains(phone.slot) {
                                        Text("Phone build 19 may label this technical route ‘Reserve’. That legacy label does not determine the selected singer’s role or Mac playback readiness.")
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                            if state.ensembleOnlineSlots.contains(phone.slot) {
                                Picker("Singer / seat", selection: Binding(get: { state.beatSeat(for: phone.slot) }, set: { state.beatSeatOverrides[phone.slot] = $0 })) {
                                    Text("Unassigned").tag("")
                                    ForEach(state.beatSeatChoices) { Text($0.name).tag($0.id) }
                                }.frame(maxWidth: 180)
                                    .disabled(state.beatScheduledStart != nil || state.isArmed)
                            }
                            Spacer()
                            Button("Replace route…") { replacement = phone.id; route = phone.slot }
                        }
                    }
                }
            }.frame(maxHeight: 240)
        }
        .sheet(isPresented: Binding(get: { replacement != nil }, set: { if !$0 { replacement = nil } })) {
            VStack(alignment: .leading, spacing: 16) {
                Text("Replace a technical route").font(.headline)
                Text("The previous phone owning this route will be revoked. All outputs stop and a fresh session starts. The replacement must acknowledge its assignment before admission.")
                Picker("Route", selection: $route) { ForEach(1...DeviceAssignmentRegistry.capacity, id: \.self) { Text("\($0)").tag($0) } }
                HStack {
                    Button("Cancel") { replacement = nil }
                    Button("Replace and start fresh session") {
                        if let replacement { state.replacePhoneRoute(deviceID: replacement, slot: route) }
                        replacement = nil
                    }
                }
            }.padding(24).frame(width: 480)
        }
    }
}
