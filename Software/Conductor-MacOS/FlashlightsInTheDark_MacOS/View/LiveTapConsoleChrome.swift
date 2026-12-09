import SwiftUI

/// Presentation values only. Offscreen previews never construct a controller,
/// renderer, network session, timer or route observer.
struct LiveTapConsoleDisplay {
    enum Tone { case neutral, positive, warning, danger }
    var phase: String
    var playback: String
    var playbackDetail: String
    var actualTaps: String
    var notice: String
    var tone: Tone
    var focused: Bool
    var canPrepare: Bool
    var preparing: Bool
    var noticeDetail: String? = nil

    /// Final presentation precedence: the core may already say stopped while
    /// the native STOP receipt is still pending. This never changes transport.
    func applyingStopState(coreStopped: Bool, stopping: Bool, error: String) -> Self {
        var result = self
        if stopping {
            result.phase = "Stopping · waiting for confirmation"
            result.notice = "Waiting for STOP confirmation. If this persists, press STOP again; preparing stays disabled."
            result.tone = .warning
            result.canPrepare = false
            result.noticeDetail = error.isEmpty ? result.notice : error
        } else if coreStopped && !error.isEmpty && !error.hasPrefix("Native players confirmed stopped") {
            result.phase = "Stopped · review details"
            result.notice = "Playback stopped. Open Details for the reason before preparing again."
            result.tone = .warning
            result.noticeDetail = error
        }
        return result
    }
}

struct LiveTapMonitorDisplay {
    var status: String
    var tapCount: String
    var uncertain: Bool
    var values: [String]
}

enum LiveTapChrome {
    static let canvas = Color(.sRGB, red: 12/255, green: 7/255, blue: 12/255, opacity: 1)
    static let panel = Color(.sRGB, red: 29/255, green: 22/255, blue: 32/255, opacity: 1)
    static let secondary = Color(.sRGB, red: 0.83, green: 0.79, blue: 0.85, opacity: 1)
    // Canonical identity order; independent of the existing choir part colors.
    // CrucialBrandIdentityDoctrine/docs/palette.md#canonical-six-color-signature
    static let signature: [UInt32] = [0xFF0077, 0xFFB0CA, 0xAC6BF1, 0x5300F1, 0x00FFCC, 0xA8F1F1]
    static func tint(_ tone: LiveTapConsoleDisplay.Tone) -> Color {
        switch tone { case .neutral: return secondary; case .positive: return .mint; case .warning: return .orange; case .danger: return .red }
    }
}

struct LiveTapPerformanceHeader: View {
    let display: LiveTapConsoleDisplay
    var prepare: () -> Void
    var focus: () -> Void
    var stop: () -> Void
    var details: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Text(display.phase).font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(LiveTapChrome.tint(display.tone)).lineLimit(1).minimumScaleFactor(0.8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button(display.preparing ? "Preparing…" : "Prepare & ARM", action: prepare)
                    .buttonStyle(.borderedProminent).tint(.mint).disabled(!display.canPrepare).frame(width: 144)
                Button("Focus Space", action: focus).frame(width: 112)
                    .help("Click to give genuine Space taps to the Live Tap surface. Text fields retain their normal keys while editing.")
                Button("STOP · Esc", action: stop).buttonStyle(.borderedProminent).tint(.red).frame(width: 100)
            }.frame(height: 32)
            HStack(alignment: .center, spacing: 22) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("PLAYBACK POSITION").font(.system(size: 10, weight: .semibold)).foregroundStyle(LiveTapChrome.secondary)
                    Text(display.playback).font(.system(size: 24, weight: .semibold, design: .monospaced)).lineLimit(1).minimumScaleFactor(0.8)
                    Text(display.playbackDetail).font(.system(size: 10)).foregroundStyle(LiveTapChrome.secondary).lineLimit(1).help(display.playbackDetail)
                }.frame(width: 265, height: 57, alignment: .leading)
                VStack(alignment: .leading, spacing: 2) {
                    Text("ACTUAL SPACE TAPS").font(.system(size: 10, weight: .semibold)).foregroundStyle(LiveTapChrome.secondary)
                    Text(display.actualTaps).font(.system(size: 24, weight: .semibold, design: .monospaced)).lineLimit(1)
                    Text("Physical presses only").font(.system(size: 10)).foregroundStyle(LiveTapChrome.secondary)
                }.frame(width: 145, height: 57, alignment: .leading)
                Spacer(minLength: 0)
                Label(display.focused ? "Space input focused" : "Space input not focused", systemImage: display.focused ? "keyboard.fill" : "keyboard")
                    .font(.system(size: 12, weight: .medium)).foregroundStyle(display.focused ? Color.mint : Color.orange)
                    .lineLimit(1).frame(width: 224, alignment: .trailing)
            }.frame(height: 57)
            HStack(alignment: .center, spacing: 12) {
                Text(display.notice).font(.system(size: 12, weight: .medium))
                    .foregroundStyle(LiveTapChrome.tint(display.tone)).lineLimit(2)
                    .frame(maxWidth: .infinity, minHeight: 30, maxHeight: 30, alignment: .leading)
                    .help(display.noticeDetail ?? display.notice).accessibilityLabel(display.noticeDetail ?? display.notice)
                Button("Details", action: details).controlSize(.small).frame(width: 65)
            }.frame(height: 30)
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .frame(height: 163, alignment: .top)
        .background(LiveTapChrome.panel, in: RoundedRectangle(cornerRadius: 12))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Live Tap performance controls")
    }
}

/// Only window size changes these bounds; musical values never pick a layout.
struct LiveTapWorkspaceFrame<Header: View, Choir: View, Tools: View>: View {
    let header: Header
    let choir: Choir
    let tools: Tools
    var body: some View {
        VStack(spacing: 12) {
            header.frame(height: 163)
            HStack(alignment: .top, spacing: 12) {
                choir.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                tools.frame(width: 330).frame(maxHeight: .infinity, alignment: .topLeading)
                    .background(LiveTapChrome.panel, in: RoundedRectangle(cornerRadius: 12))
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }.padding(12).background(LiveTapChrome.canvas)
    }
}

struct LiveTapMonitorReadout: View {
    let display: LiveTapMonitorDisplay
    private let labels = ["LAST SPACE GAP", "RECENT BPM", "4-MEASURE AVG", "WRITTEN BPM", "VS WRITTEN", "PLAYBACK POSITION", "TAP ESTIMATE"]
    private let hints = [
        "Time between the last two physical Space presses. A missed tap can span several quarter notes.",
        "Quarter-note tempo from recognized spans between actual taps.",
        "Rolling tempo from real spans across up to four measures, using available observations at the beginning.",
        "Written quarter-note tempo at the current tap-based estimate.",
        "Recent BPM relative to written BPM, in percent. This is not acoustic drift.",
        "Fresh native source position. M is measure; q is quarter-note pulse. A dash means no fresh playback position.",
        "Follower estimate, separate from native playback. Inferred positions are not confirmed conductor beats."
    ]
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                ForEach(LiveTapChrome.signature, id: \.self) { hex in
                    Color(.sRGB, red: Double((hex >> 16) & 255) / 255, green: Double((hex >> 8) & 255) / 255,
                          blue: Double(hex & 255) / 255, opacity: 1)
                }
            }.frame(height: 3).accessibilityHidden(true)
            VStack(spacing: 9) {
                HStack(spacing: 10) {
                    Label("LIVE MONITOR", systemImage: "waveform.path").font(.system(size: 10, weight: .bold)).fixedSize()
                    Text(display.status).font(.system(size: 11, weight: .medium)).lineLimit(1)
                        .foregroundStyle(display.uncertain ? Color.orange : LiveTapChrome.secondary)
                    Spacer(minLength: 8)
                    Text(display.tapCount).font(.system(size: 10, design: .monospaced)).foregroundStyle(LiveTapChrome.secondary).lineLimit(1)
                }.frame(height: 15)
                HStack(spacing: 12) {
                    ForEach(labels.indices, id: \.self) { index in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(labels[index]).font(.system(size: 10, weight: .medium)).foregroundStyle(LiveTapChrome.secondary)
                                .lineLimit(1).minimumScaleFactor(0.85)
                            Text(display.values.indices.contains(index) ? display.values[index] : "—")
                                .font(.system(size: 18, weight: .semibold, design: .monospaced))
                                .lineLimit(1).minimumScaleFactor(0.65).foregroundStyle(.white)
                        }.frame(minWidth: 0, maxWidth: .infinity, minHeight: 40, maxHeight: 40, alignment: .leading)
                            .accessibilityElement(children: .ignore).accessibilityLabel(labels[index])
                            .accessibilityValue(display.values.indices.contains(index) ? display.values[index] : "—").help(hints[index])
                    }
                }.frame(height: 40)
            }.padding(.horizontal, 16).padding(.vertical, 10)
        }.frame(height: 87).background(LiveTapChrome.panel)
        .accessibilityElement(children: .contain).accessibilityLabel("Live tempo and position monitor")
    }
}

enum LiveTapToolSection: String, CaseIterable, Identifiable {
    case mix = "Mix", phones = "Phones", details = "Details", locate = "Locate"
    var id: String { rawValue }
}

struct LiveTapToolbox<Content:View>:View {
    @Binding var section:LiveTapToolSection
    let content:Content
    var body:some View {
        VStack(spacing:10) {
            Picker("Workspace panel",selection:$section) {
                ForEach(LiveTapToolSection.allCases){Text($0.rawValue).tag($0)}
            }.pickerStyle(.segmented).labelsHidden().controlSize(.small).frame(width:310,height:28).padding(.horizontal,10).padding(.top,12)
            ScrollView(.vertical){content}.frame(minHeight:0,maxHeight:.infinity)
        }.frame(minHeight:0,maxHeight:.infinity,alignment:.top)
    }
}

struct LiveTapOutputChoice:Identifiable {let id:String;let label:String}
struct LiveTapMixerPanel:View {
    let outputs:[LiveTapOutputChoice]
    @Binding var selectedOutput:String
    let canChangeOutput:Bool
    let refreshing:Bool
    let outputStatus:String
    let canPrepare:Bool
    var canEditMusic:Bool = true
    @Binding var electronics:Double
    @Binding var choir:Double
    @Binding var primers:Double
    @Binding var tick:Double
    var refresh:()->Void
    var restoreOpening:()->Void
    private func gain(_ title:String,_ value:Binding<Double>,locked:Bool=false,maximum:Double=1)->some View {
        VStack(spacing:5) {
            HStack {
                Text(title).font(.system(size:12,weight:.medium)).lineLimit(1)
                Spacer()
                Text(String(format:"%.0f%%%@",value.wrappedValue*100,value.wrappedValue>1 ? " BOOST" : "")).font(.system(size:12,design:.monospaced)).foregroundStyle(value.wrappedValue>1 ? Color.orange : .primary).frame(width:100,alignment:.trailing)
            }.frame(height:18)
            Slider(value:value,in:0...maximum).frame(height:20)
        }.disabled(locked)
    }
    var body:some View {
        VStack(alignment:.leading,spacing:12) {
            Text("Mac Mixer · selected output").font(.headline)
            HStack(spacing:8) {
                Picker("Audio output",selection:$selectedOutput) {
                    Text("Choose stereo output…").tag("")
                    if !selectedOutput.isEmpty && !outputs.contains(where:{$0.id==selectedOutput}) {Text("Selected output unavailable").tag(selectedOutput)}
                    ForEach(outputs){Text($0.label).tag($0.id)}
                }.labelsHidden().frame(width:264).disabled(!canChangeOutput)
                Button(action:refresh){Image(systemName:refreshing ? "hourglass" : "arrow.clockwise")}
                    .disabled(!canChangeOutput).accessibilityLabel(refreshing ? "Refreshing outputs" : "Refresh outputs")
            }.frame(height:26)
            Text(outputStatus).font(.caption).foregroundStyle(.orange).lineLimit(3)
                .frame(maxWidth:.infinity,minHeight:42,maxHeight:42,alignment:.topLeading).help(outputStatus).accessibilityLabel(outputStatus)
            Divider()
            gain("Demon Core",$electronics,locked:!canEditMusic,maximum:2)
            gain("Cantamus · complete choir",$choir,locked:!canEditMusic,maximum:2)
            gain("Normal primers",$primers,locked:!canEditMusic,maximum:2)
            Text("100% = unity · 200% = +6 dB per music track. No extra master boost. Summed tracks can clip.").font(.caption).foregroundStyle(.orange).fixedSize(horizontal:false,vertical:true)
            Text("Music gains lock as preparation starts. Stop, edit, then Prepare & ARM again.").font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            Divider()
            gain("Actual-tap tick · 0–100%",$tick)
            Text("Real presses only. No limiter; start at a low listening level.").font(.caption).foregroundStyle(.orange).lineLimit(2).frame(height:30,alignment:.top)
            Button("Restore opening",action:restoreOpening).disabled(!canPrepare)
        }.padding(14).frame(maxWidth:.infinity,alignment:.topLeading)
    }
}
