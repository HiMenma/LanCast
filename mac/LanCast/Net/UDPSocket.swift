// POSIX UDP socket wrapper with a GCD read source and fixed socket buffers.
import Foundation
import Darwin

final class UDPSocket {
    // fd/closed/enobufsCount are touched from the send queues (media + feedback)
    // and from close() on the main thread, so they are guarded by `lock`.
    private let lock = NSLock()
    private var _fd: Int32 = -1
    var fd: Int32 {
        lock.lock(); defer { lock.unlock() }
        return _fd
    }
    private var source: DispatchSourceRead?
    let queue: DispatchQueue
    private(set) var localPort: UInt16 = 0
    var onPacket: ((Data, sockaddr_in) -> Void)?
    private var _closed = false
    private var _enobufsCount: UInt64 = 0
    var enobufsCount: UInt64 {
        lock.lock(); defer { lock.unlock() }
        return _enobufsCount
    }

    init?(bindPort: UInt16, queue: DispatchQueue, reuseAddr: Bool = true, broadcast: Bool = false, rcvBuf: Int = 8 << 20, sndBuf: Int = 4 << 20) {
        self.queue = queue
        let s = socket(AF_INET, SOCK_DGRAM, 0)
        if s < 0 { return nil }
        var one: Int32 = 1
        if reuseAddr {
            setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(s, SOL_SOCKET, SO_REUSEPORT, &one, socklen_t(MemoryLayout<Int32>.size))
        }
        if broadcast {
            setsockopt(s, SOL_SOCKET, SO_BROADCAST, &one, socklen_t(MemoryLayout<Int32>.size))
        }
        var rcv = Int32(rcvBuf)
        var snd = Int32(sndBuf)
        setsockopt(s, SOL_SOCKET, SO_RCVBUF, &rcv, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(s, SOL_SOCKET, SO_SNDBUF, &snd, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = bindPort.bigEndian
        addr.sin_addr = in_addr(s_addr: INADDR_ANY)
        let br = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if br != 0 {
            Darwin.close(s)
            return nil
        }
        // Non-blocking.
        let flags = fcntl(s, F_GETFL, 0)
        _ = fcntl(s, F_SETFL, flags | O_NONBLOCK)
        // Determine the bound port (useful when bindPort == 0).
        var bound = sockaddr_in()
        var blen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(s, $0, &blen)
            }
        }
        self.localPort = UInt16(bigEndian: bound.sin_port)
        self._fd = s
        let src = DispatchSource.makeReadSource(fileDescriptor: s, queue: queue)
        src.setEventHandler { [weak self] in
            self?.drain()
        }
        src.setCancelHandler { [weak self] in
            guard let self = self else { return }
            self.lock.lock()
            let f = self._fd
            self._fd = -1
            self.lock.unlock()
            if f >= 0 { Darwin.close(f) }
        }
        self.source = src
        src.resume()
    }

    private func drain() {
        lock.lock()
        let closed = _closed
        let fd = _fd
        lock.unlock()
        if closed || fd < 0 { return }
        var buf = [UInt8](repeating: 0, count: 2048)
        var batch = 0
        while batch < 1024 {
            var addr = sockaddr_in()
            var alen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = buf.withUnsafeMutableBytes { raw -> Int in
                withUnsafeMutablePointer(to: &addr) { ap in
                    ap.withMemoryRebound(to: sockaddr.self, capacity: 1) { sap in
                        recvfrom(fd, raw.baseAddress, raw.count, 0, sap, &alen)
                    }
                }
            }
            if n < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK { break }
                if errno == EINTR { continue }
                break
            }
            if n > 0 {
                let data = Data(buf[0..<n])
                onPacket?(data, addr)
            }
            batch += 1
        }
    }

    @discardableResult
    func send(_ data: Data, ip: String, port: UInt16) -> Bool {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        if inet_pton(AF_INET, ip, &addr.sin_addr) != 1 { return false }
        return send(data, to: addr)
    }

    @discardableResult
    func send(_ data: Data, to addr: sockaddr_in) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if _closed || _fd < 0 { return false }
        let fd = _fd
        var a = addr
        let n = data.withUnsafeBytes { raw -> Int in
            withUnsafePointer(to: &a) { ap in
                ap.withMemoryRebound(to: sockaddr.self, capacity: 1) { sap in
                    sendto(fd, raw.baseAddress, raw.count, 0, sap, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        if n < 0 && (errno == EAGAIN || errno == ENOBUFS) {
            // Brief back-off on a full socket buffer; never block for long.
            usleep(200)
            var m = data.withUnsafeBytes { raw -> Int in
                withUnsafePointer(to: &a) { ap in
                    ap.withMemoryRebound(to: sockaddr.self, capacity: 1) { sap in
                        sendto(fd, raw.baseAddress, raw.count, 0, sap, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
            if m < 0 && errno == ENOBUFS {
                usleep(400)
                m = data.withUnsafeBytes { raw -> Int in
                    withUnsafePointer(to: &a) { ap in
                        ap.withMemoryRebound(to: sockaddr.self, capacity: 1) { sap in
                            sendto(fd, raw.baseAddress, raw.count, 0, sap, socklen_t(MemoryLayout<sockaddr_in>.size))
                        }
                    }
                }
            }
            if m != data.count { _enobufsCount += 1 }
            return m == data.count
        }
        return n == data.count
    }

    func close() {
        lock.lock()
        if _closed {
            lock.unlock()
            return
        }
        _closed = true
        let src = source
        source = nil
        lock.unlock()
        src?.cancel()
    }

    deinit {
        close()
    }
}

func sockaddrIP(_ addr: sockaddr_in) -> String {
    var a = addr.sin_addr
    var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
    inet_ntop(AF_INET, &a, &buf, socklen_t(INET_ADDRSTRLEN))
    return String(cString: buf)
}

func sockaddrPort(_ addr: sockaddr_in) -> UInt16 {
    UInt16(bigEndian: addr.sin_port)
}
