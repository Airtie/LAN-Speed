// Latency probes: ICMP echo (gateway), UDP echo (another Mac), TCP connect (fallback).
import Foundation
import Network
#if canImport(Darwin)
import Darwin
#endif

protocol Prober: Sendable {
    /// Round-trip time in milliseconds, or nil if there was no reply within `timeout`.
    func probe(timeout: Duration) async -> Double?
    func close()
}

/// Tracks in-flight probes. All state is confined to `queue`.
private final class PendingProbes: @unchecked Sendable {
    let queue = DispatchQueue(label: "lanspeed.probe", qos: .userInteractive)
    private var waiting: [UInt16: (start: ContinuousClock.Instant, done: CheckedContinuation<Double?, Never>)] = [:]
    private var next: UInt16 = 0

    func run(timeout: Duration, send: @escaping @Sendable (UInt16) -> Bool) async -> Double? {
        await withCheckedContinuation { continuation in
            queue.async {
                self.next &+= 1
                let seq = self.next
                self.waiting[seq] = (ContinuousClock.now, continuation)
                if !send(seq) { self.finish(seq, replied: false); return }
                let ms = Int(timeout / .milliseconds(1))
                self.queue.asyncAfter(deadline: .now() + .milliseconds(ms)) { self.finish(seq, replied: false) }
            }
        }
    }

    /// Must be called on `queue`.
    func finish(_ seq: UInt16, replied: Bool) {
        guard let entry = waiting.removeValue(forKey: seq) else { return }
        let ms = (ContinuousClock.now - entry.start) / .milliseconds(1)
        entry.done.resume(returning: replied ? ms : nil)
    }
}

/// Unprivileged ICMP echo using a datagram socket (no root needed on macOS).
final class ICMPProber: Prober, @unchecked Sendable {
    private let pending = PendingProbes()
    private let fd: Int32
    private let source: DispatchSourceRead
    private let token = UInt32.random(in: .min ... .max)

    init(ipv4: String) throws {
        var address = try sockaddr_in(ipv4: ipv4, port: 0)
        let descriptor = socket(AF_INET, SOCK_DGRAM, IPPROTO_ICMP)
        guard descriptor >= 0 else { throw StreamError.failed("Cannot open an ICMP socket.") }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else {
            Darwin.close(descriptor)
            throw StreamError.failed("Cannot reach \(ipv4).")
        }
        _ = fcntl(descriptor, F_SETFL, O_NONBLOCK)
        fd = descriptor
        source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: pending.queue)
        let token = self.token
        let pending = self.pending
        source.setEventHandler { Self.drain(descriptor, token: token, pending: pending) }
        source.setCancelHandler { Darwin.close(descriptor) }
        source.resume()
    }

    private static func drain(_ fd: Int32, token: UInt32, pending: PendingProbes) {
        var buffer = [UInt8](repeating: 0, count: 1500)
        while true {
            let n = recv(fd, &buffer, buffer.count, 0)
            guard n > 0 else { return }
            // macOS delivers the IP header in front of the ICMP message.
            let offset = buffer[0] >> 4 == 4 ? Int(buffer[0] & 0x0F) * 4 : 0
            guard n >= offset + 12, buffer[offset] == 0 else { continue }   // 0 = echo reply
            let seq = UInt16(buffer[offset + 6]) << 8 | UInt16(buffer[offset + 7])
            let echoed = (0..<4).reduce(UInt32(0)) { $0 << 8 | UInt32(buffer[offset + 8 + $1]) }
            if echoed == token { pending.finish(seq, replied: true) }
        }
    }

    static func echoRequest(seq: UInt16, token: UInt32) -> [UInt8] {
        var p: [UInt8] = [8, 0, 0, 0, 0x4C, 0x53, UInt8(seq >> 8), UInt8(seq & 0xFF)]
        p += (0..<4).map { UInt8(truncatingIfNeeded: token >> (24 - $0 * 8)) }
        p += [UInt8](repeating: 0, count: 44)
        var sum: UInt32 = 0
        for i in stride(from: 0, to: p.count, by: 2) { sum += UInt32(p[i]) << 8 | UInt32(p[i + 1]) }
        while sum >> 16 != 0 { sum = (sum & 0xFFFF) + (sum >> 16) }
        let checksum = ~UInt16(sum)
        p[2] = UInt8(checksum >> 8)
        p[3] = UInt8(checksum & 0xFF)
        return p
    }

    func probe(timeout: Duration) async -> Double? {
        let fd = self.fd, token = self.token
        return await pending.run(timeout: timeout) { seq in
            let packet = Self.echoRequest(seq: seq, token: token)
            return send(fd, packet, packet.count, 0) == packet.count
        }
    }

    func close() { source.cancel() }
}

/// UDP echo against another Mac running LAN Speed. Gives true datagram loss.
final class UDPProber: Prober, @unchecked Sendable {
    private let pending = PendingProbes()
    private let connection: NWConnection

    init(_ endpoint: Endpoint) {
        connection = NWConnection(host: NWEndpoint.Host(endpoint.host),
                                  port: NWEndpoint.Port(rawValue: endpoint.port)!, using: .udp)
        connection.start(queue: pending.queue)
        receive()
    }

    private func receive() {
        connection.receiveMessage { [weak self] data, _, _, error in
            guard let self else { return }
            if let data, data.count >= 6, data.starts(with: Wire.probeMagic) {
                let b = [UInt8](data)
                self.pending.finish(UInt16(b[4]) << 8 | UInt16(b[5]), replied: true)
            }
            if error == nil { self.receive() }
        }
    }

    func probe(timeout: Duration) async -> Double? {
        let connection = self.connection
        return await pending.run(timeout: timeout) { seq in
            var packet = Wire.probeMagic
            packet.append(contentsOf: [UInt8(seq >> 8), UInt8(seq & 0xFF)])
            connection.send(content: packet, completion: .idempotent)
            return true
        }
    }

    func close() { connection.cancel() }
}

/// Times a TCP handshake. A refusal (RST) is also a reply from the router.
struct TCPProber: Prober {
    let host: String
    let port: UInt16

    func probe(timeout: Duration) async -> Double? {
        let connection = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        let start = ContinuousClock.now
        let once = OnceContinuation<Double?>()
        let queue = DispatchQueue(label: "lanspeed.tcpprobe", qos: .userInteractive)
        let result: Double? = await withCheckedContinuation { continuation in
            once.set(continuation)
            connection.stateUpdateHandler = { state in
                let ms = (ContinuousClock.now - start) / .milliseconds(1)
                switch state {
                case .ready:
                    once.resume(ms)
                case .waiting(let error), .failed(let error):
                    if case .posix(let code) = error, code == .ECONNREFUSED { once.resume(ms) }
                    else { once.resume(nil) }
                default:
                    break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + .milliseconds(Int(timeout / .milliseconds(1)))) { once.resume(nil) }
        }
        connection.cancel()
        return result
    }

    func close() {}
}

/// Resumes a continuation exactly once, from any thread.
final class OnceContinuation<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Never>?

    func set(_ c: CheckedContinuation<T, Never>) {
        lock.lock(); defer { lock.unlock() }
        continuation = c
    }

    func resume(_ value: T) {
        lock.lock()
        let c = continuation
        continuation = nil
        lock.unlock()
        c?.resume(returning: value)
    }
}

extension sockaddr_in {
    init(ipv4: String, port: UInt16) throws {
        self.init()
        sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        sin_family = sa_family_t(AF_INET)
        sin_port = port.bigEndian
        guard inet_pton(AF_INET, ipv4, &sin_addr) == 1 else {
            throw StreamError.failed("\(ipv4) is not an IPv4 address.")
        }
    }
}
