import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct DiagnosticsSheetView: View {
    let engine: CaptureEngine
    let settings: SettingsModel
    @Environment(\.dismiss) private var dismiss

    @State private var includeDeviceNames = false
    @State private var snapshot: DiagnosticsReportBuilder.Snapshot?
    @State private var recentLogs: [String] = []
    @State private var isLoadingLogs = true
    @State private var copiedFeedback = false

    private var reportText: String {
        guard let snapshot else { return "Collecting diagnostics…" }
        return DiagnosticsReportBuilder.render(
            snapshot: snapshot,
            recentLogs: recentLogs,
            includeDeviceNames: includeDeviceNames
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Diagnostics Report")
                        .font(.headline)
                    Text("Review the scrubbed report below before copying or saving. Nothing is sent automatically.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if isLoadingLogs {
                    ProgressView()
                        .controlSize(.small)
                }
            }

            Toggle("Include device names", isOn: $includeDeviceNames)
                .toggleStyle(.checkbox)
                .help("By default, device names are masked to connection type and USB vendor/product IDs.")

            ScrollView([.vertical, .horizontal]) {
                Text(reportText)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
            }
            .frame(minWidth: 560, minHeight: 340, maxHeight: 460)
            .background(.black.opacity(0.22), in: RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(.primary.opacity(0.12), lineWidth: 1)
            )

            HStack {
                if copiedFeedback {
                    Label("Copied to clipboard", systemImage: "checkmark.circle.fill")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.green)
                }
                Spacer()
                Button("Close") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button("Save…") {
                    saveReport()
                }
                .disabled(snapshot == nil || isLoadingLogs)

                Button("Copy") {
                    if DiagnosticsReportBuilder.copyToPasteboard(reportText) {
                        copiedFeedback = true
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(snapshot == nil || isLoadingLogs)
            }
        }
        .padding(18)
        .frame(width: 640)
        .task {
            snapshot = DiagnosticsReportBuilder.makeSnapshot(engine: engine, settings: settings)
            let logs = await Task.detached(priority: .utility) {
                DiagnosticsReportBuilder.fetchRecentLogs()
            }.value
            recentLogs = logs
            isLoadingLogs = false
        }
    }

    private func saveReport() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        panel.nameFieldStringValue = "prism-diagnostics.md"
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            let text = reportText
            try? text.write(to: url, atomically: true, encoding: .utf8)
        }
    }
}
