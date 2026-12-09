import SwiftUI
import UniformTypeIdentifiers

struct MusicalPlaybackView<Utilities: View>: View {
    @Environment(\.consoleLayout) private var layout
    let utilities: Utilities
    @Binding var showDirectorWorkspace: Bool
    @Binding var directorTab: Int
    @EnvironmentObject var state: ConsoleState
    @StateObject private var transport = MusicalPlayback()
    @State private var mixerWidthFraction = ConsoleLayoutPreferences.mixerFraction
    @State private var laneHeightFraction = ConsoleLayoutPreferences.laneFraction
    @State private var laneDragStart: Double?
    @State private var draggedLaneFraction: Double?
    @State private var splitWidth: CGFloat = 0
    @State private var dividerDragStart: CGFloat?
    @State private var draggedMixerWidth: CGFloat?
    @State private var sourceExportMessage: String?
    @State private var playRequested = false
    @State private var flockStartTask: Task<Void, Never>?
    @State private var showPhonePreflight = false
    @FocusState private var focusedWorkflowControl: String?
    @State private var workflow: ConsoleState.FixedWorkflow?
    @State private var localOutputHold: String?
    @State private var seatChoices: [ConsoleState.FixedSeatClaimTarget] = []
    @State private var inputSequence = 0
    @State private var inputAcknowledged = false
    @State private var cancelAcknowledged = false
    @State private var selectedSection = 1
    @State private var measure = 1
    @State private var widthInQuarters = 256.0
    @State private var viewportStartQuarter: Double?

    private var performanceDirector: some View {
        DirectorModule(accent: .consoleSilver, showWorkspace: $showDirectorWorkspace, tab: $directorTab,
                       playbackPrompt: strictTitle, playbackDetail: strictHold ?? transport.localStartFailure,
                       playbackDisabled: strictHold != nil,
                       togglePlayback: togglePlayback)
            .help(state.beatTransportStatus)
    }

    private func boundedMixerWidth(_ width: CGFloat, total: CGFloat) -> CGFloat {
        let minimum = min(ConsoleMixerLayout.minimumPairWidth, total)
        return min(max(minimum, width), max(minimum, total - 650 - ReferenceVideoPanel.width - 10))
    }

    private func scoreMixerDivider(mixerWidth: CGFloat, total: CGFloat) -> some View {
        ZStack {
            Rectangle().fill(Color.gray.opacity(0.55)).frame(width: 1)
            ConsoleResizeGrip(axis: .horizontal)
        }
        .frame(width: ConsoleSplitGeometry.handleThickness, height: layout.timelineHeight)
        .contentShape(Rectangle())
        .onHover { hovering in
            if hovering { NSCursor.resizeLeftRight.set() } else { NSCursor.arrow.set() }
        }
        .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named("scoreMixerSplit"))
            .onChanged { value in
                if dividerDragStart == nil { dividerDragStart = mixerWidth }
                draggedMixerWidth = boundedMixerWidth((dividerDragStart ?? mixerWidth) - value.translation.width, total: total)
            }
            .onEnded { _ in
                if let width = draggedMixerWidth { mixerWidthFraction = width / max(1, total) }
                dividerDragStart = nil
                draggedMixerWidth = nil
            })
        .onTapGesture(count: 2) { mixerWidthFraction = ConsoleLayoutPreferences.mixerFraction }
        .accessibilityElement()
        .accessibilityLabel("Score and mixer divider")
        .accessibilityValue("Score \(Int((1 - mixerWidth / max(1, total)) * 100)) percent")
        .accessibilityAdjustableAction { direction in
            let delta: CGFloat = direction == .increment ? -40 : 40
            mixerWidthFraction = boundedMixerWidth(mixerWidth + delta, total: total) / max(1, total)
        }
        .help("Drag left or right to resize the score and mixers. Double-click to reset. Resizing applies to this session.")
    }

    private func exportActiveSource() {
        guard let document = transport.document, let filename = document.activeMusicXMLFilename else { return }
        do {
            let data = try document.activeMusicXMLData()
            let panel = NSSavePanel()
            panel.nameFieldStringValue = filename
            panel.allowedContentTypes = [UTType(filenameExtension: "musicxml") ?? .xml]
            panel.canCreateDirectories = true
            state.isTransportShortcutSuspended = true
            panel.begin { result in
                state.isTransportShortcutSuspended = showDirectorWorkspace
                guard result == .OK, let destination = panel.url else { return }
                do {
                    try data.write(to: destination, options: .atomic)
                    sourceExportMessage = "Saved \(destination.lastPathComponent)"
                } catch { sourceExportMessage = "Could not save source: \(error.localizedDescription)" }
            }
        } catch { sourceExportMessage = "Active source unavailable or failed verification: \(error.localizedDescription)" }
    }

    private var fixedPosition: Double {
        let position = transport.currentPosition()
        if let doc = transport.document, !transport.playing, position >= doc.durationSeconds { return 0 }
        return position
    }

    private func localOutputIssue() -> String? {
        if transport.document == nil { return "Score unavailable. Load the approved concert score." }
        let mixer = transport.audition
        if !mixer.enabled { return "Mac audition is off. Enable the Mac mixer." }
        if !mixer.ready || !mixer.hasUsableOutputRoute {
            return "Mac output unavailable. Check the selected output in the Mac mixer."
        }
        if !mixer.hasAudibleLocalSelection { return "Mac mixer is silent. Raise the Mac Master and unmute the selected mix." }
        return nil
    }

    // Observe readiness and the actual local output at a bounded rate. The transport
    // still validates the displayed identities, routes and position when Play is pressed.
    private func refreshFixedWorkflow() {
        let current = state.fixedWorkflow(position: fixedPosition)
        if workflow != current { workflow = current }
        let output = localOutputIssue()
        if localOutputHold != output { localOutputHold = output }
        let choices = current.issues.filter { $0.code == "duplicate-seat" }.flatMap(\.slots)
            .compactMap { state.fixedSeatClaimTarget($0) }.filter { state.canChooseFixedSeatOwner($0) }
        if seatChoices != choices { seatChoices = choices }
    }

    private func phoneSlots(_ slots: [Int]) -> String {
        let sorted = slots.sorted()
        var ranges: [String] = []
        var index = 0
        while index < sorted.count {
            let first = sorted[index]
            while index + 1 < sorted.count && sorted[index + 1] == sorted[index] + 1 { index += 1 }
            let last = sorted[index]
            ranges.append(first == last ? String(first) : "\(first)–\(last)")
            index += 1
        }
        return ranges.joined(separator: ", ")
    }

    private var activeTransportSummary: String? {
        let missing = state.fixedStopRecoverySlots
        if !missing.isEmpty {
            let unit = missing.count == 1 ? "slot" : "slots"
            return "Stop unconfirmed · \(unit) \(phoneSlots(missing))"
        }
        if let schedule = state.beatScheduledStart {
            return "Mac + Flock · Scheduled \(schedule.slots.count) of \(schedule.requested) phones"
        }
        if state.beatStartPending || playRequested { return "Confirming phone start" }
        if transport.playing { return transport.followingLiveCue ? "Live cue playback" : "Mac only · 0 phones scheduled" }
        return nil
    }

    private var workflowDecision: String? {
        let missing = state.fixedStopRecoverySlots
        if !missing.isEmpty {
            let prior = state.fixedPriorOutputRecoverySlots
            let next = state.fixedStopRecoveryInProgress ? "Wait for the original phones to confirm Stop." :
                missing.count == 1 ? state.fixedStopRecoveryRoute(for: missing[0]) :
                "Restore the listed original phone connections and use Retry Stop."
            if let only = prior.first, prior.count == 1 {
                return "Phone \(only) could not confirm its earlier output stopped. " + next
            }
            if !prior.isEmpty {
                return "Phones \(phoneSlots(prior)) could not confirm their earlier output stopped. " + next
            }
            return next
        }
        if state.panicLatched { return "Emergency Stop latched. Confirm silence and darkness, then use Recover emergency STOP." }
        if state.beatStartPending { return state.beatStartPrompt }
        if transport.playing { return nil }
        if let localOutputHold { return localOutputHold }
        if let discoveryHold { return discoveryHold }
        if let reason = workflow?.strictDisabledReason { return reason }
        if state.beatStartPrompt.hasPrefix("Start held") { return "Last start held. " + state.beatTransportStatus }
        return nil
    }

    private var discoveryHold: String? {
        guard workflow?.prepareDisabledReason == nil,
              let noContact = workflow?.contactIssues.first(where: { $0.code == "no-phone-contact" }) else { return nil }
        return noContact.title + ". " + noContact.remedy
    }

    private var fixedStopButton: some View {
        let retry = !state.fixedStopRecoverySlots.isEmpty
        return Button { locateTransport(0) } label: {
            Label(retry ? "Retry Stop" : "Stop", systemImage: "stop.fill")
        }
        .help(retry ? "Send Stop again to the phones still awaiting confirmation." : "Stop all outputs and return to beginning.")
        .accessibilityLabel(retry ? "Retry Stop" : "Stop")
        .focused($focusedWorkflowControl, equals: "stopFixedTransport")
        .accessibilityIdentifier("stopFixedTransport")
        .disabled(retry && state.fixedStopRecoveryInProgress)
    }

    private struct HeldAction: Identifiable {
        let id: String
        let title: String
        let reason: String?
    }

    private func groupedReasons(_ actions: [HeldAction], beside decision: String?) -> [HeldAction] {
        var seen = Set<String>()
        return actions.compactMap { action in
            guard let reason = action.reason, decision?.contains(reason) != true, seen.insert(reason).inserted else { return nil }
            let titles = actions.filter { $0.reason == reason }.map(\.title)
            return HeldAction(id: action.id, title: titles.joined(separator: " / "), reason: reason)
        }
    }

    private func workflowButton(_ action: HeldAction, help: String, perform: @escaping () -> Void) -> some View {
        Button(action.title, action: perform)
            .fontWeight(.semibold)
            .focused($focusedWorkflowControl, equals: action.id)
            .accessibilityIdentifier(action.id)
            .accessibilityHint(action.reason ?? help)
            .help(action.reason ?? help)
            .disabled(action.reason != nil)
    }

    private var checking: String? { workflow == nil ? "Checking current phone and output status." : nil }
    private var busy: String? { playRequested || transport.playing ? "Cancel or stop current playback first." : nil }
    private var scoreHold: String? { transport.document == nil ? "Load the approved concert score." : nil }
    private var prepareHold: String? { busy ?? scoreHold ?? workflow?.prepareDisabledReason ?? checking }

    private var strictTitle: String {
        state.beatStartPending ? "Cancel start" : transport.playing || state.beatScheduledStart != nil ? "Pause" : "Play Mac + Flock"
    }

    private var strictHold: String? {
        if state.beatStartPending || transport.playing || state.beatScheduledStart != nil { return nil }
        return busy ?? discoveryHold ?? workflow?.strictDisabledReason ?? localOutputHold ?? checking
    }

    private var fixedOperatorControls: some View {
        let prepare = HeldAction(id: "prepareFixedPhones", title: "Prepare Phones", reason: prepareHold)
        let retry = HeldAction(id: "retryFixedPreparation", title: "Retry affected",
                               reason: busy ?? scoreHold ?? workflow?.retryDisabledReason ?? checking)
        let abort = HeldAction(id: "abortFixedPreparation", title: "Abort preparation",
                               reason: busy ?? workflow?.abortDisabledReason ?? checking)
        let strict = HeldAction(id: "playMacAndFlock", title: strictTitle, reason: strictHold)
        let active = activeTransportSummary
        let subsetTitle = active == nil ? "Play with Ready Phones (\(workflow?.ready ?? 0))" : "Play with Ready Phones"
        let subset = HeldAction(id: "playWithReadyPhones", title: subsetTitle,
                                reason: busy ?? discoveryHold ?? workflow?.readyDisabledReason ?? localOutputHold ?? checking)
        let mac = HeldAction(id: "playMacOnly", title: "Play Mac only",
                             reason: busy ?? workflow?.macOnlyDisabledReason ?? localOutputHold ?? checking)
        let actions = [strict, subset, mac, prepare, retry, abort]
        let decision = workflowDecision
        let held = groupedReasons(actions, beside: decision)
        let visible = workflow
        let issues = active == nil ? visible?.issues ?? [] : []
        let contacts = active == nil ? (visible?.contactIssues ?? []).filter { decision != $0.title + ". " + $0.remedy } : []
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 9) {
                Text(active ?? "Requested \(visible?.requested ?? 0) · Ready \(visible?.ready ?? 0) · Excluded \(visible?.excluded ?? 0)")
                    .font(.headline.monospacedDigit())
                    .accessibilityIdentifier("fixedWorkflowCounts")
                Spacer(minLength: 2)
                Button("Phone Preflight") { state.isTransportShortcutSuspended = true; showPhonePreflight = true }
                    .focused($focusedWorkflowControl, equals: "fixedPhonePreflight")
                    .accessibilityIdentifier("fixedPhonePreflight")
                    .popover(isPresented: $showPhonePreflight, arrowEdge: .bottom) {
                        VStack(alignment: .trailing, spacing: 0) {
                            Button("Done") { showPhonePreflight = false }.padding([.top, .trailing], 8)
                            FixedPhonePreflightDetail().environmentObject(state)
                        }
                    }
                fixedStopButton
                if state.panicLatched {
                    Button("Recover emergency STOP") { state.recoverWithFreshSession() }
                        .disabled(state.isChangingSession)
                        .focused($focusedWorkflowControl, equals: "recoverFixedEmergency")
                        .accessibilityIdentifier("recoverFixedEmergency")
                }
                Button("STOP ALL") { transport.stop(); state.panicAllStop() }.tint(.red)
                    .focused($focusedWorkflowControl, equals: "emergencyStopAll")
                    .accessibilityIdentifier("emergencyStopAll")
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 7) { startButtons(strict, subset, mac, shown: visible); Divider(); prepButtons(prepare, retry, abort) }
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 7) { startButtons(strict, subset, mac, shown: visible) }
                    HStack(spacing: 7) { prepButtons(prepare, retry, abort) }
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            if let decision {
                Text(decision)
                    .font(.callout.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("fixedWorkflowDecision")
            }
            if let failure = transport.localStartFailure, !transport.playing {
                Text("Last Mac start · \(failure)")
                    .font(.callout.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("fixedWorkflowLocalStartFailure")
            }
            if !held.isEmpty || !issues.isEmpty || !contacts.isEmpty {
                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(issues) { issue in
                            let slots = phoneSlots(issue.slots)
                            let affected = issue.slots.count == 1 ? "1 phone" : "\(issue.slots.count) phones"
                            let positions = issue.slots.count == 1 ? "slot " : "slots "
                            let line = issue.title + (slots.isEmpty ? "" : " · " + affected + " (" + positions + slots + ")") + ". " + issue.remedy
                            Text(line)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("fixedWorkflowIssue-\(issue.code)")
                            if issue.code == "duplicate-seat", !seatChoices.isEmpty {
                                LazyVGrid(columns: [GridItem(.adaptive(minimum: 180), alignment: .leading)], alignment: .leading, spacing: 3) {
                                    ForEach(seatChoices, id: \.slot) { choice in
                                        Button("Use phone \(choice.slot) for seat \(choice.seat)") {
                                            state.chooseFixedSeatOwner(choice)
                                            refreshFixedWorkflow()
                                        }
                                        .controlSize(.small)
                                        .focused($focusedWorkflowControl, equals: "useFixedSeatPhone-\(choice.slot)")
                                        .accessibilityIdentifier("useFixedSeatPhone-\(choice.slot)")
                                    }
                                }
                            }
                        }
                        ForEach(contacts) { issue in
                            let slots = phoneSlots(issue.slots)
                            let count = issue.count == 1 ? "1 contact" : "\(issue.count) contacts"
                            let positions = issue.slots.count == 1 ? ", reported slot " : ", reported slots "
                            let location = slots.isEmpty ? "" : positions + slots
                            let line = issue.title + " · " + count + location + ". " + issue.remedy
                            Text(line)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("fixedWorkflowContact-\(issue.code)")
                        }
                        ForEach(held) { action in
                            if let reason = action.reason {
                                Text("\(action.title) · \(reason)")
                                    .fixedSize(horizontal: false, vertical: true)
                                    .accessibilityIdentifier("fixedWorkflowReason-\(action.id)")
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .font(.callout)
                    .padding(.trailing, 6)
                }
                .scrollIndicators(.visible)
                .frame(height: min(67, CGFloat(held.count + issues.count + contacts.count) * 23))
                .accessibilityIdentifier("fixedWorkflowIssues")
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.regular)
        .padding(7)
        .background(Color.forestInset, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.gray.opacity(0.5)))
        .task {
            while !Task.isCancelled {
                refreshFixedWorkflow()
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            }
        }
        .onChange(of: showPhonePreflight) { _, shown in
            state.isTransportShortcutSuspended = shown || focusedWorkflowControl != nil || showDirectorWorkspace
        }
        .onChange(of: focusedWorkflowControl) { _, focused in
            state.isTransportShortcutSuspended = focused != nil || showPhonePreflight || showDirectorWorkspace
        }
    }

    @ViewBuilder private func startButtons(_ strict: HeldAction, _ subset: HeldAction, _ mac: HeldAction,
                                           shown: ConsoleState.FixedWorkflow?) -> some View {
        workflowButton(strict, help: "Start the Mac and every requested phone, or pause or cancel current playback.") {
            if state.beatStartPending || transport.playing || state.beatScheduledStart != nil {
                if strict.title == "Cancel start" || strict.title == "Pause" { handlePlaybackInput(selection: nil) }
            } else if strict.title == "Play Mac + Flock", let shown {
                handlePlaybackInput(selection: shown.startSelection)
            }
        }
        workflowButton(subset, help: "Start the Mac and only the Ready phones shown for this run.") {
            if let shown { startFlockPlayback(allowReadySubset: true, selection: shown.startSelection) }
        }
        workflowButton(mac, help: "Play the concert mix on the Mac alone.", perform: playMacOnly)
    }

    @ViewBuilder private func prepButtons(_ prepare: HeldAction, _ retry: HeldAction, _ abort: HeldAction) -> some View {
        workflowButton(prepare, help: "Prepare the requested phones at this position without starting.", perform: preparePhones)
        workflowButton(retry, help: "Retry preparation on the affected phones.", perform: retryPhones)
        workflowButton(abort, help: "Cancel silent preparation and keep the seat assignments.", perform: abortPreparation)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            fixedOperatorControls
            let headerLayout = layout.size.width < 1000
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 3))
                : AnyLayout(HStackLayout(alignment: .top, spacing: 12))
            headerLayout {
                Text("Six light-lanes & piano-roll scroll").font(.headline)
                Spacer(minLength: 0)
                HStack(spacing: 8) {
                    HStack(spacing: 8) {
                        Text("Authoritative MusicXML source").font(.caption).foregroundStyle(.secondary)
                        Button("Download active MusicXML source") { exportActiveSource() }
                            .controlSize(.mini)
                            .disabled(transport.document?.activeMusicXMLFilename == nil)
                    }
                    Text(transport.document?.activeMusicXMLFilename ?? "Source unavailable")
                        .font(.caption.monospaced()).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    if let sourceExportMessage {
                        Text(sourceExportMessage).font(.caption).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            if let doc = transport.document {
                let transportFont: CGFloat = layout.size.width < 1700 ? 22 : 28
                let transportLayout = layout.size.width < 1100
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: 3))
                    : AnyLayout(HStackLayout(spacing: 8))
                VStack(spacing: 4) {
                    centeredTransportStatus(position: monitorPosition(doc))
                transportLayout {
                    HStack(spacing: 6) {
                    Button { locateTransport(0) } label: { Image(systemName: "backward.end.fill") }
                        .help("Go to beginning · stops playback").accessibilityLabel("Go to beginning")
                    Button { pauseTransport() } label: { Image(systemName: "pause.fill") }
                        .help("Pause all outputs at the current position").accessibilityLabel("Pause")
                        .disabled(!transport.playing)
                    Button { locateTransport(doc.durationSeconds) } label: { Image(systemName: "forward.end.fill") }
                        .help("Go to end · stops playback").accessibilityLabel("Go to end")
                    }
                    HStack(spacing: 6) {
                    Spacer()
                    SessionDiagnosticsButton()
                    Stepper("Measure \(measure)", value: $measure, in: 1...141)
                        .controlSize(.large).frame(width: layout.size.width < 1700 ? 190 : 230, height: 48)
                    Button("Locate") {
                        viewportStartQuarter = nil
                        transport.pause()
                        if let beat = doc.beats.first(where: { $0.measure == measure }) { transport.seek(beat.seconds) }
                    }.disabled(transport.followingLiveCue || state.beatStartPending)
                    }
                }
                .font(.system(size: transportFont, weight: .semibold))
                .buttonStyle(MainTransportButtonStyle(fontSize: transportFont))
                .frame(height: layout.size.width < 1100 ? 102 : 48)
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Main transport bar")
                }
                .padding(5)
                .background(Color.forestInset, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.gray.opacity(0.5)))
                if !state.fixedFlockSilentDarkSlots.isEmpty {
                    let phones = state.fixedFlockSilentDarkSlots.map(String.init).joined(separator: ", ")
                    Label("Phone(s) \(phones): audio muted and seat lights off. Check the Flock Mixer and assigned seat.",
                          systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .accessibilityIdentifier("fixedFlockOutputsWarning")
                }
                HStack {
                    Picker("Section", selection: $selectedSection) {
                        ForEach(doc.sections) { Text($0.label).tag($0.id) }
                    }.frame(maxWidth: 550)
                    Button("Locate section") {
                        viewportStartQuarter = nil
                        transport.pause()
                        if let section = doc.sections.first(where: { $0.id == selectedSection }) { transport.seek(section.startSeconds) }
                    }.disabled(transport.followingLiveCue || state.beatStartPending)
                    Spacer()
                    Picker("View", selection: $widthInQuarters) {
                        Text("Close · 24 quarters").tag(24.0)
                        Text("Phrase · 48 quarters").tag(48.0)
                        Text("Overview · 96 quarters").tag(96.0)
                        Text("Wide · 128 quarters").tag(128.0)
                        Text("Wide · 256 quarters").tag(256.0)
                    }.frame(width: 250)
                }
                Slider(value: Binding(get: { transport.monitorPosition }, set: { viewportStartQuarter = nil; transport.seek($0) }), in: 0...doc.durationSeconds,
                       onEditingChanged: { editing in if editing { transport.pause() } })
                    .accessibilityLabel("Playback position in seconds")
                    .disabled(transport.followingLiveCue || state.beatStartPending)
                let besideScore = true
                let availableSplitWidth = splitWidth > 0 ? splitWidth : layout.size.width - 28
                let mixerWidth = boundedMixerWidth(draggedMixerWidth ?? availableSplitWidth * mixerWidthFraction, total: availableSplitWidth)
                let scoreLayout = besideScore
                    ? AnyLayout(HStackLayout(alignment: .top, spacing: 10))
                    : AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                scoreLayout {
                timeline(doc).frame(height: layout.timelineHeight).clipped()
                    .overlay(PlaybackGestureSurface(locate: { pixel, width in
                        guard !transport.followingLiveCue, !state.beatStartPending else { return }
                        guard pixel >= 110, width > 110 else { return }
                        transport.pause()
                        let start = visibleStart(doc)
                        viewportStartQuarter = start
                        transport.seek(doc.seconds(atQuarter: start + (pixel - 110) / (width - 110) * widthInQuarters))
                    }, scroll: { delta, width in
                        guard width > 110 else { return }
                        // Browsing changes only the viewport, never the transport or audio.
                        let proposed = visibleStart(doc) - delta / (width - 110) * widthInQuarters
                        viewportStartQuarter = min(doc.quarter(at: doc.durationSeconds), max(doc.quarter(at: 0) - widthInQuarters * 0.2, proposed))
                    }, toggle: {
                        if !state.isTransportShortcutSuspended { togglePlayback() }
                    }, step: { direction in
                        guard !state.isTransportShortcutSuspended, !transport.followingLiveCue, !state.beatStartPending else { return }
                        viewportStartQuarter = nil; transport.step(direction)
                    }))
                    .overlay {
                        GeometryReader { area in
                            let fraction = draggedLaneFraction ?? laneHeightFraction
                            let vertical = ScoreVerticalLayout(height: area.size.height, fraction: fraction)
                            ZStack {
                                Rectangle().fill(Color.gray.opacity(0.55)).frame(height: 1)
                                ConsoleResizeGrip(axis: .vertical)
                            }
                            .frame(height: ConsoleSplitGeometry.handleThickness).frame(maxWidth: .infinity)
                            .contentShape(Rectangle())
                            .onHover { NSCursor.resizeUpDown.set(); if !$0 { NSCursor.arrow.set() } }
                            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named("laneScoreSplit"))
                                .onChanged { value in
                                    if laneDragStart == nil { laneDragStart = vertical.divider }
                                    let proposed = ((laneDragStart ?? vertical.divider) + value.translation.height) / max(1, area.size.height)
                                    draggedLaneFraction = ScoreVerticalLayout(height: area.size.height, fraction: proposed).divider / max(1, area.size.height)
                                }
                                .onEnded { _ in
                                    if let fraction = draggedLaneFraction { laneHeightFraction = fraction }
                                    laneDragStart = nil; draggedLaneFraction = nil
                                })
                            .onTapGesture(count: 2) { laneHeightFraction = ConsoleLayoutPreferences.laneFraction }
                            .accessibilityElement()
                            .accessibilityLabel("Light lanes and piano roll divider")
                            .accessibilityValue("Light lanes \(Int(vertical.divider / max(1, area.size.height) * 100)) percent")
                            .accessibilityAdjustableAction { direction in
                                let delta = direction == .increment ? 20.0 : -20.0
                                laneHeightFraction = ScoreVerticalLayout(height: area.size.height, fraction: (vertical.divider + delta) / max(1, area.size.height)).divider / max(1, area.size.height)
                            }
                            .help("Drag up or down to resize the light lanes and piano roll. Double-click to reset. Resizing applies to this session.")
                            .offset(y: vertical.divider - ConsoleSplitGeometry.handleThickness / 2)
                        }
                        .coordinateSpace(name: "laneScoreSplit")
                    }
                if besideScore {
                    scoreMixerDivider(mixerWidth: mixerWidth, total: availableSplitWidth)
                }
                Group {
                    if besideScore {
                        PairedOutputMixerView(mixer: transport.audition, state: state, referenceClock: transport.visualClock, besideScore: true, outputSelectionAllowed: !transport.playing && !state.beatStartPending, utilities: utilities, director: performanceDirector) { transport.refreshAudio() }
                            .frame(width: mixerWidth + ReferenceVideoPanel.width + 10)
                    } else {
                        PairedOutputMixerView(mixer: transport.audition, state: state, referenceClock: transport.visualClock, outputSelectionAllowed: !transport.playing && !state.beatStartPending, utilities: utilities, director: performanceDirector) { transport.refreshAudio() }
                    }
                }
                }
                .coordinateSpace(name: "scoreMixerSplit")
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { splitWidth = $0 }
                DisclosureGroup("Timing & electronics routing") {
                HStack {
                    Text("Mac audio & playhead delay")
                    Slider(value: Binding(get: { transport.monitorDelayMs }, set: { transport.setMonitorDelay($0) }), in: 0...2000, step: 1)
                        .frame(maxWidth: 240).accessibilityLabel("Mac monitoring delay in milliseconds")
                    TextField("Milliseconds", value: Binding(get: { transport.monitorDelayMs }, set: { transport.setMonitorDelay($0) }), format: .number)
                        .frame(width: 70).textFieldStyle(.roundedBorder)
                    Text("ms")
                    Button("Reset") { transport.setMonitorDelay(0) }
                }.disabled(transport.playing)
                Text("Positive values delay only Mac audio and playback visuals. Set while stopped; saved for next playback. Phone timing and STOP are unchanged.")
                    .font(.caption).foregroundStyle(.secondary)

                DisclosureGroup("Electronics routing · Demon Core") {
                    Text("Seating-chart columns 1–5: Left (20 seats) · 6–10: Stereo (20 seats) · 11–15: Right (20 seats). Choose a singer or approve a seat assignment to resolve each phone. Unassigned phones default Off.")
                        .font(.caption).foregroundStyle(.secondary)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 250))], alignment: .leading) {
                        ForEach(1...DeviceAssignmentRegistry.capacity, id: \.self) { slot in
                            Picker(state.singerLabel(for: slot), selection: Binding(
                                get: { state.electronicsRouteOverrides[String(slot)] ?? "default" },
                                set: { state.setElectronicsRoute($0, for: slot) })) {
                                Text("Seat group · \(state.electronicsRoute(for: slot))").tag("default")
                                Text("Left only").tag("left")
                                Text("Full stereo").tag("stereo")
                                Text("Right only").tag("right")
                                Text("Off").tag("off")
                            }.disabled(state.isArmed)
                        }
                    }
                    Text("Route changes automatically reprepare eligible phones while stopped.")
                        .font(.caption).foregroundStyle(.orange)
                }

                }
            } else { Text(transport.error).foregroundStyle(.orange) }
        }
        .padding(6)
        .background(Color.forestPanel, in: RoundedRectangle(cornerRadius: 16))
        .sheet(isPresented: $showDirectorWorkspace) {
            DirectorWorkspace(transport: transport, tab: $directorTab,
                              measure: $measure, section: $selectedSection, viewWidth: $widthInQuarters,
                              starting: playRequested, strictTitle: strictTitle, strictHold: strictHold, prepareHold: prepareHold,
                              playPause: togglePlayback,
                              preparePhones: preparePhones, locate: locateTransport, export: exportActiveSource,
                              exportMessage: sourceExportMessage)
                .environmentObject(state)
                .onAppear { state.isTransportShortcutSuspended = true }
                .onDisappear { state.isTransportShortcutSuspended = false }
        }
        .task { await transport.audition.load() }
        .task {
            while !Task.isCancelled {
                if state.fixedFlockPreparationActive, !playRequested, !(transport.playing && !transport.followingLiveCue) {
                    state.serviceAvailableEnsemble(position: transport.currentPosition())
                }
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            }
        }
        .onReceive(state.$beatScheduledStart) { start in
            if let start {
                if !transport.followBeatTransport(position: start.position, startAtUnixMs: start.unixMs, attempt: state.fixedPlaybackAttempt) {
                    // Do not leave phones running on an unverified Mac start.
                    Task { @MainActor in await state.stopBeatTransport() }
                }
            } else if transport.followingLiveCue { transport.pause() }
        }
        .onReceive(NotificationCenter.default.publisher(for: ConsoleLayoutPreferences.resetNotification)) { _ in
            mixerWidthFraction = ConsoleLayoutPreferences.mixerFraction
            laneHeightFraction = ConsoleLayoutPreferences.laneFraction
            draggedMixerWidth = nil; draggedLaneFraction = nil
            dividerDragStart = nil; laneDragStart = nil
            widthInQuarters = 256
        }
        .onAppear {
            state.stopLegacyPlayback = { transport.stop() }
            transport.audition.dryPrimers = state.dryPrimerTones; state.localScorePlaying = transport.playing
        }
        .onChange(of: transport.playing) { _, playing in state.localScorePlaying = playing }
        .onChange(of: state.dryPrimerTones) { _, dry in
            transport.audition.dryPrimers = dry
            transport.audition.updateLevels()
        }
        .onChange(of: state.stopGeneration) { _, _ in viewportStartQuarter = nil; transport.stop() }
        .onChange(of: state.isArmed) { _, armed in if armed { transport.pause() } }
        .onReceive(state.$scheduledRehearsalStart) { scheduled in
            guard let scheduled else { return }
            transport.followLiveCue(sectionId: scheduled.eventId, startAtUnixMs: scheduled.unixMs)
        }
        .onDisappear {
            flockStartTask?.cancel()
            state.stopLegacyPlayback = nil
            state.localScorePlaying = false
            transport.pause()
            if state.beatScheduledStart != nil || state.fixedPhoneOutputOutstanding { state.panicAllStop() }
        }
    }

    private func visibleStart(_ doc: MusicalPlaybackDocument) -> Double {
        viewportStartQuarter ?? (doc.quarter(at: transport.monitorPosition) - widthInQuarters * 0.2)
    }

    private func pauseTransport() {
        flockStartTask?.cancel()
        let hadPhoneWork = state.hasBeatTransportWork
        state.cancelPendingBeatStart()
        transport.pause()
        state.localScorePlaying = transport.playing
        if hadPhoneWork { Task { await state.stopBeatTransport() } }
    }
    private func locateTransport(_ seconds: Double) {
        let kind = seconds == 0 ? "transport.stop_requested" : "transport.locate_requested"
        let fields = ["targetScoreSeconds": String(seconds)]
        let pendingAttempt = state.beatStartPending || state.fixedPhoneOutputOutstanding ? state.fixedPlaybackAttempt : nil
        if let attempt = transport.playbackAttempt ?? pendingAttempt {
            PerformanceSessionRecorder.shared.receipt(kind, attempt: attempt, fields: fields)
        } else {
            PerformanceSessionRecorder.shared.record(kind, fields: fields)
        }
        flockStartTask?.cancel()
        let needsPhoneStop = seconds == 0 ? state.hasBeatTransportWork
            : state.beatScheduledStart != nil || state.beatStartPending || state.fixedPhoneOutputOutstanding
        state.cancelPendingBeatStart()
        if seconds == 0 {
            transport.stop()
        } else {
            transport.pause()
            transport.seek(seconds)
        }
        state.localScorePlaying = transport.playing
        viewportStartQuarter = nil
        if needsPhoneStop { Task { await state.stopBeatTransport() } }
    }

    private func playMacOnly() {
        defer { refreshFixedWorkflow() }
        guard !showPhonePreflight, !transport.playing, !transport.followingLiveCue, !playRequested,
              state.fixedWorkflow(position: fixedPosition).macOnlyDisabledReason == nil,
              localOutputIssue() == nil else { return }
        viewportStartQuarter = nil
        transport.play()
        if transport.playing { state.retirePreparationForMacOnly() }
        // Publish local ownership before returning control to pending network tasks.
        state.localScorePlaying = transport.playing
    }

    private func togglePlayback() { handlePlaybackInput(selection: nil) }

    private func handlePlaybackInput(selection: ConsoleState.FixedStartSelection?) {
        guard !showPhonePreflight else { return }
        if !state.beatStartPending && !transport.playing && !playRequested && (state.isArmed || state.isChangingSession || state.panicLatched) {
            PerformanceSessionRecorder.shared.beginAttempt(mode:"ensemble-held",fields:["armed":String(state.isArmed),"changingSession":String(state.isChangingSession),"panic":String(state.panicLatched)])
            PerformanceSessionRecorder.shared.record("transport.held")
        }
        PerformanceSessionRecorder.shared.record("transport.input", fields:["action":"toggle", "pending":String(state.beatStartPending), "playing":String(transport.playing), "requestInProgress":String(playRequested), "armed":String(state.isArmed),"changingSession":String(state.isChangingSession),"panic":String(state.panicLatched)])
        // Acknowledge the actual action synchronously, before any asynchronous flock work.
        // This presentation state never changes transport, cancellation, or readiness policy.
        inputSequence += 1
        let sequence = inputSequence
        inputAcknowledged = true
        cancelAcknowledged = state.beatStartPending
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1200))
            guard inputSequence == sequence else { return }
            inputAcknowledged = false
        }
        if state.beatStartPending || transport.playing || state.beatScheduledStart != nil {
            pauseTransport()
            return
        }
        startFlockPlayback(selection: selection)
    }

    private func startFlockPlayback(allowReadySubset: Bool = false, selection: ConsoleState.FixedStartSelection? = nil) {
        guard !showPhonePreflight, !transport.playing, !playRequested, !state.liveTapOwnsOutputs,
              !state.beatStartPending, !state.isArmed, !state.panicLatched, !state.isChangingSession,
              state.fixedStopRecoverySlots.isEmpty else { return }
        let position = fixedPosition
        guard transport.checkFlockLocalAudio(onHold: { reason in
            state.recordFixedLocalHold(position: position, allowReadySubset: allowReadySubset, reason: reason)
        }), transport.document != nil else { refreshFixedWorkflow(); return }
        let pinned = selection ?? workflow?.startSelection ?? state.fixedWorkflow(position: position).startSelection
        viewportStartQuarter = nil
        if let doc = transport.document, transport.position >= doc.durationSeconds { transport.seek(0) }
        playRequested = true
        flockStartTask = Task { @MainActor in
            defer { playRequested = false; flockStartTask = nil; refreshFixedWorkflow() }
            guard !Task.isCancelled, !state.liveTapOwnsOutputs else { return }
            await state.startBeatTransport(position: position, allowReadySubset: allowReadySubset, selection: pinned)
        }
    }

    private func preparePhones() {
        defer { refreshFixedWorkflow() }
        guard !showPhonePreflight, !transport.playing, !playRequested, transport.document != nil,
              state.fixedWorkflow(position: fixedPosition).prepareDisabledReason == nil else { return }
        if let doc = transport.document, transport.position >= doc.durationSeconds { transport.seek(0) }
        state.requestFixedFlockPreparation(position: fixedPosition)
    }

    private func retryPhones() {
        defer { refreshFixedWorkflow() }
        let position = fixedPosition
        guard !showPhonePreflight, !transport.playing, !playRequested, transport.document != nil,
              state.fixedWorkflow(position: position).retryDisabledReason == nil else { return }
        state.retryFixedPreparation(position: position)
    }

    private func abortPreparation() {
        defer { refreshFixedWorkflow() }
        guard !showPhonePreflight, !transport.playing, !playRequested,
              state.fixedWorkflow(position: fixedPosition).abortDisabledReason == nil else { return }
        state.abortFixedPreparation()
    }

    private var statusHeadline: String {
        if state.panicLatched { return "EMERGENCY STOP" }
        let waiting = state.fixedStopRecoverySlots
        if let first = waiting.first {
            let who = waiting.count == 1 ? "phone \(first)" : "\(waiting.count) phones"
            return state.fixedStopRecoveryInProgress ? "Waiting for Stop · \(who)" : "Stop unconfirmed · \(who)"
        }
        if state.beatStartPending { return state.beatStartPrompt.components(separatedBy: " · spacebar").first ?? state.beatStartPrompt }
        if transport.playing { return transport.followingLiveCue ? "PLAYING" : "PLAYING · MAC ONLY" }
        if state.isChangingSession { return "Updating session…" }
        if state.fixedStopRecoveryInProgress { return "Finishing Stop…" }
        if state.isArmed { return "Start held · legacy show is armed" }
        if playRequested { return cancelAcknowledged ? "Canceling start…" : "Querying flock…" }
        if transport.localStartFailure != nil { return "MAC PLAYBACK HELD" }
        if state.beatStartPrompt != "Press spacebar to play" && state.beatStartPrompt != "Press spacebar to pause" {
            return state.beatStartPrompt
        }
        return transport.monitorPosition > 0.01 ? "PAUSED" : "STOPPED"
    }

    private var statusHint: String {
        if state.panicLatched { return "Recover emergency STOP before playing" }
        let waiting = state.fixedStopRecoverySlots
        if let first = waiting.first {
            if state.fixedStopRecoveryInProgress { return "Waiting for stopped replies from the original phones." }
            return waiting.count == 1 ? state.fixedStopRecoveryRoute(for: first)
                : "Open Phone Preflight for the missing slots. Retry Stop after those phones return."
        }
        if state.beatStartPending { return "Spacebar cancels" }
        if transport.playing { return "Spacebar pauses" }
        if state.isChangingSession { return "Please wait for the session update" }
        if state.fixedStopRecoveryInProgress { return "Completing Stop before another playback can start." }
        if state.isArmed { return "Disarm the legacy show before using this transport" }
        if playRequested { return cancelAcknowledged ? "Start cancellation received" : "Checking participating phones before starting" }
        if let failure = transport.localStartFailure { return failure }
        if state.beatStartPrompt != "Press spacebar to play" && state.beatStartPrompt != "Press spacebar to pause" {
            return state.beatTransportStatus
        }
        return state.fixedFlockPreparationActive
            ? "Choose a playback action above or inspect Phone Preflight"
            : "Prepare Phones or check Play Mac only above"
    }

    private func centeredTransportStatus(position: TransportMonitorPosition) -> some View {
        let hint = (inputAcknowledged ? "Input received · " : "") + statusHint
        return TransportMonitorPanel(
            headline: statusHeadline, hint: hint, acknowledged: inputAcknowledged,
            online: state.ensembleOnlineSlots.count, preparing: state.ensemblePreparingCount,
            ready: state.ensembleReadyCount, attention: state.ensembleAttentionCount,
            position: position, compact: layout.size.width < 1400)
    }

    private func monitorPosition(_ doc: MusicalPlaybackDocument) -> TransportMonitorPosition {
        let seconds = transport.monitorPosition
        let clock = String(format: "%02d:%05.2f", Int(seconds) / 60, seconds.truncatingRemainder(dividingBy: 60))
        let beat = doc.beat(at: seconds)
        let phase = seconds >= doc.scoreEndSeconds ? "FINAL DECAY" : beat == nil ? "OPENING / PREROLL" : "SCORE POSITION"
        return TransportMonitorPosition(measure: beat.map { String($0.measure) } ?? "—",
            beat: beat.map { String($0.beat) } ?? "—", meter: beat?.meter ?? "—", elapsed: clock, phase: phase)
    }

    private func positionLabel(_ doc: MusicalPlaybackDocument) -> String {
        let clock = String(format: "%02d:%05.2f", Int(transport.monitorPosition) / 60, transport.monitorPosition.truncatingRemainder(dividingBy: 60))
        if transport.monitorPosition >= doc.scoreEndSeconds { return "Final decay · \(clock)" }
        guard let beat = doc.beat(at: transport.monitorPosition) else { return "Opening / preroll · \(clock)" }
        return "M\(beat.measure) · beat \(beat.beat) · \(beat.meter)   \(clock)"
    }

    private func timeline(_ doc: MusicalPlaybackDocument) -> some View {
        Group {
            if let geometry = transport.geometry {
                ScoreTimelineView(geometry: geometry, clock: transport.visualClock,
                                  widthInQuarters: widthInQuarters, viewportStartQuarter: viewportStartQuarter,
                                  laneFraction: draggedLaneFraction ?? laneHeightFraction)
                    .equatable()
            }
        }
        .accessibilityLabel("Six beat-aligned light piano rolls above a scrolling treble and bass MIDI reduction")
    }
}


// Presentation only: these views never own a clock or issue transport/network actions.
struct TransportMonitorPosition {
    let measure: String
    let beat: String
    let meter: String
    let elapsed: String
    let phase: String
}

struct TransportMonitorPanel: View {
    let headline: String
    let hint: String
    let acknowledged: Bool
    let online: Int
    let preparing: Int
    let ready: Int
    let attention: Int
    let position: TransportMonitorPosition
    var compact = false
    private let wingWidth: CGFloat = 420
    private var mint: Color { Color(.sRGB, red: 0, green: 1, blue: 204/255, opacity: 1) }
    private var cyan: Color { Color(.sRGB, red: 168/255, green: 241/255, blue: 241/255, opacity: 1) }
    // Brand identity order, independent of the functional voice-part legend order.
    private let signatureColors: [Color] = [
        Color(.sRGB, red: 1, green: 0, blue: 119/255, opacity: 1),
        Color(.sRGB, red: 1, green: 176/255, blue: 202/255, opacity: 1),
        Color(.sRGB, red: 0, green: 1, blue: 204/255, opacity: 1),
        Color(.sRGB, red: 168/255, green: 241/255, blue: 241/255, opacity: 1),
        Color(.sRGB, red: 172/255, green: 107/255, blue: 241/255, opacity: 1),
        Color(.sRGB, red: 83/255, green: 0, blue: 241/255, opacity: 1)
    ]

    private func badge(_ label: String, count: Int, icon: String, activeColor: Color) -> some View {
        let color: Color = count > 0 ? activeColor : .gray
        return VStack(spacing: 4) {
            HStack(spacing: 5) {
                Image(systemName: icon).font(.system(size: 11, weight: .semibold))
                Text(String(count)).font(.system(size: 25, weight: .semibold, design: .monospaced))
            }.foregroundStyle(count > 0 ? color : Color.white.opacity(0.55))
            Text(label).font(.system(size: 10, weight: .bold)).tracking(0.6).foregroundStyle(.white.opacity(0.85))
        }
        .frame(width: 98, height: 72)
        .background(color.opacity(count > 0 ? 0.10 : 0.025), in: RoundedRectangle(cornerRadius: 7))
        .overlay(RoundedRectangle(cornerRadius: 7).stroke(color.opacity(count > 0 ? 0.75 : 0.35), lineWidth: 1))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label.lowercased())
        .accessibilityValue(String(count))
    }

    private var badges: some View {
        HStack(spacing: 8) {
            badge("ONLINE", count: online, icon: "antenna.radiowaves.left.and.right", activeColor: cyan)
            badge("PREPARING", count: preparing, icon: "hourglass", activeColor: .yellow)
            badge("READY", count: ready, icon: "checkmark.circle", activeColor: mint)
            badge("ATTENTION", count: attention, icon: "exclamationmark.triangle", activeColor: .orange)
        }.frame(width: wingWidth)
    }

    private func readout(_ label: String, value: String, width: CGFloat, large: Bool = false) -> some View {
        VStack(alignment: .center, spacing: 3) {
            Text(label).font(.system(size: 9, weight: .bold)).tracking(1.1).foregroundStyle(.white.opacity(0.65))
            Text(value).font(.system(size: large ? 28 : 26, weight: .medium, design: .monospaced))
                .monospacedDigit().foregroundStyle(.white).lineLimit(1)
        }.frame(width: width)
    }

    private var positionDisplay: some View {
        VStack(spacing: 7) {
            Text(position.phase).font(.system(size: 9, weight: .bold)).tracking(1.8).foregroundStyle(cyan)
            HStack(spacing: 0) {
                readout("MEASURE", value: position.measure, width: 76)
                Rectangle().fill(.white.opacity(0.15)).frame(width: 1, height: 35)
                readout("BEAT", value: position.beat, width: 54)
                Rectangle().fill(.white.opacity(0.15)).frame(width: 1, height: 35)
                readout("METER", value: position.meter, width: 70)
                Rectangle().fill(.white.opacity(0.15)).frame(width: 1, height: 35)
                readout("ELAPSED", value: position.elapsed, width: 178, large: true)
            }
        }
        .frame(width: wingWidth, height: 82)
        .background(Color.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 5))
        .overlay(RoundedRectangle(cornerRadius: 5).stroke(cyan.opacity(0.5), lineWidth: 1))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Score position")
        .accessibilityValue("\(position.phase). Measure \(position.measure), beat \(position.beat), meter \(position.meter), elapsed \(position.elapsed)")
    }

    private var status: some View {
        VStack(spacing: 5) {
            HStack(spacing: 2) {
                ForEach(signatureColors.indices, id: \.self) { index in
                    Rectangle().fill(signatureColors[index]).frame(width: 12, height: 3)
                }
            }.accessibilityHidden(true)
            HStack(spacing: 8) {
                Image(systemName: acknowledged ? "checkmark.circle.fill" : "waveform")
                    .foregroundStyle(acknowledged ? mint : .white.opacity(0.8))
                Text(headline).font(.system(size: 27, weight: .bold, design: .rounded))
            }
            .multilineTextAlignment(.center)
            Text(hint).font(.system(size: 13, weight: .medium)).lineLimit(2).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Transport status")
        .accessibilityValue(headline + ". " + hint)
    }

    var body: some View {
        Group {
            if compact {
                VStack(spacing: 8) {
                    status
                    HStack(spacing: 16) { badges; positionDisplay }.frame(maxWidth: .infinity)
                }
            } else {
                HStack(spacing: 16) { badges; status; positionDisplay }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .frame(maxWidth: .infinity, minHeight: compact ? 166 : 104)
        .background(Color(red: 12/255, green: 7/255, blue: 12/255), in: RoundedRectangle(cornerRadius: 9))
        .background(acknowledged ? mint.opacity(0.10) : .clear)
        .overlay(RoundedRectangle(cornerRadius: 9).stroke(acknowledged ? mint : .white.opacity(0.25), lineWidth: acknowledged ? 2 : 1))
        .overlay(alignment: .top) {
            if acknowledged { Capsule().fill(mint).frame(width: 140, height: 3).accessibilityHidden(true) }
        }
    }
}

private struct FixedPhonePreflightDetail: View {
    @EnvironmentObject var state: ConsoleState

    var body: some View { FixedPhonePreflightPanel(state: state) }
}

private struct FixedPhonePreflightPanel: View {
    let state: ConsoleState
    private struct PhoneRow: Identifiable {
        let phone: ConsoleState.FixedPreflightRow
        let owner: String?
        let target: ConsoleState.FixedSeatClaimTarget?
        let canChoose: Bool
        var id: Int { phone.id }
    }
    @State private var rows: [PhoneRow] = []
    @State private var goReceipts: [ConsoleState.FixedGoReceipt] = []
    @State private var goTime: Date?
    @State private var stopRecovery: [Int: String] = [:]

    // Rendering one human-readable table for every incoming packet can
    // delay clock callbacks. Transport decisions always consult live state.
    private func refresh() {
        rows = state.fixedPreflightRows.map { phone in
            let target = state.fixedSeatClaimTarget(phone.id)
            return PhoneRow(phone: phone, owner: state.fixedSeatOwnershipDetail(phone.id),
                           target: target, canChoose: target.map(state.canChooseFixedSeatOwner) ?? false)
        }
        goReceipts = state.fixedGoReceipts
        goTime = state.fixedGoReceiptTime
        stopRecovery = Dictionary(uniqueKeysWithValues: state.fixedStopRecoverySlots.map {
            ($0, state.fixedStopRecoveryRoute(for: $0))
        })
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text("Phone Preflight").font(.headline)
                Button("Resend Singer Names") { Task { await state.resendSingerRoster() } }
                    .disabled(!state.canResendSingerRoster)
                if !state.singerRosterResendStatus.isEmpty {
                    Text(state.singerRosterResendStatus).font(.caption).foregroundStyle(.secondary)
                }
                if !stopRecovery.isEmpty {
                    Text("Waiting for Stop confirmation").font(.headline)
                    ForEach(stopRecovery.keys.sorted(), id: \.self) { slot in
                        Text("Phone \(slot) · \(stopRecovery[slot] ?? "")")
                    }
                }
                Text("Prepare while stopped. Ready means the current phone accepted Prepare and the mix; it does not prove sound or light.")
                    .font(.caption).foregroundStyle(.secondary)
                if rows.isEmpty {
                    Text("No phone hello received. Check Wi-Fi on the phone, open the singer app, then refresh Performance Network.")
                        .foregroundStyle(.secondary)
                }
                ForEach(rows) { snapshot in
                    let row = snapshot.phone
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text("Phone \(row.id) · \(row.seat)").fontWeight(.medium)
                            Spacer()
                            Text(row.phase).foregroundStyle(row.ready ? Color.green : Color.secondary)
                        }
                        Text(row.detail).font(.caption).foregroundStyle(.secondary)
                        if let ownership = snapshot.owner {
                            Text(ownership).font(.caption).foregroundStyle(.secondary)
                        }
                        if let target = snapshot.target {
                            Button("Use this phone for seat \(target.seat)") {
                                state.chooseFixedSeatOwner(target)
                                refresh()
                            }
                            .accessibilityIdentifier("useFixedSeatPhone-\(row.id)")
                            .help("Assigns this musical seat to this phone. It must prepare again before Play.")
                            .disabled(!snapshot.canChoose)
                        }
                        if let hello = row.lastHello {
                            let time = hello.formatted(date: .omitted, time: .standard)
                            if let calibration = row.lastCalibration {
                                Text("Last hello \(time) · Clock calibrated \(calibration.formatted(date: .omitted, time: .standard))")
                                    .font(.caption.monospacedDigit())
                            } else {
                                Text("Last hello \(time) · No current clock calibration")
                                    .font(.caption.monospacedDigit())
                            }
                        }
                    }
                    Divider()
                }
                Text("Last Go attempt").font(.headline)
                Text("Go accepted means the phone scheduled its cues, not that it physically played or flashed. Receipts are retained after Stop.")
                    .font(.caption).foregroundStyle(.secondary)
                if let date = goTime {
                    Text(date.formatted(date: .omitted, time: .standard)).monospacedDigit()
                } else {
                    Text("No Go commands sent yet.").foregroundStyle(.secondary)
                }
                ForEach(goReceipts) { row in
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Phone \(row.id) · \(row.seat)").fontWeight(.medium)
                        Text(row.status).font(.caption)
                    }
                }
            }
            .padding(14)
        }
        .frame(width: 500, height: 380)
        .task {
            while !Task.isCancelled {
                refresh()
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            }
        }
    }
}

/// A director workspace shares the existing transport; it never creates another playback engine.
private struct DirectorWorkspace: View {
    @EnvironmentObject var state: ConsoleState
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var transport: MusicalPlayback
    @Binding var tab: Int
    @Binding var measure: Int
    @Binding var section: Int
    @Binding var viewWidth: Double
    let starting: Bool
    let strictTitle: String
    let strictHold: String?
    let prepareHold: String?
    let playPause: () -> Void
    let preparePhones: () -> Void
    let locate: (Double) -> Void
    let export: () -> Void
    let exportMessage: String?
    @AppStorage("directorWidthFraction") private var workspaceWidth = 0.4
    @AppStorage("directorHeightFraction") private var workspaceHeight = 0.55
    @State private var resizeStart: CGSize?
    @State private var liveSize: CGSize?

    @AppStorage("directorRehearsalNotes") private var notes = ""
    @State private var sourceLines: [String] = []
    @State private var sourceQuery = ""
    @State private var sourceStatus = "Not checked"

    private var sourceExcerpt: String {
        let matches = sourceQuery.isEmpty ? sourceLines : sourceLines.filter { $0.localizedCaseInsensitiveContains(sourceQuery) }
        return matches.prefix(200).joined(separator: "\n")
    }

    private func verifySource() {
        do {
            guard let doc = transport.document else { return }
            let data = try doc.activeMusicXMLData()
            guard let text = String(data: data, encoding: .utf8) else { throw CocoaError(.fileReadInapplicableStringEncoding) }
            sourceLines = text.components(separatedBy: .newlines)
            sourceStatus = "Verified · active source matches its SHA-256 fingerprint · \(data.count.formatted()) bytes"
        } catch {
            sourceLines = []
            sourceStatus = "Source verification failed: \(error.localizedDescription)"
        }
    }

    var body: some View {
        let screen = NSApp.keyWindow?.screen?.visibleFrame.size ?? NSScreen.main?.visibleFrame.size ?? CGSize(width: 1200, height: 900)
        let maximum = CGSize(width: max(320, screen.width - 80), height: max(300, screen.height - 100))
        let width = min(maximum.width, max(min(680, maximum.width), liveSize?.width ?? screen.width * workspaceWidth))
        let height = min(maximum.height, max(min(420, maximum.height), liveSize?.height ?? screen.height * workspaceHeight))
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Director workspace", systemImage: "person.crop.rectangle.fill").font(.title2.bold())
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            HStack {
                Text(starting ? "STARTING" : transport.playing ? "PLAYING" : "STOPPED / PAUSED").font(.caption.bold())
                Text(String(format: "%02d:%05.2f", Int(transport.monitorPosition) / 60, transport.monitorPosition.truncatingRemainder(dividingBy: 60))).monospacedDigit()
                Spacer()
                Text("\(state.ensembleReadyCount) ready · \(state.ensembleOnlineSlots.count) online").font(.caption)
                Button("STOP ALL") { transport.stop(); state.panicAllStop() }.tint(.red)
            }
            Picker("Director workspace", selection: $tab) {
                Text("Rehearsal").tag(0)
                Text("MusicXML").tag(1)
                Text("Settings").tag(2)
            }.pickerStyle(.segmented)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if tab == 0 { rehearsal }
                    else if tab == 1 { source }
                    else { settings }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(4)
            }
        }
        .padding(20)
        .frame(width: width, height: height)
        .overlay(alignment: .bottomTrailing) {
            ConsoleResizeGrip(axis: .vertical, diagonal: true)
                .padding(8).contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named("directorResize"))
                    .onChanged { value in
                        if resizeStart == nil { resizeStart = CGSize(width: width, height: height) }
                        liveSize = CGSize(width: min(maximum.width, max(min(680, maximum.width), (resizeStart?.width ?? width) + value.translation.width)),
                                          height: min(maximum.height, max(min(420, maximum.height), (resizeStart?.height ?? height) + value.translation.height)))
                    }
                    .onEnded { _ in
                        if let liveSize { workspaceWidth = liveSize.width / screen.width; workspaceHeight = liveSize.height / screen.height }
                        resizeStart = nil; liveSize = nil
                    })
                .onTapGesture(count: 2) { workspaceWidth = 0.4; workspaceHeight = 0.55 }
                .accessibilityElement()
                .accessibilityLabel("Director workspace size")
                .accessibilityValue("\(Int(width)) by \(Int(height)) points")
                .accessibilityAdjustableAction { direction in
                    let delta: CGFloat = direction == .increment ? 40 : -40
                    workspaceWidth = min(maximum.width, max(min(680, maximum.width), width + delta)) / screen.width
                    workspaceHeight = min(maximum.height, max(min(420, maximum.height), height + delta)) / screen.height
                }
                .help("Drag diagonally to resize the Director workspace. Double-click to reset. Size is saved.")
        }
        .coordinateSpace(name: "directorResize")
        .background(Color.forestCanvas)
    }

    private var rehearsal: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Rehearsal navigation").font(.headline)
            HStack {
                Button("Prepare Phones", action: preparePhones)
                    .disabled(prepareHold != nil)
                    .help(prepareHold ?? "Prepare the requested phones at the current score position.")
                Button(strictTitle, action: playPause)
                    .disabled(strictHold != nil)
                    .help(strictHold ?? "Control the full fixed-tempo ensemble.")
                Button("Return to beginning") { locate(0) }.disabled(starting || state.isArmed || state.isChangingSession)
                if state.panicLatched {
                    Button("Recover emergency STOP") { state.recoverWithFreshSession() }.disabled(state.isChangingSession)
                }
            }
            if let doc = transport.document {
                HStack {
                    Stepper("Measure \(measure)", value: $measure, in: 1...(doc.beats.map(\.measure).max() ?? 141))
                    Button("Locate measure") {
                        if let beat = doc.beats.first(where: { $0.measure == measure }) { locate(beat.seconds) }
                    }.disabled(starting || state.isArmed || state.isChangingSession)
                }
                HStack {
                    Picker("Section", selection: $section) {
                        ForEach(doc.sections) { Text($0.label).tag($0.id) }
                    }
                    Button("Locate section") {
                        if let target = doc.sections.first(where: { $0.id == section }) { locate(target.startSeconds) }
                    }.disabled(starting || state.isArmed || state.isChangingSession)
                }
            }
            Text("Locating stops the ensemble and places the shared playhead at your rehearsal point.").font(.caption).foregroundStyle(.secondary)
            Divider()
            Text("Director’s rehearsal notes").font(.headline)
            TextEditor(text: $notes).font(.body).frame(minHeight: 180)
                .accessibilityLabel("Director rehearsal notes")
            Text("Saved on this Mac. Notes do not alter the score or singer assignments.").font(.caption).foregroundStyle(.secondary)
        }
    }

    private var source: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Active MusicXML · musical source of truth").font(.headline)
            Text(transport.document?.activeMusicXMLFilename ?? "Source unavailable")
                .font(.body.monospaced()).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            if let doc = transport.document {
                Text("\(Set(doc.beats.map(\.measure)).count) measures · \(doc.lanes.count) light lanes · \(doc.sections.count) rehearsal sections")
                Text(doc.sources?["canonicalScore"]?.sha256 ?? "No source fingerprint")
                    .font(.caption.monospaced()).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button("Verify & inspect source", action: verifySource)
                Button("Download active MusicXML source", action: export)
                    .disabled(transport.document?.activeMusicXMLFilename == nil)
            }
            Text(sourceStatus).font(.caption).textSelection(.enabled)
            if let exportMessage { Text(exportMessage).font(.caption) }
            Text("Read-only active source. Export a copy for score editing; revised scores require validation before activation in the performance system.")
                .font(.caption).foregroundStyle(.secondary)
            TextField("Search source text, part names, or measure tags", text: $sourceQuery)
                .textFieldStyle(.roundedBorder).disabled(sourceLines.isEmpty)
            ScrollView([.horizontal, .vertical]) {
                Text(sourceExcerpt.isEmpty ? (sourceLines.isEmpty ? "Verify the source to inspect it here." : "No matching source lines.") : sourceExcerpt)
                    .font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
            }.defaultScrollAnchor(.topLeading).frame(height: 220).padding(8).background(Color.forestInset, in: RoundedRectangle(cornerRadius: 6))
            Text("Inspector shows the first 200 matching lines; download includes the complete source.").font(.caption2).foregroundStyle(.secondary)
        }
    }

    private var settings: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Score view").font(.headline)
            Picker("Visible score span", selection: $viewWidth) {
                Text("Close · 24 quarters").tag(24.0)
                Text("Phrase · 48 quarters").tag(48.0)
                Text("Overview · 96 quarters").tag(96.0)
                Text("Wide · 128 quarters").tag(128.0)
                Text("Wide · 256 quarters").tag(256.0)
            }
            Text("Updates the main piano-roll view immediately.").font(.caption).foregroundStyle(.secondary)
            Divider()
            Text("Mac monitoring alignment").font(.headline)
            HStack {
                Slider(value: Binding(get: { transport.monitorDelayMs }, set: { transport.setMonitorDelay($0) }), in: 0...2000, step: 1)
                    .accessibilityLabel("Mac monitoring delay in milliseconds")
                Text("\(Int(transport.monitorDelayMs)) ms").monospacedDigit().frame(width: 80)
                Button("Reset") { transport.setMonitorDelay(0) }
            }.disabled(transport.playing || starting)
            Text("Delays Mac audio and score visuals. Adjust while stopped; phone timing stays unchanged.").font(.caption).foregroundStyle(.secondary)
            Divider()
            Text("Primer options").font(.headline)
            Toggle("Enable primer triggers", isOn: $state.primerPlaybackEnabled)
            Toggle("Monitor phone primers on this Mac", isOn: $state.macAudioMonitoring)
            Toggle("Use dry primer bank", isOn: $state.dryPrimerTones)
            Text("Normal bank is used when dry is off. These controls share the main console’s settings.").font(.caption).foregroundStyle(.secondary)
        }
    }
}

/// Explicit 48pt hit areas double the previous 24pt main transport row.
private struct MainTransportButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    let fontSize: CGFloat
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: fontSize, weight: .semibold))
            .lineLimit(1).minimumScaleFactor(0.75)
            .padding(.horizontal, 10)
            .frame(minWidth: 42, minHeight: 48, maxHeight: 48)
            .foregroundStyle(.tint)
            .background(Color.forestRaised.opacity(configuration.isPressed ? 0.55 : 1), in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.consoleSilver.opacity(configuration.isPressed ? 0.7 : 0.18)))
            .opacity(enabled ? 1 : 0.4)
            .contentShape(RoundedRectangle(cornerRadius: 6))
    }
}
