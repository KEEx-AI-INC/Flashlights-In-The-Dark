import SwiftUI

/// Musical voice-part key above the independent spatial light/score scroll.
struct LightLaneLegendBar: View {
    private static let labels = ["Alto L1", "Alto L2", "Bass L2", "Ten L1", "Sop L1", "Sop L2"]
    private static let displayRoles = ["alto_l1", "alto_l2", "bass_l", "tenor_l", "soprano_l1", "soprano_l2"]
    @EnvironmentObject var state: ConsoleState
    @State private var proposedOrientation = StageOrientation.unconfirmed
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("MUSICAL VOICE PARTS").font(.headline)
                Spacer()
                Text(state.spatialLightingActive ? "Seat-derived routing" : "Plan preview · legacy routing active")
                    .font(.caption).foregroundStyle(state.spatialLightingActive ? Color.secondary : Color.orange)
            }
            HStack(spacing: 10) {
                ForEach(Array(Self.displayRoles.enumerated()), id: \.element) { index, role in
                    let color = SmartphoneLanePalette.color(for: role)
                    VStack(spacing: 0) {
                        color.frame(height: 12)
                        Text(Self.labels[index]).font(.system(size: 20, weight: .bold)).foregroundStyle(.white)
                            .lineLimit(1).minimumScaleFactor(0.8)
                            .frame(maxWidth: .infinity, minHeight: 40)
                    }
                    .frame(maxWidth: .infinity, minHeight: 48)
                    .background(Color.forestInset)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(color, lineWidth: 2))
                }
            }
            DisclosureGroup("Stage orientation and spatial routing") {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Physical stage confirmed: stage left is screen-left (column 1); stage right is screen-right (column 15). Display labels do not activate light routing.").font(.caption)
                    if state.stageOrientation == .unconfirmed {
                        Text("Automatic routing is still unconfirmed. Saved explicit lane preferences remain pending; physical orientation confirmation alone has not activated them.")
                            .font(.caption).foregroundStyle(.orange)
                    }
                    HStack {
                        Picker("Automatic-routing orientation", selection: $proposedOrientation) {
                            ForEach(StageOrientation.allCases, id: \.self) { Text($0.label).tag($0) }
                        }.frame(maxWidth: 470)
                        Button("Back up and apply") { state.configureSpatialLighting(proposedOrientation) }
                            .disabled(!state.canChangeSpatialLighting || proposedOrientation == state.stageOrientation)
                    }
                    Text(state.spatialLightingStatus).font(.caption).foregroundStyle(.secondary)
                }
            }.font(.caption)
        }
        .padding(12)
        .background(Color.forestPanel, in: RoundedRectangle(cornerRadius: 12))
        .onAppear { proposedOrientation = state.stageOrientation }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Six musical voice-part colors")
    }
}
