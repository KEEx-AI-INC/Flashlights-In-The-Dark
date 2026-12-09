import SwiftUI
import AppKit

struct ContentView: View {
    @EnvironmentObject var state: ConsoleState
    @Environment(\.scenePhase) private var phase

    @ObservedObject var tap: LocalPracticeState
    @ObservedObject var flock: LiveTapFlockCoordinator

    var body: some View {
        VStack(spacing: 0) {
            PlaybackModeBar(selection: Binding(get: { state.liveTapOwnsOutputs }, set: { enabled in
                guard !enabled || (state.experimentalPhoneModesEnabled && !state.fixedPhoneOutputOutstanding) else { return }
                // A mode change always stops both owners. Never inherit a sounding run.
                state.panicAllStop()
                tap.stop("Playback mode changed")
                flock.disconnect()
                state.liveTapOwnsOutputs = enabled
            }), showExperimentalModes: Binding(get: { state.experimentalPhoneModesEnabled },
                                              set: { state.setExperimentalPhoneModes($0) }), stop: { state.panicAllStop() })
            .zIndex(1)
            if state.liveTapOwnsOutputs {
                LiveTapWorkspaceView(tap: tap, flock: flock)
            }
            else { ComposerConsoleView() }
            LiveTapMonitorBar(tap: tap, enabled: state.liveTapOwnsOutputs)
        }.frame(minWidth: 1000, minHeight: 720)
            .onAppear { [tap, flock] in
                flock.attach(console: state, local: tap)
                state.stopLiveTap = { [weak tap] in tap?.stop("Global STOP") }
                state.stopLiveTapForPreparationSession = { [weak tap] request in tap?.stop("Preparation session reset", cause: .preparationReset(request)) }
                state.invalidateLiveTapTransport = { [weak flock] in flock?.transportInvalidated() }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
                if state.liveTapOwnsOutputs { tap.inputFocusLost() }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
                if state.liveTapOwnsOutputs { tap.inputFocusLost() }
            }
            .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willSleepNotification)) { _ in
                if state.liveTapOwnsOutputs { state.panicAllStop() }
            }
            .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.sessionDidResignActiveNotification)) { _ in
                if state.liveTapOwnsOutputs { state.panicAllStop() }
            }
            .onChange(of: state.showSessionId) { _, id in flock.productionSessionChanged(id) }
            .environmentObject(state)
            .onChange(of: phase) { _, newPhase in
                if newPhase == .active {
                    tap.backgrounded = false
                    Task { await state.startNetwork() }
                }
            }
    }
}

/// The label and control have independent intrinsic widths; transport updates
/// cannot make the label compete with the segmented control for space.
struct PlaybackModeBar: View {
    @Binding var selection: Bool
    @Binding var showExperimentalModes: Bool
    let stop: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Text("Playback mode")
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: true)
            if showExperimentalModes || selection {
                Picker("Playback mode", selection: $selection) {
                    Text("Fixed tempo / production").tag(false)
                    Text("Live tap (experimental)").tag(true)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 380)
            } else {
                Text("Fixed tempo / production")
                    .fontWeight(.semibold)
                    .accessibilityLabel("Fixed tempo production selected")
            }
            Toggle("Experimental modes", isOn: $showExperimentalModes)
                .toggleStyle(.checkbox)
                .help("Shows Live Tap and legacy controls. Fixed-tempo Mac + Flock is available independently.")
            Spacer(minLength: 12)
            Button("STOP ALL", action: stop).tint(.red)
                .fixedSize()
        }
        .padding(.horizontal, 12)
        .frame(height: 48)
        .fixedSize(horizontal: false, vertical: true)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

#if DEBUG
struct ContentView_Previews: PreviewProvider {
    static var previews: some View {
        ContentView(tap: LocalPracticeState(), flock: LiveTapFlockCoordinator())
    }
}
#endif
