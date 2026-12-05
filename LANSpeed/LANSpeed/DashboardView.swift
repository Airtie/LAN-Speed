import Charts
import SwiftUI

struct DashboardView: View {
    @Environment(AppModel.self) private var model

    private var isGateway: Bool { model.choice == .gateway }

    var body: some View {
        VStack(spacing: 12) {
            header
            targetPicker
            gauge
            HStack {
                readout("Download", model.report.download, "arrow.down.circle.fill")
                readout("Upload", model.report.upload, "arrow.up.circle.fill")
            }
            if isGateway {
                Text(model.report.offeredLoad.map { "Offered load to router: \(format($0)) Mbps (not throughput)" }
                     ?? "A router test measures responsiveness only. Pick a Mac for Mbps.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let error = model.errorMessage {
                Text(error).font(.caption).foregroundStyle(.red).multilineTextAlignment(.center)
            }
            telemetry
            Button { model.toggleTest() } label: {
                Text(model.isRunning ? "Stop" : "Start Test").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)
        }
        .padding(16)
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private var header: some View {
        let info = model.network.info
        return HStack {
            Image(systemName: info.kind.hasPrefix("Wi-Fi") ? "wifi" : "cable.connector")
                .font(.title2).foregroundStyle(.tint)
            VStack(alignment: .leading) {
                Text(info.ssid.map { "\(info.kind) · \($0)" } ?? info.kind).font(.headline)
                Text("IP \(info.localIP ?? "-")   Router \(info.gateway ?? "-")")
                    .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
            Spacer()
            if info.kind.hasPrefix("Wi-Fi"), info.ssid == nil {
                Button("Show name") { model.network.requestNetworkName() }
                    .controlSize(.small)
                    .help("macOS requires Location permission to read the Wi-Fi name.")
            }
            Button { model.network.refresh() } label: { Image(systemName: "arrow.clockwise") }
                .buttonStyle(.borderless)
                .accessibilityLabel("Refresh network details")
        }
    }

    private var targetPicker: some View {
        @Bindable var model = model
        return HStack {
            Picker("Target", selection: $model.choice) {
                Text("Router (gateway)").tag(TargetChoice.gateway)
                ForEach(model.network.peers, id: \.self) { Text($0).tag(TargetChoice.peer($0)) }
                Text("Custom IP:Port").tag(TargetChoice.custom)
            }
            if model.choice == .custom {
                TextField("192.168.1.20:8080", text: $model.customAddress).textFieldStyle(.roundedBorder)
            }
        }
        .disabled(model.isRunning)
    }

    private var gauge: some View {
        // Log scale so 50 Mbps and 5 Gbps are both readable.
        let fraction = min(1, log10(1 + model.liveMbps) / log10(10_001))
        return ZStack {
            Circle().trim(from: 0, to: 0.75)
                .stroke(.quaternary, style: StrokeStyle(lineWidth: 14, lineCap: .round))
                .rotationEffect(.degrees(135))
            Circle().trim(from: 0, to: 0.75 * fraction)
                .stroke(.tint, style: StrokeStyle(lineWidth: 14, lineCap: .round))
                .rotationEffect(.degrees(135))
                .animation(.smooth(duration: 0.25), value: fraction)
            VStack(spacing: 2) {
                Text(format(model.liveMbps))
                    .font(.system(size: 40, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .contentTransition(.numericText())
                Text("Mbps").font(.caption).foregroundStyle(.secondary)
                Text(model.phase.rawValue).font(.caption2).foregroundStyle(.secondary)
                Chart(Array(model.curve.enumerated()), id: \.offset) { sample in
                    LineMark(x: .value("Sample", sample.offset), y: .value("Mbps", sample.element))
                }
                .chartXAxis(.hidden)
                .chartYAxis(.hidden)
                .frame(width: 90, height: 24)
            }
        }
        .frame(width: 180, height: 180)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(model.phase.rawValue), \(format(model.liveMbps)) megabits per second")
    }

    private func readout(_ title: String, _ value: Double?, _ symbol: String) -> some View {
        VStack(spacing: 2) {
            Label(title, systemImage: symbol).font(.caption).foregroundStyle(.secondary)
            Text(value.map { "\(format($0)) Mbps" } ?? (isGateway ? "n/a" : "-"))
                .font(.title3.weight(.semibold)).monospacedDigit()
        }
        .frame(maxWidth: .infinity)
    }

    private var telemetry: some View {
        let r = model.report
        let loaded = [r.loadedDown?.median, r.loadedUp?.median].compactMap { $0 }.max()
        let added = loaded.flatMap { l in r.idle.median.map { max(0, l - $0) } }
        let p95 = [r.loadedDown?.p95, r.loadedUp?.p95].compactMap { $0 }.max()
        return LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
            card("Idle latency / jitter", "\(format(r.idle.median)) / \(format(r.idle.jitter)) ms",
                 r.probeMethod.isEmpty ? "Baseline" : r.probeMethod)
            card("Loaded latency", "\(format(loaded)) ms",
                 added.map { "+\(format($0)) ms added, p95 \(format(p95))" } ?? "Bufferbloat")
            card("Packet loss", model.phase == .done ? String(format: "%.1f%%", r.lossPercent) : "-",
                 "Probes with no reply")
            card("PHY link rate", model.network.info.linkMbps.map { "\(format($0)) Mbps" } ?? "-",
                 "Negotiated, not achieved")
        }
    }

    private func card(_ title: String, _ value: String, _ note: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.headline).monospacedDigit()
            Text(note).font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
    }
}

func format(_ value: Double?) -> String {
    guard let value else { return "-" }
    return value.formatted(.number.precision(.fractionLength(value < 10 && value > 0 ? 1 : 0)))
}
