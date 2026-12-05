import Charts
import SwiftData
import SwiftUI
import UniformTypeIdentifiers

struct HistoryView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.modelContext) private var context
    @Query(sort: \TestRun.timestamp, order: .reverse) private var runs: [TestRun]
    @State private var exporting = false
    @State private var exportError: String?

    var body: some View {
        VStack(spacing: 12) {
            if let warning = model.storageWarning ?? exportError {
                Text(warning).font(.caption).foregroundStyle(.red)
            }
            if runs.isEmpty {
                ContentUnavailableView("No tests yet", systemImage: "chart.xyaxis.line")
            } else {
                sparkline
                List {
                    ForEach(runs) { row($0) }
                        .onDelete { offsets in offsets.forEach { context.delete(runs[$0]) } }
                }
                .listStyle(.inset)
                HStack {
                    Button("Copy CSV") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(TestRun.csv(runs), forType: .string)
                    }
                    Button("Export CSV…") { exporting = true }
                    Spacer()
                    Button("Clear", role: .destructive) { runs.forEach { context.delete($0) } }
                }
            }
        }
        .padding(16)
        .frame(maxHeight: .infinity, alignment: .top)
        .fileExporter(isPresented: $exporting, document: CSVDocument(text: TestRun.csv(runs)),
                      contentType: .commaSeparatedText, defaultFilename: "lanspeed-history") { result in
            if case .failure(let error) = result { exportError = error.localizedDescription }
        }
    }

    /// Download trend where there is throughput, otherwise idle ping.
    private var sparkline: some View {
        let throughput = runs.reversed().compactMap(\.downloadMbps)
        let values = throughput.isEmpty ? runs.reversed().compactMap(\.idlePingMs) : throughput
        return VStack(alignment: .leading) {
            Text(throughput.isEmpty ? "Idle ping trend (ms)" : "Download trend (Mbps)")
                .font(.caption).foregroundStyle(.secondary)
            Chart(Array(values.suffix(30).enumerated()), id: \.offset) { point in
                LineMark(x: .value("Run", point.offset), y: .value("Value", point.element))
                PointMark(x: .value("Run", point.offset), y: .value("Value", point.element)).symbolSize(12)
            }
            .chartXAxis(.hidden)
            .frame(height: 80)
        }
    }

    private func row(_ run: TestRun) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(run.timestamp, format: .dateTime.day().month().hour().minute()).font(.headline)
                Spacer()
                Text("↓ \(format(run.downloadMbps))  ↑ \(format(run.uploadMbps)) Mbps").monospacedDigit()
            }
            Text("\(run.interfaceName) → \(run.target)").font(.caption).foregroundStyle(.secondary)
            Text("Ping \(format(run.idlePingMs)) ms, loaded ↓ \(format(run.loadedDownPingMs)) ↑ \(format(run.loadedUpPingMs)), jitter \(format(run.jitterMs)), loss \(format(run.lossPercent))%")
                .font(.caption2).foregroundStyle(.secondary)
        }
    }
}

struct CSVDocument: FileDocument {
    static let readableContentTypes: [UTType] = [.commaSeparatedText]
    var text: String

    init(text: String) { self.text = text }

    init(configuration: ReadConfiguration) throws {
        text = String(decoding: configuration.file.regularFileContents ?? Data(), as: UTF8.self)
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }
}
