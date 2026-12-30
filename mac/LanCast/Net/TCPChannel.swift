// TCP control channel built on Network.framework with length-prefixed framing.
import Foundation
import Network

final class TCPChannel {
    private let conn: NWConnection
    let queue: DispatchQueue
    private var parser = ControlFrameParser()
    var onFrame: ((UInt8, Data) -> Void)?
    var onClose: ((Error?) -> Void)?
    private var closed = false
    private var connectionStarted = false

    init(connection: NWConnection, queue: DispatchQueue) {
        self.conn = connection
        self.queue = queue
    }

    static func connect(host: String, port: UInt16, queue: DispatchQueue, timeout: TimeInterval = 5.0, completion: @escaping (Result<TCPChannel, Error>) -> Void) {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            completion(.failure(NSError(domain: "LanCast", code: 1, userInfo: [NSLocalizedDescriptionKey: "bad port"])))
            return
        }
        let params = NWParameters.tcp
        let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: params)
        let channel = TCPChannel(connection: conn, queue: queue)
        var done = false
        let lock = NSLock()
        conn.stateUpdateHandler = { state in
            switch state {
            case .ready:
                lock.lock()
                if done { lock.unlock(); return }
                done = true
                lock.unlock()
                completion(.success(channel))
                channel.startReceive()
            case .failed(let err):
                lock.lock()
                if done { lock.unlock(); return }
                done = true
                lock.unlock()
                completion(.failure(err))
            case .waiting(let err):
                // Surface connection refusal quickly.
                lock.lock()
                if done { lock.unlock(); return }
                done = true
                lock.unlock()
                conn.cancel()
                completion(.failure(err))
            case .cancelled:
                lock.lock()
                if done { lock.unlock(); return }
                done = true
                lock.unlock()
                completion(.failure(NSError(domain: "LanCast", code: 2, userInfo: [NSLocalizedDescriptionKey: "cancelled"])))
            default:
                break
            }
        }
        channel.connectionStarted = true
        conn.start(queue: queue)
        queue.asyncAfter(deadline: .now() + timeout) {
            lock.lock()
            if done { lock.unlock(); return }
            done = true
            lock.unlock()
            conn.cancel()
            completion(.failure(NSError(domain: "LanCast", code: 3, userInfo: [NSLocalizedDescriptionKey: "connect timeout"])))
        }
    }

    func startReceive() {
        queue.async { [weak self] in
            guard let self = self else { return }
            if !self.connectionStarted {
                self.connectionStarted = true
                self.conn.start(queue: self.queue)
            }
            self.startReceiveOnQueue()
        }
    }

    private func startReceiveOnQueue() {
        if closed { return }
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self = self else { return }
            if let data = data, !data.isEmpty {
                self.parser.append(data)
                while let (t, p) = self.parser.next() {
                    self.onFrame?(t, p)
                }
            }
            if isComplete || error != nil {
                if !self.closed {
                    self.closed = true
                    self.onClose?(error)
                }
                return
            }
            self.startReceiveOnQueue()
        }
    }

    func send(frame: Data) {
        if closed { return }
        // NWConnection.send must be serialized with startReceive/cancel; run all
        // sends on this channel's serial queue to avoid protocol stream corruption.
        queue.async { [weak self] in
            guard let self = self, !self.closed else { return }
            self.conn.send(content: frame, completion: .contentProcessed { _ in })
        }
    }

    func send(msgType: UInt8, payload: Data = Data()) {
        send(frame: encodeControlFrame(msgType: msgType, payload: payload))
    }

    func sendJSON<T: Encodable>(_ msgType: UInt8, _ value: T) {
        if let frame = try? encodeControlJSON(msgType, value) {
            send(frame: frame)
        }
    }

    func close() {
        if closed { return }
        closed = true
        conn.cancel()
    }

    var remoteDescription: String {
        "\(conn.endpoint)"
    }
}

final class TCPListener {
    private var listener: NWListener?
    private let queue: DispatchQueue
    var onConnection: ((NWConnection) -> Void)?
    var onError: ((Error) -> Void)?
    private(set) var port: UInt16

    init(port: UInt16, queue: DispatchQueue) throws {
        self.port = port
        self.queue = queue
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw NSError(domain: "LanCast", code: 1, userInfo: [NSLocalizedDescriptionKey: "bad port"])
        }
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        let l = try NWListener(using: params, on: nwPort)
        l.newConnectionHandler = { [weak self] conn in
            self?.onConnection?(conn)
        }
        l.stateUpdateHandler = { [weak self] state in
            if case .failed(let err) = state {
                self?.onError?(err)
            }
        }
        self.listener = l
    }

    func start() {
        listener?.start(queue: queue)
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }
}
