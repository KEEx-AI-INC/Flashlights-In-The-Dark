import SwiftUI
import AVKit

struct ReferenceVideoPanel: View {
    static let width: CGFloat = 224
    let clock: PlaybackVisualClock
    let height: CGFloat
    var panelWidth: CGFloat = Self.width
    @StateObject private var reference = ReferenceVideoPlayback()

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("3D Audience Reception Reference").font(.headline).foregroundStyle(Color.consoleSilver)
                .fixedSize(horizontal: false, vertical: true)
            ReferenceVideoSurface(player: reference.player)
                .aspectRatio(reference.aspectRatio, contentMode: .fit)
                .frame(maxWidth: .infinity)
                .background(.black)
                .accessibilityLabel("Transport-synchronized 3D Audience Reception Reference video")
                .accessibilityValue(String(format: "Video %.2f seconds; drift %.3f seconds", reference.videoPosition, reference.driftSeconds))
            Text(reference.status).font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text("9 9 2026 · MASTERING 04").font(.caption2).foregroundStyle(.secondary)
        }
        .padding(12)
        .frame(width: panelWidth, height: height, alignment: .topLeading)
        .background(Color.forestRaised, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.consoleSilver.opacity(0.25)))
        .accessibilityElement(children: .contain).accessibilityLabel("3D Audience Reception Reference panel")
        .onAppear { reference.follow(clock); reference.prepare() }
        .onChange(of: clock) { _, value in reference.follow(value) }
        .onDisappear { reference.suspend() }
    }
}

private struct ReferenceVideoSurface: NSViewRepresentable {
    let player: AVPlayer
    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.player = player
        view.controlsStyle = .none
        view.videoGravity = .resizeAspect
        view.allowsPictureInPicturePlayback = false
        return view
    }
    func updateNSView(_ view: AVPlayerView, context: Context) {
        if view.player !== player { view.player = player }
    }
}
