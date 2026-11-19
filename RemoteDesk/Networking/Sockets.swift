import Darwin
import Foundation

enum SocketError: Error, LocalizedError {
    case resolve(String)
    case connect(String, Int32)
    case closed
    case timeout
    case io(Int32)

    var errorDescription: String? {
        switch self {
        case .resolve(let h): "Couldn't find an IPv4 address for \(h). Use the Mac's IP address."
        case .connect(let h, let e):
            e == ECONNREFUSED
                ? "\(h) refused the connection. Is Screen Sharing turned on in System Settings → General → Sharing?"
                : "Couldn't reach \(h): \(String(cString: strerror(e)))"
        case .closed: "The Mac closed the connection."
        case .timeout: "The Mac stopped responding."
        case .io(let e): "Network error: \(String(cString: strerror(e)))"
        }
    }
}

enum Net {
    /// IPv4 only: the media path is IPv4, so the control connection must match.
    static func resolveIPv4(_ host: String) throws -> in_addr {
        var addr = in_addr()
        if inet_pton(AF_INET, host, &addr) == 1 { return addr }
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_STREAM
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &res) == 0, let first = res else { throw SocketError.resolve(host) }
        defer { freeaddrinfo(res) }
        guard let sa = first.pointee.ai_addr else { throw SocketError.resolve(host) }
        return sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
    }

    static func sockaddr(_ addr: in_addr, port: UInt16) -> sockaddr_in {
        var sa = sockaddr_in()
        sa.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        sa.sin_family = sa_family_t(AF_INET)
        sa.sin_port = port.bigEndian
        sa.sin_addr = addr
        return sa
    }

    static func string(_ addr: in_addr) -> String {
        var a = addr
        var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        inet_ntop(AF_INET, &a, &buf, socklen_t(INET_ADDRSTRLEN))
        return String(cString: buf)
    }

    static func setTimeout(_ fd: Int32, _ option: Int32, seconds: Double) {
        var tv = timeval(tv_sec: Int(seconds), tv_usec: Int32((seconds - floor(seconds)) * 1_000_000))
        setsockopt(fd, SOL_SOCKET, option, &tv, socklen_t(MemoryLayout<timeval>.size))
    }
}

/// Blocking TCP socket. The session drives it from its own threads.
final class TCPSocket: @unchecked Sendable {
    private(set) var fd: Int32 = -1
    private let writeLock = NSLock()
    let hostLabel: String

    init(address: in_addr, port: UInt16, label: String, timeout: Double = 10) throws {
        hostLabel = label
        fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { throw SocketError.io(errno) }
        var one: Int32 = 1
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

        // Non-blocking connect with timeout, then back to blocking.
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        var sa = Net.sockaddr(address, port: port)
        let rc = withUnsafePointer(to: &sa) {
            $0.withMemoryRebound(to: Darwin.sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if rc != 0 {
            guard errno == EINPROGRESS else { let e = errno; close(); throw SocketError.connect(label, e) }
            var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let ready = poll(&pfd, 1, Int32(timeout * 1000))
            if ready <= 0 { close(); throw SocketError.connect(label, ETIMEDOUT) }
            var err: Int32 = 0
            var len = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len)
            if err != 0 { close(); throw SocketError.connect(label, err) }
        }
        _ = fcntl(fd, F_SETFL, flags & ~O_NONBLOCK)
        setReadTimeout(15)
    }

    func setReadTimeout(_ seconds: Double) { Net.setTimeout(fd, SO_RCVTIMEO, seconds: seconds) }

    func send(_ data: Data) throws {
        writeLock.lock(); defer { writeLock.unlock() }
        try data.withUnsafeBytes { buf in
            var off = 0
            while off < buf.count {
                let n = Darwin.send(fd, buf.baseAddress! + off, buf.count - off, 0)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw SocketError.io(errno)
                }
                off += n
            }
        }
    }

    /// Reads exactly `n` bytes (respecting the read timeout).
    func recvExact(_ n: Int) throws -> Data {
        var out = Data(count: n)
        var got = 0
        try out.withUnsafeMutableBytes { buf in
            while got < n {
                let r = Darwin.recv(fd, buf.baseAddress! + got, n - got, 0)
                if r == 0 { throw SocketError.closed }
                if r < 0 {
                    if errno == EINTR { continue }
                    if errno == EAGAIN || errno == EWOULDBLOCK { throw SocketError.timeout }
                    throw SocketError.io(errno)
                }
                got += r
            }
        }
        return out
    }

    /// Reads whatever is available (up to `max`). Returns nil on timeout.
    func recvSome(max: Int = 65536) throws -> Data? {
        var buf = Data(count: max)
        let r = buf.withUnsafeMutableBytes { Darwin.recv(fd, $0.baseAddress!, max, 0) }
        if r == 0 { throw SocketError.closed }
        if r < 0 {
            if errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR { return nil }
            throw SocketError.io(errno)
        }
        return buf.prefix(r)
    }

    /// Abortive close (RST). screensharingd drops a wedged agent much faster than after a FIN.
    func reset() {
        writeLock.lock()
        if fd >= 0 {
            var lg = linger(l_onoff: 1, l_linger: 0)
            setsockopt(fd, SOL_SOCKET, SO_LINGER, &lg, socklen_t(MemoryLayout<linger>.size))
            Darwin.close(fd)
            fd = -1
        }
        writeLock.unlock()
    }

    func close() {
        writeLock.lock(); defer { writeLock.unlock() }
        if fd >= 0 {
            shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
            fd = -1
        }
    }

    deinit { close() }
}

/// UDP socket bound to a fixed local port and "connected" to the Mac's matching port.
/// Apple streams symmetrically: its 5901 → our 5901 (video), its 5900 → our 5900 (audio + RTCP).
final class UDPSocket: @unchecked Sendable {
    private(set) var fd: Int32 = -1
    private let remote: sockaddr_in
    private var thread: Thread?
    private var running = false

    init(localPort: UInt16, remote addr: in_addr, remotePort: UInt16) throws {
        remote = Net.sockaddr(addr, port: remotePort)
        fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { throw SocketError.io(errno) }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &one, socklen_t(MemoryLayout<Int32>.size))
        var rcv: Int32 = 8 * 1024 * 1024
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &rcv, socklen_t(MemoryLayout<Int32>.size))
        var local = Net.sockaddr(in_addr(s_addr: 0), port: localPort)
        let rc = withUnsafePointer(to: &local) {
            $0.withMemoryRebound(to: Darwin.sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard rc == 0 else {
            let e = errno
            Darwin.close(fd)
            fd = -1
            throw SocketError.io(e)
        }
        Net.setTimeout(fd, SO_RCVTIMEO, seconds: 0.25)
    }

    func send(_ data: Data) {
        guard fd >= 0 else { return }
        var r = remote
        data.withUnsafeBytes { buf in
            withUnsafePointer(to: &r) {
                $0.withMemoryRebound(to: Darwin.sockaddr.self, capacity: 1) {
                    _ = sendto(fd, buf.baseAddress, buf.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }

    /// Starts a high-priority receive thread. Only datagrams from the Mac's address are delivered.
    func startReceiving(name: String, _ handler: @escaping (Data) -> Void) {
        running = true
        let fd = self.fd
        let remoteAddr = remote.sin_addr.s_addr
        let t = Thread { [weak self] in
            var buf = [UInt8](repeating: 0, count: 65536)
            var from = sockaddr_in()
            while self?.running == true {
                var len = socklen_t(MemoryLayout<sockaddr_in>.size)
                let n = buf.withUnsafeMutableBytes { b in
                    withUnsafeMutablePointer(to: &from) {
                        $0.withMemoryRebound(to: Darwin.sockaddr.self, capacity: 1) {
                            recvfrom(fd, b.baseAddress, b.count, 0, $0, &len)
                        }
                    }
                }
                if n <= 0 { continue }
                if from.sin_addr.s_addr != remoteAddr { continue }
                handler(Data(buf[0 ..< n]))
            }
        }
        t.name = name
        t.qualityOfService = .userInteractive
        thread = t
        t.start()
    }

    func close() {
        running = false
        if fd >= 0 {
            Darwin.close(fd)
            fd = -1
        }
    }

    deinit { close() }
}
