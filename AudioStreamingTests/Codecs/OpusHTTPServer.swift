import Foundation
import Network

/// Loopback transport used by the real RemoteAudioSource, with authentication,
/// byte-range probes and deliberately fragmented HTTP bodies.
final class OpusHTTPServer {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "opus.http.fixture")
    private let body: Data
    private let chunked: Bool
    private var connections: [NWConnection] = []
    private var failures = 0
    private var requests = 0
    private(set) var port: UInt16 = 0

    init(body: Data, chunked: Bool = false) throws {
        self.body = body
        self.chunked = chunked
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    var unauthorizedRequests: Int { queue.sync { failures } }
    var requestCount: Int { queue.sync { requests } }
    var url: URL { URL(string: "http://127.0.0.1:\(port)/stream")! }

    func start() throws {
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.signal() }
            if case .failed = state { ready.signal() }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            self.connections.append(connection)
            connection.start(queue: self.queue)
            self.receive(connection, accumulated: Data())
        }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 5) == .success, let port = listener.port else {
            throw URLError(.cannotConnectToHost)
        }
        self.port = port.rawValue
    }

    func stop() {
        queue.sync {
            listener.cancel()
            connections.forEach { $0.cancel() }
            connections.removeAll()
        }
    }

    private func receive(_ connection: NWConnection, accumulated: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, complete, error in
            guard let self, error == nil else { connection.cancel(); return }
            let received = accumulated + (data ?? Data())
            guard let text = String(data: received, encoding: .utf8), text.contains("\r\n\r\n") else {
                if complete || received.count > 16384 { connection.cancel() }
                else { self.receive(connection, accumulated: received) }
                return
            }
            self.respond(connection, request: text.lowercased())
        }
    }

    private func respond(_ connection: NWConnection, request: String) {
        requests += 1
        guard request.contains("x-test-token: opus-fixture") else {
            failures += 1
            connection.send(content: Data("HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8),
                            completion: .contentProcessed { _ in connection.cancel() })
            return
        }
        let range = chunked ? nil : request.components(separatedBy: "\r\n").first { $0.hasPrefix("range: bytes=") }
        let parts = range?.dropFirst("range: bytes=".count).split(separator: "-", omittingEmptySubsequences: false)
        let start = max(0, min(parts.flatMap { Int($0[0]) } ?? 0, body.count - 1))
        let end = max(start, min(parts.flatMap { $0.count > 1 ? Int($0[1]) : nil } ?? body.count - 1, body.count - 1))
        let payload = body.subdata(in: start..<(end + 1))
        let usesChunks = chunked && payload.count > 2
        var header = "HTTP/1.1 \(range == nil ? "200 OK" : "206 Partial Content")\r\nContent-Type: audio/ogg\r\nConnection: close\r\n"
        if !chunked { header += "Accept-Ranges: bytes\r\n" }
        if range != nil { header += "Content-Range: bytes \(start)-\(end)/\(body.count)\r\n" }
        header += usesChunks ? "Transfer-Encoding: chunked\r\n\r\n" : "Content-Length: \(payload.count)\r\n\r\n"
        connection.send(content: Data(header.utf8), completion: .contentProcessed { [weak self] error in
            guard let self, error == nil else { connection.cancel(); return }
            self.send(connection, payload: payload, offset: 0, chunked: usesChunks)
        })
    }

    private func send(_ connection: NWConnection, payload: Data, offset: Int, chunked: Bool) {
        guard offset < payload.count else {
            connection.send(content: chunked ? Data("0\r\n\r\n".utf8) : nil, isComplete: true,
                            completion: .contentProcessed { _ in connection.cancel() })
            return
        }
        let end = min(offset + 503, payload.count)
        let chunk = payload.subdata(in: offset..<end)
        let wire = chunked ? Data("\(String(chunk.count, radix: 16))\r\n".utf8) + chunk + Data("\r\n".utf8) : chunk
        connection.send(content: wire, completion: .contentProcessed { [weak self] error in
            guard let self, error == nil else { connection.cancel(); return }
            self.queue.asyncAfter(deadline: .now() + .milliseconds(3)) { [weak self] in
                self?.send(connection, payload: payload, offset: end, chunked: chunked)
            }
        })
    }
}
