// Portable logic: no Apple-only imports, so it can be tested anywhere Swift runs.
import Foundation

// MARK: - Constants

enum Wire {
    static let defaultPort: UInt16 = 8080
    static let bonjourType = "_lanspeed._tcp"
    static let downloadCommand = "LSPD DOWN\n"
    static let uploadCommand = "LSPD UP\n"
    static let probeMagic = Data("LSPP".utf8)
    static let chunkSize = 256 * 1024
}

// MARK: - Latency statistics

struct LatencySummary: Sendable, Equatable {
    var sent = 0
    var received = 0
    var median: Double?
    var p95: Double?
    var jitter: Double?

    var lossPercent: Double { sent == 0 ? 0 : Double(sent - received) / Double(sent) * 100 }

    /// `samples` are in send order. `nil` means the probe got no reply in time.
    init(samples: [Double?] = []) {
        let ok = samples.compactMap { $0 }
        sent = samples.count
        received = ok.count
        guard !ok.isEmpty else { return }
        let sorted = ok.sorted()
        let mid = sorted.count / 2
        median = sorted.count.isMultiple(of: 2) ? (sorted[mid - 1] + sorted[mid]) / 2 : sorted[mid]
        p95 = sorted[max(0, Int((Double(sorted.count) * 0.95).rounded(.up)) - 1)]
        if ok.count > 1 {
            // Mean absolute difference between consecutive replies.
            jitter = zip(ok.dropFirst(), ok).map { abs($0 - $1) }.reduce(0, +) / Double(ok.count - 1)
        }
    }
}

func megabitsPerSecond(bytes: Int, seconds: Double) -> Double {
    seconds > 0 ? Double(bytes) * 8 / seconds / 1_000_000 : 0
}

// MARK: - Target parsing

struct Endpoint: Sendable, Equatable, Hashable {
    var host: String
    var port: UInt16

    /// Accepts "192.168.1.5", "192.168.1.5:9000", "mac.local:8080" or "http://host:port/".
    /// IPv4 and host names only.
    static func parse(_ text: String) -> Endpoint? {
        var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.lowercased().hasPrefix("http://") { s.removeFirst(7) }
        while s.hasSuffix("/") { s.removeLast() }
        let parts = s.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count <= 2, let host = parts.first, !host.isEmpty,
              host.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") })
        else { return nil }
        if parts.count == 1 { return Endpoint(host: String(host), port: Wire.defaultPort) }
        guard let port = UInt16(parts[1]), port > 0 else { return nil }
        return Endpoint(host: String(host), port: port)
    }
}

// MARK: - CSV

enum CSV {
    /// Quotes when needed and neutralises spreadsheet formula injection.
    static func field(_ value: String) -> String {
        var v = value
        if let first = v.first, "=+-@\t\r".contains(first) { v = "'" + v }
        if v.contains(where: { $0 == "," || $0 == "\"" || $0.isNewline }) {
            v = "\"" + v.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        return v
    }

    static func document(header: [String], rows: [[String]]) -> String {
        ([header] + rows).map { $0.map(field).joined(separator: ",") }.joined(separator: "\r\n") + "\r\n"
    }
}

// MARK: - HTTP

struct HTTPRequest: Sendable {
    var method: String
    var path: String
    var query: [String: String]
    var headers: [String: String]   // keys lowercased
    var contentLength: Int { Int(headers["content-length"] ?? "") ?? 0 }

    init?(header: String) {
        var lines = header.components(separatedBy: "\r\n")
        let start = lines.removeFirst().split(separator: " ")
        guard start.count == 3, start[2].hasPrefix("HTTP/1.") else { return nil }
        method = String(start[0])
        let target = start[1].split(separator: "?", maxSplits: 1)
        path = target.first.map(String.init) ?? "/"
        var q: [String: String] = [:]
        if target.count == 2 {
            for pair in target[1].split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1)
                if kv.count == 2 { q[String(kv[0])] = String(kv[1]) }
            }
        }
        query = q
        var h: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            h[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        headers = h
    }
}

func httpResponseHead(status: String, type: String, length: Int, extra: [String] = []) -> Data {
    var lines = ["HTTP/1.1 \(status)", "Content-Type: \(type)", "Content-Length: \(length)",
                 "Cache-Control: no-store", "X-Content-Type-Options: nosniff"]
    lines += extra
    return Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
}

// MARK: - WebSocket framing (small unfragmented frames only)

struct WebSocketFrame: Equatable {
    var opcode: UInt8
    var payload: Data

    /// Returns nil if more bytes are needed. Throws on anything we do not accept.
    static func decode(_ buffer: Data) throws -> (frame: WebSocketFrame, consumed: Int)? {
        let b = [UInt8](buffer.prefix(8))
        guard b.count >= 2 else { return nil }
        guard b[0] & 0x80 != 0, b[1] & 0x80 != 0 else { throw StreamError.protocolViolation }
        var length = Int(b[1] & 0x7F)
        var offset = 2
        if length == 126 {
            guard b.count >= 4 else { return nil }
            length = Int(b[2]) << 8 | Int(b[3])
            offset = 4
        } else if length == 127 {
            throw StreamError.protocolViolation
        }
        let total = offset + 4 + length
        guard buffer.count >= total else { return nil }
        let all = [UInt8](buffer.prefix(total))
        let mask = Array(all[offset..<offset + 4])
        let payload = all[(offset + 4)...].enumerated().map { $0.element ^ mask[$0.offset % 4] }
        return (WebSocketFrame(opcode: b[0] & 0x0F, payload: Data(payload)), total)
    }

    /// Server-to-client frames are not masked.
    func encoded() -> Data {
        var out = Data([0x80 | opcode])
        if payload.count < 126 {
            out.append(UInt8(payload.count))
        } else {
            out.append(contentsOf: [126, UInt8(payload.count >> 8 & 0xFF), UInt8(payload.count & 0xFF)])
        }
        out.append(payload)
        return out
    }
}

// MARK: - Byte stream abstraction

enum StreamError: Error, LocalizedError {
    case closed, timedOut, protocolViolation, localNetworkDenied, failed(String)

    var errorDescription: String? {
        switch self {
        case .closed: "The connection closed."
        case .timedOut: "The target did not respond in time. Is hosting turned on there?"
        case .protocolViolation: "The target is not a LAN Speed host."
        case .localNetworkDenied:
            "Local network access is off. Enable it in System Settings > Privacy & Security > Local Network."
        case .failed(let m): m
        }
    }
}

/// Anything that can move bytes. Implemented by NWConnection in the app.
protocol ByteStream: Sendable {
    /// Returns nil at end of stream.
    func read(max: Int) async throws -> Data?
    func write(_ data: Data) async throws
    func close()
}
