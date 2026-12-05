// Handles one accepted TCP connection: either HTTP/WebSocket (phones) or the raw
// protocol (another Mac). Portable. `sha1Digest(_:)` is supplied by the platform file.
import Foundation

struct ServerSession: Sendable {
    let stream: any ByteStream
    let page: Data
    /// Called after real traffic so the host can reset its idle timer.
    var activity: @Sendable () -> Void = {}

    private static let maxHeader = 16 * 1024
    private static let maxUpload = 16 * 1024 * 1024
    private static let maxDownload = 64 * 1024 * 1024
    private static let maxRawSeconds = 30.0
    private static let payload = randomPayload(Wire.chunkSize)

    func run() async {
        defer { stream.close() }
        do {
            var buffer = Data()
            // Decide the protocol from the first bytes.
            while buffer.count < 5 { try await fill(&buffer) }
            if buffer.starts(with: Data("LSPD ".utf8)) {
                try await raw(buffer)
            } else {
                try await http(buffer)
            }
        } catch {
            // A dropped connection is normal at the end of every test.
        }
    }

    private func fill(_ buffer: inout Data) async throws {
        guard let data = try await stream.read(max: Wire.chunkSize) else { throw StreamError.closed }
        activity()
        buffer.append(data)
    }

    // MARK: Raw protocol

    private func raw(_ initial: Data) async throws {
        var buffer = initial
        while !buffer.contains(10) {
            guard buffer.count < 64 else { throw StreamError.protocolViolation }
            try await fill(&buffer)
        }
        let newline = buffer.firstIndex(of: 10)!
        let command = String(decoding: buffer[buffer.startIndex...newline], as: UTF8.self)
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(Self.maxRawSeconds))

        switch command {
        case Wire.downloadCommand:
            while clock.now < deadline {
                try await stream.write(Self.payload)
                activity()
            }
        case Wire.uploadCommand:
            var total = buffer.distance(from: buffer.index(after: newline), to: buffer.endIndex)
            var lastAck = clock.now
            while clock.now < deadline {
                guard let data = try await stream.read(max: Wire.chunkSize) else { return }
                total += data.count
                if clock.now - lastAck >= .milliseconds(100) {
                    try await stream.write(Data("\(total)\n".utf8))
                    lastAck = clock.now
                    activity()
                }
            }
        default:
            throw StreamError.protocolViolation
        }
    }

    // MARK: HTTP

    private func http(_ initial: Data) async throws {
        var buffer = initial
        let end = Data("\r\n\r\n".utf8)
        while true {                                   // keep-alive loop
            var range = buffer.range(of: end)
            while range == nil {
                guard buffer.count < Self.maxHeader else { return }
                try await fill(&buffer)
                range = buffer.range(of: end)
            }
            let head = String(decoding: buffer[buffer.startIndex..<range!.lowerBound], as: UTF8.self)
            buffer = Data(buffer[range!.upperBound...])
            guard let request = HTTPRequest(header: head) else { return }

            switch (request.method, request.path) {
            case ("GET", "/"):
                try await reply("200 OK", "text/html; charset=utf-8", page)
            case ("GET", "/ws"):
                try await webSocket(request, buffer)
                return
            case ("GET", "/download"):
                let size = min(max(Int(request.query["bytes"] ?? "") ?? 8_000_000, 1), Self.maxDownload)
                try await stream.write(httpResponseHead(status: "200 OK", type: "application/octet-stream", length: size))
                var left = size
                while left > 0 {
                    let n = min(left, Self.payload.count)
                    try await stream.write(Data(Self.payload.prefix(n)))
                    left -= n
                    activity()
                }
            case ("POST", "/upload"):
                let length = request.contentLength
                guard length >= 0, length <= Self.maxUpload else {
                    try await reply("413 Content Too Large", "text/plain", Data())
                    return
                }
                var received = min(buffer.count, length)
                buffer = Data(buffer.dropFirst(received))
                while received < length {
                    guard let data = try await stream.read(max: Wire.chunkSize) else { return }
                    activity()
                    let used = min(data.count, length - received)
                    received += used
                    if used < data.count { buffer.append(data.dropFirst(used)) }
                }
                try await reply("200 OK", "application/json", Data("{\"received\":\(received)}".utf8))
            default:
                try await reply("404 Not Found", "text/plain", Data("Not found".utf8))
            }
        }
    }

    private func reply(_ status: String, _ type: String, _ body: Data) async throws {
        try await stream.write(httpResponseHead(status: status, type: type, length: body.count) + body)
    }

    // MARK: WebSocket echo (used for latency probes)

    private func webSocket(_ request: HTTPRequest, _ initial: Data) async throws {
        guard let key = request.headers["sec-websocket-key"],
              request.headers["upgrade"]?.lowercased() == "websocket" else {
            try await reply("400 Bad Request", "text/plain", Data())
            return
        }
        let accept = sha1Digest(Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8)).base64EncodedString()
        try await stream.write(Data("""
        HTTP/1.1 101 Switching Protocols\r
        Upgrade: websocket\r
        Connection: Upgrade\r
        Sec-WebSocket-Accept: \(accept)\r
        \r\n
        """.utf8))

        var buffer = initial
        while true {
            while let (frame, used) = try WebSocketFrame.decode(buffer) {
                buffer = Data(buffer.dropFirst(used))
                switch frame.opcode {
                case 0x1, 0x2: try await stream.write(frame.encoded())
                case 0x8: return
                case 0x9: try await stream.write(WebSocketFrame(opcode: 0xA, payload: frame.payload).encoded())
                default: break
                }
            }
            guard buffer.count < Self.maxHeader else { return }
            try await fill(&buffer)
        }
    }
}
