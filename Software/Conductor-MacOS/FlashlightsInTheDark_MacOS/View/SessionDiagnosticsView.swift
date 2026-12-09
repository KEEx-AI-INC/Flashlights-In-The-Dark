import SwiftUI
import AppKit

struct SessionDiagnosticsView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var health = PerformanceSessionRecorder.shared.health
    @State private var summary = "Waiting for the first buffered write…"
    @State private var exportStatus = ""
    @State private var refreshing = false
    private let poll = Timer.publish(every: 2, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Local performance sessions").font(.title2.bold())
                Spacer()
                Button("Done") { dismiss() }
            }
            Text("Automatic · offline · pseudonymous devices · no upload").foregroundStyle(.secondary)
            HStack(spacing: 20) {
                Text("\(health.written) written")
                Text("\(health.queued) queued")
                Text("\(health.dropped) detail drops").foregroundStyle(health.dropped > 0 ? .orange : .secondary)
                Text("\(health.receiptDrops) receipt drops").foregroundStyle(health.receiptDrops > 0 ? .orange : .secondary)
                Text("\(health.windowDrops) timeline drops").foregroundStyle(health.windowDrops > 0 ? .orange : .secondary)
                Text("\(health.rotations) rotations")
            }.monospacedDigit()
            if let error = health.error { Text(error).foregroundStyle(.orange).textSelection(.enabled) }
            Text("Export the session folder for the most recent 64 Play receipts, up to 24 hours of per-minute phone and network observations, and up to 64 MiB of recent detailed events. The controller keeps six sessions.")
                .font(.callout)
            Text("Timing is controller-observed or device-reported. Network RTT is not audio latency; physical sound/light onset is unavailable.")
                .font(.callout).foregroundStyle(.secondary)
            HStack {
                Button("Reveal current session") { NSWorkspace.shared.activateFileViewerSelecting([health.folder]) }
                Button("Browse all sessions") { NSWorkspace.shared.open(PerformanceSessionRecorder.shared.root) }
                Button("Export session folder…") { exportSession() }
                Button("Refresh summary") { refresh() }
            }
            if !exportStatus.isEmpty { Text(exportStatus).font(.caption) }
            ScrollView([.horizontal, .vertical]) {
                Text(summary).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .topLeading).padding(12)
            }.background(.black.opacity(0.2), in: RoundedRectangle(cornerRadius: 8))
        }.padding(20).frame(minWidth: 800, minHeight: 580)
            .onAppear { refresh() }
            .onReceive(poll) { _ in health = PerformanceSessionRecorder.shared.health }
    }
    private func refresh() {
        guard !refreshing else { return }; refreshing = true
        let folder = health.folder
        PerformanceSessionRecorder.shared.flush {
            let url = folder.appendingPathComponent("summary.json")
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            let text = size <= 1024 * 1024 ? (try? String(contentsOf: url, encoding: .utf8)) : nil
            Task { @MainActor in
                health = PerformanceSessionRecorder.shared.health
                summary = text ?? "Summary unavailable; inspect the recording status above."
                refreshing = false
            }
        }
    }
    private func exportSession() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false; panel.prompt = "Export here"
        panel.begin { response in
            guard response == .OK, let parent = panel.url else { return }
            let scoped = parent.startAccessingSecurityScopedResource()
            let destination = parent.appendingPathComponent("session-export-\(UUID().uuidString)")
            exportStatus = "Exporting a consistent snapshot…"
            PerformanceSessionRecorder.shared.export(to: destination) { error in
                if scoped { parent.stopAccessingSecurityScopedResource() }
                Task { @MainActor in exportStatus = error ?? "Exported local session folder." }
            }
        }
    }
}

struct SessionDiagnosticsButton: View {
    @State private var shown = false
    @State private var health = PerformanceSessionRecorder.shared.health
    private let poll = Timer.publish(every: 2, on: .main, in: .common).autoconnect()
    var body: some View {
        Button { shown = true } label: {
            Label(health.error != nil || health.dropped > 0 || health.receiptDrops > 0 || health.windowDrops > 0 ? "Session logs · incomplete" : "Session logs", systemImage: health.error != nil || health.dropped > 0 || health.receiptDrops > 0 || health.windowDrops > 0 ? "exclamationmark.triangle" : "list.bullet.rectangle")
        }
        .help("Automatic local session recording, technical diagnostics and export")
        .sheet(isPresented: $shown) { SessionDiagnosticsView() }
        .onReceive(poll) { _ in health = PerformanceSessionRecorder.shared.health }
    }
}
