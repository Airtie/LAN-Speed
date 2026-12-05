// NWConnection wrapper and the test orchestration.
import Foundation
import Network
#if canImport(Darwin)
import Darwin
#endif

// MARK: - NWConnection as a ByteStream

final class NWByteStream: ByteStream, @unchecked Sendable {
    let connection: NWConnection
    private let queue = DispatchQueue(label: "lanspeed.stream", qos: .userInitiated)

    init(_ connection: NWConnection) { self.connection = connection }

    static func tcp(_ endpoint: Endpoint) -> NWByteStream {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        return NWByteStream(NWConnection(host: NWEndpoint.Host(endpoint.host),
                                         port: NWEndpoint.Port(rawValue: endpoint.port)!,
                                         using: NWParameters(tls: nil, tcp: tcp)))
    }

    /// Starts the connection and waits until it is usable.
    func open(timeout: Duration = .seconds(5)) async throws {
        let once = OnceContinuation<Result<Void, StreamError>>()
        let connection = self.connection
        let queue = self.queue
        let result = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                once.set(continuation)
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        once.resume(.success(()))
                    case .failed(let error):
                        once.resume(.failure(.failed(error.localizedDescription)))
                    case .cancelled:
                        once.resume(.failure(.closed))
                    case .waiting:
                        // Keep waiting: the permission prompt may still be on screen.
                        break
                    default:
                        break
                    }
                }
                connection.start(queue: queue)
                queue.asyncAfter(deadline: .now() + .milliseconds(Int(timeout / .milliseconds(1)))) {
                    let denied = connection.currentPath?.unsatisfiedReason == .localNetworkDenied
                    once.resume(.failure(denied ? .localNetworkDenied : .timedOut))
                }
            }
        } onCancel: {
            connection.cancel()
        }
        if case .failure(let error) = result {
            connection.cancel()
            throw error
        }
    }

    func read(max: Int) async throws -> Data? {
        let connection = self.connection
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                connection.receive(minimumIncompleteLength: 1, maximumLength: max) { data, _, isComplete, error in
                    if let data, !data.isEmpty { continuation.resume(returning: data) }
                    else if let error { continuation.resume(throwing: error) }
                    else if isComplete { continuation.resume(returning: nil) }
                    else { continuation.resume(returning: Data()) }
                }
            }
        } onCancel: {
            connection.cancel()
        }
    }

    func write(_ data: Data) async throws {
        let connection = self.connection
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                connection.send(content: data, completion: .contentProcessed { error in
                    if let error { continuation.resume(throwing: error) }
                    else { continuation.resume() }
                })
            }
        } onCancel: {
            connection.cancel()
        }
    }

    func close() { connection.cancel() }
}

// MARK: - Test model

enum TestTarget: Sendable, Equatable {
    case gateway(String)
    case peer(Endpoint)

    var label: String {
        switch self {
        case .gateway(let ip): "Gateway \(ip)"
        case .peer(let e): "\(e.host):\(e.port)"
        }
    }
}

enum TestPhase: String, Sendable {
    case idle = "Ready"
    case ping = "Idle ping"
    case download = "Download"
    case upload = "Upload"
    case gatewayLoad = "Router under load"
    case done = "Done"
}

struct TestReport: Sendable {
    var download: Double?          // Mbps, nil for gateway tests
    var upload: Double?            // Mbps, nil for gateway tests
    var offeredLoad: Double?       // Mbps sent towards the router (not throughput)
    var idle = LatencySummary()
    var loadedDown: LatencySummary?
    var loadedUp: LatencySummary?
    var lossPercent: Double = 0
    var probeMethod = ""
}

enum TestUpdate: Sendable {
    case phase(TestPhase)
    case live(Double)
    case partial(TestReport)
}

// MARK: - Engine

actor NetworkEngine {
    private let streams = 6
    private let warmup = Duration.seconds(2)
    private let measure = Duration.seconds(8)
    /// Cap on traffic aimed at the router, so the test stresses it without flooding the LAN.
    private let gatewayLoadMbps = 100.0

    func run(_ target: TestTarget, update: @escaping @Sendable (TestUpdate) -> Void) async throws -> TestReport {
        var report = TestReport()

        let prober: any Prober
        switch target {
        case .gateway(let ip):
            (prober, report.probeMethod) = try await gatewayProber(ip)
        case .peer(let endpoint):
            // Fail fast with a clear message if nothing is listening.
            let check = NWByteStream.tcp(endpoint)
            try await check.open()
            // Same address at both ends means the traffic never leaves this Mac.
            if case .hostPort(let here, _)? = check.connection.currentPath?.localEndpoint,
               case .hostPort(let there, _)? = check.connection.currentPath?.remoteEndpoint,
               here == there {
                check.close()
                throw StreamError.failed("That address is this Mac. Pick another device, or scan the QR code with a phone.")
            }
            check.close()
            prober = UDPProber(endpoint)
            report.probeMethod = "UDP echo"
        }
        defer { prober.close() }

        update(.phase(.ping))
        let idleSamples = await burst(prober, count: 40, every: .milliseconds(50))
        try Task.checkCancellation()
        report.idle = LatencySummary(samples: idleSamples)
        guard report.idle.received > 0 else {
            throw StreamError.failed("No replies from \(target.label). Check local network permission and the address.")
        }
        update(.partial(report))
        var allSamples = idleSamples

        switch target {
        case .gateway(let ip):
            update(.phase(.gatewayLoad))
            let (mbps, samples) = try await gatewayLoad(ip, prober: prober, update: update)
            report.offeredLoad = mbps
            report.loadedUp = LatencySummary(samples: samples)
            allSamples += samples
        case .peer(let endpoint):
            update(.phase(.download))
            let (down, downSamples) = try await transfer(endpoint, upload: false, prober: prober, update: update)
            report.download = down
            report.loadedDown = LatencySummary(samples: downSamples)
            update(.partial(report))

            update(.phase(.upload))
            let (up, upSamples) = try await transfer(endpoint, upload: true, prober: prober, update: update)
            report.upload = up
            report.loadedUp = LatencySummary(samples: upSamples)
            allSamples += downSamples + upSamples
        }

        report.lossPercent = LatencySummary(samples: allSamples).lossPercent
        update(.partial(report))
        update(.phase(.done))
        return report
    }

    private func gatewayProber(_ ip: String) async throws -> (any Prober, String) {
        if let icmp = try? ICMPProber(ipv4: ip) {
            for _ in 0..<3 where await icmp.probe(timeout: .seconds(1)) != nil { return (icmp, "ICMP echo") }
            icmp.close()
        }
        // Some routers ignore ping. Try common management and DNS ports.
        for port: UInt16 in [80, 443, 53] {
            let tcp = TCPProber(host: ip, port: port)
            if await tcp.probe(timeout: .seconds(1)) != nil { return (tcp, "TCP connect :\(port)") }
        }
        try Task.checkCancellation()
        throw StreamError.failed("The router did not answer ping or TCP. Check Local Network permission in System Settings.")
    }

    /// Sends probes on a fixed schedule without waiting for replies, so loss cannot slow the rate.
    private func burst(_ prober: any Prober, count: Int, every interval: Duration) async -> [Double?] {
        await withTaskGroup(of: (Int, Double?).self) { group in
            var sent = 0
            while sent < count, !Task.isCancelled {
                let index = sent
                group.addTask(priority: .high) { (index, await prober.probe(timeout: .seconds(1))) }
                sent += 1
                try? await Task.sleep(for: interval)
            }
            var results = [Double?](repeating: nil, count: sent)
            for await (index, value) in group { results[index] = value }
            return results
        }
    }

    private var loadedProbeCount: Int { Int(measure / .milliseconds(100)) }

    private func transfer(_ endpoint: Endpoint, upload: Bool, prober: any Prober,
                          update: @escaping @Sendable (TestUpdate) -> Void) async throws -> (Double, [Double?]) {
        let counter = ByteCounter()
        let workers = (0..<streams).map { _ in
            Task {
                let stream = NWByteStream.tcp(endpoint)
                defer { stream.close() }
                do {
                    try await stream.open()
                    if upload { try await TransferClient.upload(stream, into: counter) }
                    else { try await TransferClient.download(stream, into: counter) }
                } catch {
                    if !Task.isCancelled { await counter.fail(error.localizedDescription) }
                }
            }
        }
        defer { workers.forEach { $0.cancel() } }

        // Skip TCP slow start before measuring.
        try await Task.sleep(for: warmup)
        let startBytes = await counter.total
        let start = ContinuousClock.now
        let meter = liveMeter(counter, update: update)
        defer { meter.cancel() }

        let samples = await burst(prober, count: loadedProbeCount, every: .milliseconds(100))
        // Read the counter right away so probe timeouts only add a matching slice of traffic.
        let bytes = await counter.total - startBytes
        let seconds = (ContinuousClock.now - start) / .seconds(1)
        try Task.checkCancellation()
        if bytes == 0 {
            throw StreamError.failed(await counter.failures.first ?? "No data was transferred.")
        }
        return (megabitsPerSecond(bytes: bytes, seconds: seconds), samples)
    }

    private nonisolated func liveMeter(_ counter: ByteCounter,
                                       update: @escaping @Sendable (TestUpdate) -> Void) -> Task<Void, Never> {
        Task {
            var last = await counter.total
            var time = ContinuousClock.now
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(200))
                if Task.isCancelled { break }
                let total = await counter.total
                let now = ContinuousClock.now
                update(.live(megabitsPerSecond(bytes: total - last, seconds: (now - time) / .seconds(1))))
                last = total
                time = now
            }
        }
    }

    /// Paced UDP datagrams to the router's discard port. This loads the link towards the router.
    /// Nothing confirms delivery, so the figure is offered load, never "upload speed".
    private func gatewayLoad(_ ip: String, prober: any Prober,
                             update: @escaping @Sendable (TestUpdate) -> Void) async throws -> (Double, [Double?]) {
        let destination = try sockaddr_in(ipv4: ip, port: 9)
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { throw StreamError.failed("Cannot open a UDP socket.") }
        defer { Darwin.close(fd) }

        let counter = ByteCounter()
        let packet = [UInt8](repeating: 0xA5, count: 1400)
        let streamCount = 4
        let bytesPerTick = gatewayLoadMbps * 1_000_000 / 8 / Double(streamCount) * 0.005
        let packetsPerTick = max(1, Int(bytesPerTick) / packet.count)

        let senders = (0..<streamCount).map { _ in
            Task.detached(priority: .userInitiated) {
                var target = destination
                var next = ContinuousClock.now
                while !Task.isCancelled {
                    var sent = 0
                    for _ in 0..<packetsPerTick {
                        let n = withUnsafePointer(to: &target) {
                            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                                sendto(fd, packet, packet.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                            }
                        }
                        if n > 0 { sent += n }
                    }
                    await counter.add(sent)
                    next = next.advanced(by: .milliseconds(5))
                    try? await Task.sleep(until: next, clock: .continuous)
                }
            }
        }
        // Stop senders and wait for them before the socket is closed by the outer defer.
        func stop() async {
            senders.forEach { $0.cancel() }
            for sender in senders { await sender.value }
        }

        let meter = liveMeter(counter, update: update)
        let start = ContinuousClock.now
        let samples = await burst(prober, count: loadedProbeCount, every: .milliseconds(100))
        let bytes = await counter.total
        let seconds = (ContinuousClock.now - start) / .seconds(1)
        meter.cancel()
        await stop()
        try Task.checkCancellation()
        return (megabitsPerSecond(bytes: bytes, seconds: seconds), samples)
    }
}
