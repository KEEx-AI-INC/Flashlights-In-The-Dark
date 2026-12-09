import SwiftUI

struct LiveTapFlockPanel: View {
    @ObservedObject var flock: LiveTapFlockCoordinator
    @ObservedObject var local: LocalPracticeState
    @EnvironmentObject var console: ConsoleState
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Live Tap phones").font(.headline)
            Text("\(flock.readyCount) / \(flock.sessions.count) native ready")
                .font(.system(size: 22, weight: .semibold, design: .monospaced)).lineLimit(1).frame(height: 28)
            Text(flock.status).font(.caption).foregroundStyle(.orange).lineLimit(3)
                .frame(height: 48, alignment: .topLeading).help(flock.status)
            Button("Prepare Mac + included phones") { flock.prepare() }
                .disabled(local.core.phase != .stopped || local.preparing || local.stopping || flock.preparing || console.panicLatched)
            Button("Prepare Mac only (rehearsal)") { flock.prepareLocalRehearsal() }
                .disabled(!local.canPrepare || flock.preparing)
            Button("Disconnect phones / STOP") { local.stop("Disconnect phones"); flock.disconnect() }
            if console.panicLatched {
                Button("Start fresh network session") { console.recoverWithFreshSession() }.disabled(console.isChangingSession)
            }
            Text("Uses saved included singers, lanes, banks, routes and mix. No automatic join or replay.").font(.caption).foregroundStyle(.secondary)
            Text("Network and acoustic qualification remain pending. Seating-chart links are separate from Live Tap readiness.").font(.caption).foregroundStyle(.orange)
            Divider()
            ForEach(flock.sessions.keys.sorted(), id: \.self) { slot in
                if let peer = flock.sessions[slot] {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Slot \(slot)").font(.caption.bold())
                        Text(peer.status).font(.caption).lineLimit(3).frame(height: 42, alignment: .topLeading).help(peer.status)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }.padding(14).frame(maxWidth: .infinity, alignment: .topLeading)
    }
}
