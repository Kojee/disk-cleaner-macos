import Foundation
import Network

/// A small HTTP/1.1 server bound to the loopback interface only.
/// It handles what an MCP client sends: requests with a Content-Length body on keep-alive connections.
public final class HTTPServer: @unchecked Sendable {
    public struct Request: Sendable {
        public var method: String
        public var path: String
        /// Header names are lowercased.
        public var headers: [String: String]
        public var body: Data

        public init(method: String, path: String, headers: [String: String] = [:], body: Data = Data()) {
            self.method = method
            self.path = path
            self.headers = headers
            self.body = body
        }
    }

    public struct Response: Sendable {
        public var status: Int
        public var headers: [String: String]
        public var body: Data

        public init(status: Int, headers: [String: String] = [:], body: Data = Data()) {
            self.status = status
            self.headers = headers
            self.body = body
        }

        public static func text(_ status: Int, _ message: String) -> Response {
            Response(status: status, headers: ["Content-Type": "text/plain; charset=utf-8"], body: Data(message.utf8))
        }
    }

    public enum State: Sendable, Equatable {
        case stopped
        case starting
        case running(port: UInt16)
        case failed(String)
    }

    public typealias Handler = @Sendable (Request) -> Response

    public var onStateChange: (@Sendable (State) -> Void)?

    private let requestedPort: UInt16
    private let handler: Handler
    private let queue = DispatchQueue(label: "diskcleaner.http.listener")
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: Connection] = [:]
    private var currentState: State = .stopped

    public init(port: UInt16, handler: @escaping Handler) {
        requestedPort = port
        self.handler = handler
    }

    public var state: State { queue.sync { currentState } }

    public func start() {
        queue.async { [self] in
            guard listener == nil else { return }
            setState(.starting)
            do {
                let parameters = NWParameters.tcp
                parameters.allowLocalEndpointReuse = true
                parameters.requiredLocalEndpoint = .hostPort(
                    host: .ipv4(.loopback),
                    port: NWEndpoint.Port(rawValue: requestedPort) ?? .any
                )
                let listener = try NWListener(using: parameters)
                listener.stateUpdateHandler = { [weak self, weak listener] state in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        self.setState(.running(port: listener?.port?.rawValue ?? self.requestedPort))
                    case .failed(let error):
                        self.setState(.failed(Self.describe(error, port: self.requestedPort)))
                        listener?.cancel()
                        self.listener = nil
                    case .waiting(let error):
                        self.setState(.failed(Self.describe(error, port: self.requestedPort)))
                    default:
                        break
                    }
                }
                listener.newConnectionHandler = { [weak self] connection in
                    self?.accept(connection)
                }
                self.listener = listener
                listener.start(queue: queue)
            } catch {
                setState(.failed(error.localizedDescription))
            }
        }
    }

    public func stop() {
        queue.sync {
            listener?.cancel()
            listener = nil
            for connection in connections.values { connection.close() }
            connections.removeAll()
            setState(.stopped)
        }
    }

    private static func describe(_ error: NWError, port: UInt16) -> String {
        if case .posix(let code) = error, code == .EADDRINUSE {
            return "Port \(port) is already in use by another program."
        }
        return error.localizedDescription
    }

    private func setState(_ state: State) {
        guard state != currentState else { return }
        currentState = state
        onStateChange?(state)
    }

    private func accept(_ nw: NWConnection) {
        let connection = Connection(nw, handler: handler) { [weak self] finished in
            self?.queue.async { self?.connections[ObjectIdentifier(finished)] = nil }
        }
        connections[ObjectIdentifier(connection)] = connection
        connection.start()
    }

    // MARK: - Connection

    private final class Connection: @unchecked Sendable {
        private let nw: NWConnection
        private let handler: Handler
        private let onClose: (Connection) -> Void
        private let queue = DispatchQueue(label: "diskcleaner.http.connection")
        private var buffer = Data()
        private var closed = false

        static let maxHeaderBytes = 64 * 1024
        static let maxBodyBytes = 8 * 1024 * 1024

        init(_ nw: NWConnection, handler: @escaping Handler, onClose: @escaping (Connection) -> Void) {
            self.nw = nw
            self.handler = handler
            self.onClose = onClose
        }

        func start() {
            nw.stateUpdateHandler = { [weak self] state in
                switch state {
                case .failed, .cancelled: self?.finish()
                default: break
                }
            }
            nw.start(queue: queue)
            receive()
        }

        func close() {
            nw.cancel()
        }

        private func finish() {
            guard !closed else { return }
            closed = true
            onClose(self)
        }

        private func receive() {
            nw.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
                guard let self else { return }
                if let data, !data.isEmpty { self.buffer.append(data) }
                let keepGoing = self.drain()
                if isComplete || error != nil || !keepGoing {
                    if isComplete || error != nil { self.nw.cancel() }
                    return
                }
                self.receive()
            }
        }

        /// Answers every complete request in the buffer. Returns false once the connection should end.
        private func drain() -> Bool {
            let terminator = Data([13, 10, 13, 10])
            while true {
                guard let headerEnd = buffer.range(of: terminator) else {
                    if buffer.count > Self.maxHeaderBytes {
                        send(.text(431, "Headers too large"), close: true)
                        return false
                    }
                    return true
                }
                guard let head = String(data: buffer[buffer.startIndex ..< headerEnd.lowerBound], encoding: .utf8) else {
                    send(.text(400, "Bad request"), close: true)
                    return false
                }
                var lines = head.components(separatedBy: "\r\n")
                let requestLine = lines.removeFirst().split(separator: " ")
                guard requestLine.count >= 2 else {
                    send(.text(400, "Bad request"), close: true)
                    return false
                }
                var headers: [String: String] = [:]
                for line in lines {
                    guard let colon = line.firstIndex(of: ":") else { continue }
                    headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                }
                if headers["transfer-encoding"] != nil {
                    send(.text(411, "Content-Length required"), close: true)
                    return false
                }
                let length = Int(headers["content-length"] ?? "0") ?? -1
                guard length >= 0, length <= Self.maxBodyBytes else {
                    send(.text(413, "Body too large"), close: true)
                    return false
                }
                let bodyStart = headerEnd.upperBound
                guard buffer.endIndex - bodyStart >= length else { return true }
                let body = Data(buffer[bodyStart ..< bodyStart + length])
                buffer = Data(buffer[(bodyStart + length)...])

                var path = String(requestLine[1])
                if let query = path.firstIndex(of: "?") { path = String(path[..<query]) }
                let request = Request(method: String(requestLine[0]).uppercased(), path: path, headers: headers, body: body)
                let wantsClose = headers["connection"]?.lowercased() == "close"
                send(handler(request), close: wantsClose)
                if wantsClose { return false }
            }
        }

        private func send(_ response: Response, close: Bool) {
            var headers = response.headers
            headers["Content-Length"] = String(response.body.count)
            headers["Connection"] = close ? "close" : "keep-alive"
            var head = "HTTP/1.1 \(response.status) \(Self.reason(response.status))\r\n"
            for (name, value) in headers { head += "\(name): \(value)\r\n" }
            head += "\r\n"
            var data = Data(head.utf8)
            data.append(response.body)
            nw.send(content: data, completion: .contentProcessed { [weak self] _ in
                if close { self?.nw.cancel() }
            })
        }

        private static func reason(_ status: Int) -> String {
            switch status {
            case 200: return "OK"
            case 202: return "Accepted"
            case 204: return "No Content"
            case 400: return "Bad Request"
            case 401: return "Unauthorized"
            case 403: return "Forbidden"
            case 404: return "Not Found"
            case 405: return "Method Not Allowed"
            case 411: return "Length Required"
            case 413: return "Payload Too Large"
            case 415: return "Unsupported Media Type"
            case 431: return "Request Header Fields Too Large"
            default: return "Error"
            }
        }
    }
}
