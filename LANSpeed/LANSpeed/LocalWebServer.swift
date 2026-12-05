// Hosting: one TCP port for phones (HTTP/WebSocket) and Macs (raw), plus UDP echo.
import CryptoKit
import Foundation
import Network

func sha1Digest(_ data: Data) -> Data {
    Data(Insecure.SHA1.hash(data: data))    // required by the WebSocket handshake
}

/// All mutable state is confined to `queue`.
final class LocalWebServer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "lanspeed.server", qos: .userInitiated)
    private var tcp: NWListener?
    private var udp: NWListener?
    private var clients: [ObjectIdentifier: (stream: NWByteStream, lastSeen: ContinuousClock.Instant)] = [:]
    private var udpClients: [ObjectIdentifier: NWConnection] = [:]
    private var reaper: DispatchSourceTimer?

    private let maxClients = 64
    private let idleLimit = Duration.seconds(30)

    /// `onError` fires if a listener fails (for example, the port is taken).
    func start(port: UInt16, name: String,
               onReady: @escaping @Sendable () -> Void,
               onClients: @escaping @Sendable (Int) -> Void,
               onError: @escaping @Sendable (String) -> Void) throws {
        stop()
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { throw StreamError.failed("Invalid port.") }
        let tcpParameters = NWParameters.tcp
        tcpParameters.allowLocalEndpointReuse = true
        let udpParameters = NWParameters.udp
        udpParameters.allowLocalEndpointReuse = true

        let tcpListener = try NWListener(using: tcpParameters, on: nwPort)
        let udpListener = try NWListener(using: udpParameters, on: nwPort)
        tcpListener.service = NWListener.Service(name: name, type: Wire.bonjourType)

        tcpListener.stateUpdateHandler = { state in
            switch state {
            case .ready: onReady()
            case .failed(let error): onError("Server failed: \(error.localizedDescription)")
            default: break
            }
        }
        udpListener.stateUpdateHandler = { state in
            if case .failed(let error) = state { onError("UDP echo failed: \(error.localizedDescription)") }
        }
        tcpListener.newConnectionHandler = { [weak self] in self?.accept($0, onClients: onClients) }
        udpListener.newConnectionHandler = { [weak self] in self?.acceptUDP($0) }

        queue.sync {
            tcp = tcpListener
            udp = udpListener
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + 5, repeating: 5)
            timer.setEventHandler { [weak self] in self?.reapIdle() }
            timer.resume()
            reaper = timer
        }
        tcpListener.start(queue: queue)
        udpListener.start(queue: queue)
    }

    func stop() {
        queue.sync {
            tcp?.cancel()
            udp?.cancel()
            tcp = nil
            udp = nil
            reaper?.cancel()
            reaper = nil
            clients.values.forEach { $0.stream.close() }
            udpClients.values.forEach { $0.cancel() }
            clients = [:]
            udpClients = [:]
        }
    }

    private func accept(_ connection: NWConnection, onClients: @escaping @Sendable (Int) -> Void) {
        guard clients.count < maxClients else { connection.cancel(); return }
        let stream = NWByteStream(connection)
        let id = ObjectIdentifier(stream)
        clients[id] = (stream, .now)
        onClients(clients.count)

        let session = ServerSession(stream: stream, page: Data(WebPage.html.utf8)) { [weak self] in
            guard let self else { return }
            self.queue.async { [weak self] in self?.clients[id]?.lastSeen = .now }
        }
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                try await stream.open()
                await session.run()
            } catch {
                stream.close()
            }
            guard let self else { return }
            self.queue.async { [weak self] in
                guard let self else { return }
                self.clients[id] = nil
                onClients(self.clients.count)
            }
        }
    }

    private func acceptUDP(_ connection: NWConnection) {
        guard udpClients.count < maxClients else { connection.cancel(); return }
        let id = ObjectIdentifier(connection)
        udpClients[id] = connection
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.udpClients[id] = nil
            default: break
            }
        }
        connection.start(queue: queue)
        echo(connection)
    }

    private func echo(_ connection: NWConnection) {
        // Idle UDP "connections" are dropped after 30 s without a datagram.
        let timeout = DispatchWorkItem { connection.cancel() }
        let handle = UncheckedBox(timeout)
        queue.asyncAfter(deadline: .now() + 30, execute: timeout)
        connection.receiveMessage { [weak self] data, _, _, error in
            handle.value.cancel()
            guard error == nil, let data, data.count <= 64, data.starts(with: Wire.probeMagic) else {
                connection.cancel()
                return
            }
            connection.send(content: data, completion: .idempotent)
            self?.echo(connection)
        }
    }

    private func reapIdle() {
        let now = ContinuousClock.now
        for (_, client) in clients where now - client.lastSeen > idleLimit { client.stream.close() }
    }
}

private struct UncheckedBox<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}
