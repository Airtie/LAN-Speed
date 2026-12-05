// Linux test harness: runs the app's portable server and client code over POSIX sockets.
import Foundation
import Glibc

func sha1Digest(_ data: Data) -> Data {
    var h: [UInt32] = [0x67452301, 0xEFCDAB89, 0x98BADCFE, 0x10325476, 0xC3D2E1F0]
    var m = [UInt8](data); let bits = UInt64(m.count) * 8
    m.append(0x80); while m.count % 64 != 56 { m.append(0) }
    for i in (0..<8).reversed() { m.append(UInt8(truncatingIfNeeded: bits >> (i * 8))) }
    for c in stride(from: 0, to: m.count, by: 64) {
        var w = [UInt32](repeating: 0, count: 80)
        for i in 0..<16 { w[i] = (0..<4).reduce(0) { $0 << 8 | UInt32(m[c + i * 4 + $1]) } }
        for i in 16..<80 { let x = w[i-3] ^ w[i-8] ^ w[i-14] ^ w[i-16]; w[i] = x << 1 | x >> 31 }
        var (a, b, cc, d, e) = (h[0], h[1], h[2], h[3], h[4])
        for i in 0..<80 {
            let (f, k): (UInt32, UInt32) = i < 20 ? ((b & cc) | (~b & d), 0x5A827999) : i < 40 ? (b ^ cc ^ d, 0x6ED9EBA1)
                : i < 60 ? ((b & cc) | (b & d) | (cc & d), 0x8F1BBCDC) : (b ^ cc ^ d, 0xCA62C1D6)
            let t = (a << 5 | a >> 27) &+ f &+ e &+ k &+ w[i]
            (e, d, cc, b, a) = (d, cc, b << 30 | b >> 2, a, t)
        }
        for (i, v) in [a, b, cc, d, e].enumerated() { h[i] &+= v }
    }
    return Data(h.flatMap { v in (0..<4).map { UInt8(truncatingIfNeeded: v >> (24 - $0 * 8)) } })
}

final class SocketStream: ByteStream, @unchecked Sendable {
    let fd: Int32
    private let r = DispatchQueue(label: "r"), w = DispatchQueue(label: "w")
    init(_ fd: Int32) { self.fd = fd }
    deinit { Glibc.close(fd) }
    func read(max: Int) async throws -> Data? {
        try await withCheckedThrowingContinuation { c in
            r.async {
                var b = [UInt8](repeating: 0, count: max)
                let n = recv(self.fd, &b, max, 0)
                if n > 0 { c.resume(returning: Data(b.prefix(n))) }
                else if n == 0 { c.resume(returning: nil) }
                else { c.resume(throwing: StreamError.closed) }
            }
        }
    }
    func write(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, any Error>) in
            w.async {
                var off = 0
                let ok = data.withUnsafeBytes { p -> Bool in
                    while off < p.count {
                        let n = send(self.fd, p.baseAddress! + off, p.count - off, Int32(MSG_NOSIGNAL))
                        if n <= 0 { return false }
                        off += n
                    }
                    return true
                }
                if ok { c.resume() } else { c.resume(throwing: StreamError.closed) }
            }
        }
    }
    func close() { shutdown(fd, Int32(SHUT_RDWR)) }
}

func address(_ port: UInt16) -> sockaddr_in {
    var a = sockaddr_in(); a.sin_family = sa_family_t(AF_INET); a.sin_port = port.bigEndian
    a.sin_addr.s_addr = inet_addr("127.0.0.1"); return a
}

func listen(port: UInt16) {
    let s = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
    var one: Int32 = 1; setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &one, 4)
    var a = address(port)
    let ok = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(s, $0, 16) } }
    precondition(ok == 0 && Glibc.listen(s, 64) == 0)
    Thread.detachNewThread {
        while true {
            let c = accept(s, nil, nil)
            if c < 0 { continue }
            let session = ServerSession(stream: SocketStream(c), page: Data(WebPage.html.utf8))
            Task.detached { await session.run() }
        }
    }
}

func dial(_ port: UInt16) -> SocketStream {
    let s = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
    var a = address(port)
    let ok = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(s, $0, 16) } }
    precondition(ok == 0)
    return SocketStream(s)
}

nonisolated(unsafe) var failures = 0
func check(_ ok: Bool, _ name: String) { print(ok ? "PASS" : "FAIL", name); if !ok { failures += 1 } }

@main struct Main {
    static func main() async {
        if CommandLine.arguments.contains("serve") {
            listen(port: 18080)
            while true { try? await Task.sleep(for: .seconds(3600)) }
        }
        let s = LatencySummary(samples: [10, 12, nil, 11])
        check(s.sent == 4 && s.received == 3 && s.median == 11 && s.jitter == 1.5 && s.lossPercent == 25 && s.p95 == 12, "latency stats")
        check(LatencySummary(samples: [nil, nil]).median == nil, "all probes lost")
        check(Endpoint.parse("192.168.1.5") == Endpoint(host: "192.168.1.5", port: 8080), "endpoint default port")
        check(Endpoint.parse("http://mac.local:9000/") == Endpoint(host: "mac.local", port: 9000), "endpoint url")
        check(["", "a:0", "a:70000", "a b", "a:b:c", "http://"].allSatisfy { Endpoint.parse($0) == nil }, "bad endpoints rejected")
        check(CSV.field("=1+1") == "'=1+1" && CSV.field("a,\"b\"") == "\"a,\"\"b\"\"\"", "csv escaping")
        check(sha1Digest(Data("abc".utf8)).map { String(format: "%02x", $0) }.joined() == "a9993e364706816aba3e25717850c26c9cd0d89d", "harness sha1")
        let masked = Data([0x81, 0x82, 1, 2, 3, 4, UInt8(ascii: "h") ^ 1, UInt8(ascii: "i") ^ 2])
        let decoded = try? WebSocketFrame.decode(masked)
        check(decoded?.frame.payload == Data("hi".utf8) && decoded?.consumed == 8, "websocket decode")
        do { let partial = try WebSocketFrame.decode(Data(masked.prefix(5))); check(partial == nil, "websocket partial frame") }
        catch { check(false, "websocket partial frame") }
        do { _ = try WebSocketFrame.decode(Data([0x81, 0x02, 104, 105])); check(false, "unmasked frame rejected") }
        catch { check(true, "unmasked frame rejected") }

        listen(port: 18081)
        for upload in [false, true] {
            let counter = ByteCounter()
            let stream = dial(18081)
            let task = Task {
                if upload { try await TransferClient.upload(stream, into: counter) }
                else { try await TransferClient.download(stream, into: counter) }
            }
            try? await Task.sleep(for: .seconds(2))
            let bytes = await counter.total
            task.cancel(); stream.close(); _ = await task.result
            check(bytes > 1_000_000, "raw \(upload ? "upload (server-confirmed)" : "download"): \(bytes / 1_000_000) MB in 2 s on loopback")
        }
        func exchange(_ request: String) async -> String {
            let c = dial(18081)
            try? await c.write(Data(request.utf8))
            var out = Data()
            while let d = try? await c.read(max: 65536) { out.append(d); if out.count > 100 { break } }
            c.close()
            return String(decoding: out, as: UTF8.self)
        }
        check(await exchange("POST /upload HTTP/1.1\r\nContent-Length: 999999999\r\n\r\n").hasPrefix("HTTP/1.1 413"), "oversize upload refused")
        check(await exchange("GET /nope HTTP/1.1\r\n\r\n").hasPrefix("HTTP/1.1 404"), "404")
        print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
        exit(failures == 0 ? 0 : 1)
    }
}
