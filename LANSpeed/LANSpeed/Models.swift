// SwiftData history and the observable app model.
import AppKit
import Foundation
import Observation
import SwiftData

@Model
final class TestRun {
    var timestamp: Date
    var interfaceName: String
    var target: String
    var downloadMbps: Double?
    var uploadMbps: Double?
    var idlePingMs: Double?
    var loadedDownPingMs: Double?
    var loadedUpPingMs: Double?
    var jitterMs: Double?
    var lossPercent: Double

    init(report: TestReport, interfaceName: String, target: String) {
        timestamp = .now
        self.interfaceName = interfaceName
        self.target = target
        downloadMbps = report.download
        uploadMbps = report.upload
        idlePingMs = report.idle.median
        loadedDownPingMs = report.loadedDown?.median
        loadedUpPingMs = report.loadedUp?.median
        jitterMs = report.idle.jitter
        lossPercent = report.lossPercent
    }

    static func csv(_ runs: [TestRun]) -> String {
        let number = { (v: Double?) in v.map { String(format: "%.2f", $0) } ?? "" }
        let dates = ISO8601DateFormatter()
        return CSV.document(
            header: ["timestamp", "interface", "target", "download_mbps", "upload_mbps", "idle_ping_ms",
                     "loaded_down_ping_ms", "loaded_up_ping_ms", "jitter_ms", "packet_loss_pct"],
            rows: runs.map {
                [dates.string(from: $0.timestamp), $0.interfaceName, $0.target,
                 number($0.downloadMbps), number($0.uploadMbps), number($0.idlePingMs),
                 number($0.loadedDownPingMs), number($0.loadedUpPingMs), number($0.jitterMs),
                 number($0.lossPercent)]
            })
    }
}

enum TargetChoice: Hashable {
    case gateway
    case peer(String)
    case custom
}

@MainActor @Observable
final class AppModel {
    // Test
    var choice: TargetChoice = .gateway
    var customAddress = ""
    var phase: TestPhase = .idle
    var liveMbps = 0.0
    var curve: [Double] = []
    var report = TestReport()
    var errorMessage: String?
    var isRunning = false

    // Hosting
    var isHosting = false
    var hostPort: UInt16 = Wire.defaultPort
    var clientCount = 0
    var hostError: String?

    let network = NetworkStatus()
    let container: ModelContainer
    var storageWarning: String?

    @ObservationIgnored private let engine = NetworkEngine()
    @ObservationIgnored private let server = LocalWebServer()
    @ObservationIgnored private var testTask: Task<Void, Never>?
    @ObservationIgnored private var hostActivity: (any NSObjectProtocol)?

    init() {
        // Keep the store inside our own folder. SwiftData's default location is a shared
        // "default.store" that the uninstaller could not safely delete.
        do {
            let folder = Uninstaller.supportDirectory
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let configuration = ModelConfiguration(url: folder.appending(path: "History.store"))
            container = try ModelContainer(for: TestRun.self, configurations: configuration)
        } catch {
            storageWarning = "History cannot be saved: \(error.localizedDescription)"
            let memory = ModelConfiguration(isStoredInMemoryOnly: true)
            container = try! ModelContainer(for: TestRun.self, configurations: memory)
        }
    }

    // MARK: Testing

    func toggleTest() {
        if isRunning {
            testTask?.cancel()
        } else {
            testTask = Task { await runTest() }
        }
    }

    private func runTest() async {
        isRunning = true
        errorMessage = nil
        report = TestReport()
        curve = []
        network.refresh()
        let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "Speed test")
        defer {
            ProcessInfo.processInfo.endActivity(activity)
            isRunning = false
            liveMbps = 0
        }
        do {
            let target = try await resolveTarget()
            let interfaceName = network.info.kind
            // A single ordered channel keeps late updates from overwriting newer ones.
            let (updates, sink) = AsyncStream.makeStream(of: TestUpdate.self)
            let consumer = Task { for await update in updates { apply(update) } }
            defer { sink.finish() }
            let result = try await engine.run(target) { sink.yield($0) }
            sink.finish()
            await consumer.value
            report = result
            container.mainContext.insert(TestRun(report: result, interfaceName: interfaceName, target: target.label))
            try container.mainContext.save()
        } catch {
            phase = .idle
            if !Task.isCancelled { errorMessage = error.localizedDescription }
        }
    }

    private func resolveTarget() async throws -> TestTarget {
        switch choice {
        case .gateway:
            guard let ip = network.info.gateway else { throw StreamError.failed("No default gateway found.") }
            return .gateway(ip)
        case .peer(let name):
            return .peer(try await network.resolve(peer: name))
        case .custom:
            guard let endpoint = Endpoint.parse(customAddress) else {
                throw StreamError.failed("Enter an address like 192.168.1.20:8080.")
            }
            return .peer(endpoint)
        }
    }

    private func apply(_ update: TestUpdate) {
        guard isRunning else { return }   // ignore updates that arrive after Stop
        switch update {
        case .phase(let p):
            phase = p
            liveMbps = 0
            curve = []
        case .live(let mbps):
            liveMbps = mbps
            curve.append(mbps)
        case .partial(let r):
            report = r
        }
    }

    // MARK: Hosting

    func setHosting(_ on: Bool) {
        hostError = nil
        guard on else { return stopHosting() }
        do {
            let name = Host.current().localizedName ?? "Mac"
            try server.start(
                port: hostPort, name: name,
                onReady: {},
                onClients: { [weak self] count in Task { @MainActor in self?.clientCount = count } },
                onError: { [weak self] message in
                    Task { @MainActor in
                        self?.stopHosting()
                        self?.hostError = message
                    }
                })
            isHosting = true
            hostActivity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .idleSystemSleepDisabled], reason: "Hosting speed tests")
        } catch {
            hostError = error.localizedDescription
        }
    }

    func stopHosting() {
        server.stop()
        isHosting = false
        clientCount = 0
        if let hostActivity { ProcessInfo.processInfo.endActivity(hostActivity) }
        hostActivity = nil
    }

    /// Used before uninstalling.
    func shutDown() {
        testTask?.cancel()
        stopHosting()
        network.stop()
        container.mainContext.autosaveEnabled = false
        container.mainContext.rollback()
    }
}
