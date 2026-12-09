import SwiftUI

struct ConcertOutputEQView: View {
    @ObservedObject var mixer: MacAuditionMixer
    @State private var selected = 0
    @State private var dragOrigin: CGPoint?
    @State private var dragBand: Int?

    private let colors: [Color] = [.teal, .green, .orange, .pink]
    private let graphGain = 24.0
    private let grid: [(String, Double)] = [
        ("20", 20), ("50", 50), ("100", 100), ("200", 200), ("500", 500),
        ("1k", 1_000), ("2k", 2_000), ("5k", 5_000), ("10k", 10_000), ("20k", 20_000)
    ]

    private var settings: ConcertEQSettings { mixer.concertEQSettings }
    private var band: ConcertEQBand { settings.bands[selected] }

    private func binding<T>(_ key: WritableKeyPath<ConcertEQBand, T>) -> Binding<T> {
        let index = selected
        return Binding(get: { mixer.concertEQSettings.bands[index][keyPath: key] }, set: { value in
            var next = mixer.concertEQSettings
            next.bands[index][keyPath: key] = value
            mixer.setConcertEQ(next)
        })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Concert Mix EQ").font(.headline)
                    Text("Mac stereo djembe mix only · Flock unchanged")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Toggle("Enable EQ", isOn: Binding(get: { settings.enabled }, set: {
                    var next = settings
                    next.enabled = $0
                    mixer.setConcertEQ(next)
                }))
                Button("Flat") {
                    var next = ConcertEQSettings()
                    next.enabled = settings.enabled
                    mixer.setConcertEQ(next)
                }.help("Reset the four bands and output trim")
            }

            VStack(spacing: 4) {
                graph.frame(height: 154)
                GeometryReader { geometry in
                    ForEach(grid.indices, id: \.self) { i in
                        let w = geometry.size.width
                        Text(grid[i].0)
                            .position(x: min(w - 13, max(11, w * fraction(grid[i].1))), y: 5)
                    }
                }.frame(height: 9).font(.caption2).foregroundStyle(.secondary).accessibilityHidden(true)
            }

            HStack(spacing: 7) {
                ForEach(settings.bands.indices, id: \.self) { i in
                    Button {
                        selected = i
                    } label: {
                        HStack(spacing: 5) {
                            Circle().fill(colors[i].opacity(settings.bands[i].enabled ? 1 : 0.3)).frame(width: 7, height: 7)
                            Text("Band \(i + 1)").font(.caption.weight(selected == i ? .semibold : .regular))
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 5)
                        .background(colors[i].opacity(selected == i ? 0.2 : 0.06), in: RoundedRectangle(cornerRadius: 5))
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected == i ? [.isSelected] : [])
                }
            }

            HStack(alignment: .bottom, spacing: 9) {
                numberField("Frequency", unit: "Hz", value: binding(\.frequency), digits: 0)
                numberField("Gain", unit: "dB", value: binding(\.gain), digits: 1)
                numberField("Q", unit: "", value: binding(\.q), digits: 2)
                    .help("Higher Q narrows the band.")
                Toggle("Band On", isOn: binding(\.enabled))
                    .toggleStyle(.switch).controlSize(.small)
                    .padding(.bottom, 2)
                    .accessibilityLabel("Selected band enabled")
                Divider().frame(height: 34)
                numberField("Output trim", unit: "dB", value: Binding(get: { settings.trim }, set: {
                    var next = settings
                    next.trim = $0
                    mixer.setConcertEQ(next)
                }), digits: 1)
                    .help("Manual stereo output attenuation. EQ does not compensate for boosts automatically.")
            }

            Text(settings.enabled
                 ? "Drag a point for frequency and gain. Higher Q narrows the band. Watch the Mac clip meters when boosting."
                 : "Bypassed: original stereo mix. Enable EQ to hear the settings.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(14).frame(width: 508)
    }

    private func numberField(_ title: String, unit: String, value: Binding<Double>, digits: Int) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            HStack(spacing: 3) {
                TextField(title, value: value, format: .number.grouping(.never).precision(.fractionLength(0...digits)))
                    .labelsHidden().textFieldStyle(.roundedBorder).font(.caption.monospacedDigit())
                    .accessibilityLabel(title)
                if !unit.isEmpty { Text(unit).font(.caption2).foregroundStyle(.secondary) }
            }
        }.frame(maxWidth: .infinity)
    }

    private func fraction(_ hz: Double) -> Double { log(hz / 20) / log(1_000) }
    private func frequency(_ fraction: Double) -> Double { 20 * pow(1_000, fraction) }
    private func point(_ fraction: Double, _ gain: Double, size: CGSize) -> CGPoint {
        CGPoint(x: 13 + (size.width - 26) * fraction,
                y: 9 + (size.height - 18) * (0.5 - min(graphGain, max(-graphGain, gain)) / (2 * graphGain)))
    }

    private var graph: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let frequencies = (0...150).map { frequency(Double($0) / 150) }
            let magnitudes = mixer.concertEQResponse(at: frequencies)
            ZStack {
                RoundedRectangle(cornerRadius: 8).fill(Color.black.opacity(0.23))
                Canvas { context, _ in
                    for (_, hz) in grid {
                        let x = point(fraction(hz), 0, size: size).x
                        var line = Path()
                        line.move(to: CGPoint(x: x, y: 8))
                        line.addLine(to: CGPoint(x: x, y: size.height - 8))
                        context.stroke(line, with: .color(.secondary.opacity(0.20)), lineWidth: 1)
                    }
                    for value in [-24, -12, 0, 12, 24] {
                        let y = point(0, Double(value), size: size).y
                        var line = Path()
                        line.move(to: CGPoint(x: 12, y: y))
                        line.addLine(to: CGPoint(x: size.width - 12, y: y))
                        context.stroke(line, with: .color(.secondary.opacity(value == 0 ? 0.52 : 0.26)), lineWidth: 1)
                    }
                    if let magnitudes {
                        var response = Path()
                        for (index, db) in magnitudes.enumerated() {
                            let p = point(Double(index) / 150, db, size: size)
                            if index == 0 { response.move(to: p) } else { response.addLine(to: p) }
                        }
                        context.stroke(response, with: .color(settings.enabled ? .white.opacity(0.93) : .secondary),
                                       style: StrokeStyle(lineWidth: 2, dash: settings.enabled ? [] : [4, 4]))
                    }
                }.accessibilityHidden(true)
                VStack {
                    Text("+24 dB")
                    Spacer()
                    Text("0 dB")
                    Spacer()
                    Text("−24 dB")
                }.font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
                    .padding(.trailing, 15).padding(.vertical, 8)
                    .allowsHitTesting(false).accessibilityHidden(true)
                if magnitudes == nil {
                    Text("Response available when Mac output is ready")
                        .font(.caption).padding(5)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 5))
                        .allowsHitTesting(false)
                }
                ForEach(settings.bands.indices, id: \.self) { i in
                    let b = settings.bands[i]
                    let location = point(fraction(b.frequency), b.gain, size: size)
                    Text("\(i + 1)").font(.caption2.bold()).foregroundStyle(.black)
                        .frame(width: 22, height: 22)
                        .background(colors[i].opacity(b.enabled ? 1 : 0.35), in: Circle())
                        .overlay(Circle().strokeBorder(selected == i ? Color.white : Color.clear, lineWidth: 1.5))
                        .contentShape(Circle())
                        .onTapGesture { selected = i }
                        .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .named("ConcertEQGraph"))
                            .onChanged { value in
                                if dragBand != i {
                                    dragBand = i
                                    dragOrigin = location
                                    selected = i
                                }
                                guard let origin = dragOrigin else { return }
                                let x = (origin.x + value.translation.width - 13) / (size.width - 26)
                                let y = (origin.y + value.translation.height - 9) / (size.height - 18)
                                var next = settings
                                next.bands[i].frequency = frequency(min(1, max(0, x))).rounded()
                                next.bands[i].gain = ((0.5 - y) * 2 * graphGain * 10).rounded() / 10
                                mixer.setConcertEQ(next, persist: false)
                            }
                            .onEnded { _ in
                                dragBand = nil
                                dragOrigin = nil
                                mixer.saveConcertEQ()
                            })
                        .position(location)
                        .zIndex(selected == i ? 2 : 1)
                        .accessibilityHidden(true)
                }
            }.coordinateSpace(name: "ConcertEQGraph")
        }
    }
}
