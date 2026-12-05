// Client side of the raw Mac-to-Mac protocol. Portable.
import Foundation

/// Thread-safe byte total shared by all parallel streams.
actor ByteCounter {
    private(set) var total = 0
    private(set) var failures: [String] = []
    func add(_ n: Int) { total += n }
    func fail(_ message: String) { failures.append(message) }
}

enum TransferClient {
    /// Counts bytes as they arrive. Runs until cancelled or the stream ends.
    static func download(_ stream: any ByteStream, into counter: ByteCounter) async throws {
        try await stream.write(Data(Wire.downloadCommand.utf8))
        while !Task.isCancelled {
            guard let data = try await stream.read(max: Wire.chunkSize) else { return }
            await counter.add(data.count)
        }
    }

    /// Sends continuously, but counts only what the receiver confirms. Counting at the
    /// sender would include data still sitting in socket buffers and read too high.
    static func upload(_ stream: any ByteStream, into counter: ByteCounter) async throws {
        try await stream.write(Data(Wire.uploadCommand.utf8))
        let payload = randomPayload(Wire.chunkSize)
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                while !Task.isCancelled { try await stream.write(payload) }
            }
            group.addTask {
                var buffer = Data()
                var confirmed = 0
                while !Task.isCancelled {
                    guard let data = try await stream.read(max: 4096) else { return }
                    buffer.append(data)
                    while let newline = buffer.firstIndex(of: 10) {
                        let line = String(decoding: buffer[buffer.startIndex..<newline], as: UTF8.self)
                        buffer = Data(buffer[buffer.index(after: newline)...])
                        guard let total = Int(line), total >= confirmed else { throw StreamError.protocolViolation }
                        await counter.add(total - confirmed)
                        confirmed = total
                    }
                }
            }
            defer { group.cancelAll(); stream.close() }
            try await group.next()
        }
    }
}

func randomPayload(_ count: Int) -> Data {
    var generator = SystemRandomNumberGenerator()
    var words = [UInt64](repeating: 0, count: count / 8)
    for i in words.indices { words[i] = generator.next() }
    return words.withUnsafeBytes { Data($0) }
}
