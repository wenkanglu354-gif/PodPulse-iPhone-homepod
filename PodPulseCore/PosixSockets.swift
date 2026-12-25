import Darwin
import Foundation

/// Low-overhead POSIX TCP socket with connect/read/write timeouts and TCP_NODELAY.
public final class TCPClientSocket {
    private let lock = NSLock()
    private var fd: Int32 = -1
    public let localAddress: String
    public let remoteHost: String
    public let remotePort: UInt16

    public init(host: String, port: UInt16, timeoutSeconds: TimeInterval = 5.0) throws {
        self.remoteHost = host
        self.remotePort = port

        var hints = addrinfo()
        hints.ai_socktype = SOCK_STREAM
        hints.ai_protocol = IPPROTO_TCP
        hints.ai_family = AF_UNSPEC

        var res: UnsafeMutablePointer<addrinfo>?
        let status = getaddrinfo(host, String(port), &hints, &res)
        guard status == 0, let firstInfo = res else {
            let msg = String(cString: gai_strerror(status))
            throw AirPlay2Error.network("无法解析地址 \(host):\(port) (\(msg))")
        }
        defer { freeaddrinfo(res) }

        var connectedFD: Int32 = -1
        var lastErrno: Int32 = 0
        var chosenAddr = firstInfo

        // Prefer IPv4 first for HomePod local LAN compatibility
        var candidates: [UnsafeMutablePointer<addrinfo>] = []
        var cursor: UnsafeMutablePointer<addrinfo>? = firstInfo
        while let current = cursor {
            if current.pointee.ai_family == AF_INET {
                candidates.insert(current, at: 0)
            } else {
                candidates.append(current)
            }
            cursor = current.pointee.ai_next
        }

        for info in candidates {
            let sock = socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
            if sock < 0 {
                lastErrno = errno
                continue
            }
            var one: Int32 = 1
            setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(sock, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))

            // Non-blocking connect with poll timeout
            let flags = fcntl(sock, F_GETFL, 0)
            _ = fcntl(sock, F_SETFL, flags | O_NONBLOCK)
            let connRes = Darwin.connect(sock, info.pointee.ai_addr, info.pointee.ai_addrlen)
            if connRes == 0 {
                _ = fcntl(sock, F_SETFL, flags)
                connectedFD = sock
                chosenAddr = info
                break
            }
            if errno == EINPROGRESS {
                var pfd = pollfd(fd: sock, events: Int16(POLLOUT), revents: 0)
                let pr = poll(&pfd, 1, Int32(timeoutSeconds * 1000))
                if pr > 0 {
                    var soErr: Int32 = 0
                    var soLen = socklen_t(MemoryLayout<Int32>.size)
                    getsockopt(sock, SOL_SOCKET, SO_ERROR, &soErr, &soLen)
                    if soErr == 0 {
                        _ = fcntl(sock, F_SETFL, flags)
                        connectedFD = sock
                        chosenAddr = info
                        break
                    } else {
                        lastErrno = soErr
                    }
                } else {
                    lastErrno = ETIMEDOUT
                }
            } else {
                lastErrno = errno
            }
            Darwin.close(sock)
        }

        guard connectedFD >= 0 else {
            throw AirPlay2Error.network("连接 \(host):\(port) 失败 (\(String(cString: strerror(lastErrno))))")
        }

        self.fd = connectedFD
        self.localAddress = Self.extractLocalAddress(fd: connectedFD, family: chosenAddr.pointee.ai_family)
    }

    deinit { close() }

    private static func extractLocalAddress(fd: Int32, family: Int32) -> String {
        var storage = sockaddr_storage()
        var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let ok = withUnsafeMutablePointer(to: &storage) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len) == 0
            }
        }
        guard ok else { return "127.0.0.1" }
        var hostBuf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let nameOK = withUnsafePointer(to: &storage) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getnameinfo($0, len, &hostBuf, socklen_t(hostBuf.count), nil, 0, NI_NUMERICHOST) == 0
            }
        }
        if nameOK {
            let raw = String(cString: hostBuf)
            return raw.split(separator: "%").first.map(String.init) ?? raw
        }
        return "127.0.0.1"
    }

    public func send(_ data: Data) throws {
        let sock = currentFD()
        guard sock >= 0 else { throw AirPlay2Error.cancelled }
        try data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var sent = 0
            while sent < data.count {
                let n = Darwin.send(sock, base.advanced(by: sent), data.count - sent, 0)
                if n > 0 {
                    sent += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    throw AirPlay2Error.network("TCP 发送失败: \(String(cString: strerror(errno)))")
                }
            }
        }
    }

    public func receive(maxBytes: Int = 8192, timeoutSeconds: TimeInterval = 5.0) throws -> Data {
        let sock = currentFD()
        guard sock >= 0 else { throw AirPlay2Error.cancelled }

        var pfd = pollfd(fd: sock, events: Int16(POLLIN), revents: 0)
        let pr = poll(&pfd, 1, Int32(timeoutSeconds * 1000))
        if pr == 0 {
            throw AirPlay2Error.network("timed out")
        }
        if pr < 0 {
            if errno == EINTR { throw AirPlay2Error.network("timed out") }
            throw AirPlay2Error.network("TCP poll 失败: \(String(cString: strerror(errno)))")
        }

        var buffer = [UInt8](repeating: 0, count: maxBytes)
        let n = Darwin.recv(sock, &buffer, maxBytes, 0)
        if n == 0 {
            throw AirPlay2Error.network("远端已关闭连接")
        }
        if n < 0 {
            throw AirPlay2Error.network("TCP 读取失败: \(String(cString: strerror(errno)))")
        }
        return Data(buffer[0..<n])
    }

    private func currentFD() -> Int32 {
        lock.lock()
        defer { lock.unlock() }
        return fd
    }

    public func close() {
        lock.lock()
        let current = fd
        fd = -1
        lock.unlock()
        if current >= 0 {
            Darwin.shutdown(current, SHUT_RDWR)
            Darwin.close(current)
        }
    }
}

/// Low-latency POSIX UDP socket configured with WMM Voice priority (NET_SERVICE_TYPE_VO) for audio packets.
public final class UDPClientSocket {
    private let lock = NSLock()
    private var fd: Int32 = -1
    public let localPort: UInt16
    public let isIPv6: Bool

    public init(ipv6: Bool = false, lowLatencyVoiceQoS: Bool = true) throws {
        self.isIPv6 = ipv6
        let family = ipv6 ? AF_INET6 : AF_INET
        let sock = socket(family, SOCK_DGRAM, IPPROTO_UDP)
        guard sock >= 0 else {
            throw AirPlay2Error.network("创建 UDP socket 失败: \(String(cString: strerror(errno)))")
        }

        var one: Int32 = 1
        setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

        // Generous 256KB UDP buffers to prevent kernel drops during Wi-Fi bursts
        var bufSize: Int32 = 262_144
        setsockopt(sock, SOL_SOCKET, SO_SNDBUF, &bufSize, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(sock, SOL_SOCKET, SO_RCVBUF, &bufSize, socklen_t(MemoryLayout<Int32>.size))

        if lowLatencyVoiceQoS {
            // Use WMM Audio/Video (AV) queue — unlike VO/DSCP EF (which tiny router queues throttle at 1.4Mbps),
            // AV is built for continuous high-bitrate real-time audio streams with low jitter.
            var svc = Int32(NET_SERVICE_TYPE_AV)
            setsockopt(sock, SOL_SOCKET, SO_NET_SERVICE_TYPE, &svc, socklen_t(MemoryLayout<Int32>.size))
        }

        // Bind to ephemeral port
        let bindRes: Int32
        if ipv6 {
            var addr = sockaddr_in6()
            addr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            addr.sin6_family = sa_family_t(AF_INET6)
            addr.sin6_port = 0
            addr.sin6_addr = in6addr_any
            bindRes = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
        } else {
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = 0
            addr.sin_addr = in_addr(s_addr: INADDR_ANY)
            bindRes = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }

        guard bindRes == 0 else {
            let err = String(cString: strerror(errno))
            Darwin.close(sock)
            throw AirPlay2Error.network("UDP bind 失败: \(err)")
        }

        var boundStorage = sockaddr_storage()
        var boundLen = socklen_t(MemoryLayout<sockaddr_storage>.size)
        _ = withUnsafeMutablePointer(to: &boundStorage) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(sock, $0, &boundLen)
            }
        }

        let port: UInt16
        if ipv6 {
            port = withUnsafePointer(to: &boundStorage) {
                $0.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) {
                    UInt16(bigEndian: $0.pointee.sin6_port)
                }
            }
        } else {
            port = withUnsafePointer(to: &boundStorage) {
                $0.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                    UInt16(bigEndian: $0.pointee.sin_port)
                }
            }
        }

        self.fd = sock
        self.localPort = port
    }

    deinit { close() }

    public static func resolveAddress(host: String, port: UInt16, preferIPv6: Bool = false) throws -> sockaddr_storage {
        var hints = addrinfo()
        hints.ai_socktype = SOCK_DGRAM
        hints.ai_family = preferIPv6 ? AF_INET6 : AF_INET
        var res: UnsafeMutablePointer<addrinfo>?
        let st = getaddrinfo(host, String(port), &hints, &res)
        guard st == 0, let first = res else {
            throw AirPlay2Error.network("解析 UDP 目标 \(host):\(port) 失败")
        }
        defer { freeaddrinfo(res) }
        var storage = sockaddr_storage()
        memcpy(&storage, first.pointee.ai_addr, Int(first.pointee.ai_addrlen))
        return storage
    }

    public func connect(host: String, port: UInt16) throws {
        let sock = currentFD()
        guard sock >= 0 else { throw AirPlay2Error.cancelled }
        var storage = try Self.resolveAddress(host: host, port: port, preferIPv6: isIPv6)
        let len = socklen_t(isIPv6 ? MemoryLayout<sockaddr_in6>.size : MemoryLayout<sockaddr_in>.size)
        let res = withUnsafePointer(to: &storage) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(sock, $0, len)
            }
        }
        guard res == 0 else {
            throw AirPlay2Error.network("UDP connect \(host):\(port) 失败: \(String(cString: strerror(errno)))")
        }
    }

    public func sendConnected(_ data: Data) throws {
        let sock = currentFD()
        guard sock >= 0 else { throw AirPlay2Error.cancelled }
        let n = data.withUnsafeBytes { buf -> ssize_t in
            guard let base = buf.baseAddress else { return 0 }
            return Darwin.send(sock, base, data.count, 0)
        }
        if n < 0 {
            throw AirPlay2Error.network("UDP send 失败 (\(errno)): \(String(cString: strerror(errno)))")
        }
    }

    public func send(_ data: Data, to destination: sockaddr_storage) throws {
        let sock = currentFD()
        guard sock >= 0 else { throw AirPlay2Error.cancelled }
        var dest = destination
        let len = socklen_t(dest.ss_family == sa_family_t(AF_INET6) ? MemoryLayout<sockaddr_in6>.size : MemoryLayout<sockaddr_in>.size)
        let n = data.withUnsafeBytes { buf -> ssize_t in
            guard let base = buf.baseAddress else { return 0 }
            return withUnsafePointer(to: &dest) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.sendto(sock, base, data.count, 0, $0, len)
                }
            }
        }
        if n < 0 {
            throw AirPlay2Error.network("UDP sendto 失败 (\(errno)): \(String(cString: strerror(errno)))")
        }
    }

    public func receive(maxBytes: Int = 2048, timeoutSeconds: TimeInterval = 0.25) -> (Data, sockaddr_storage)? {
        let sock = currentFD()
        guard sock >= 0 else { return nil }
        var pfd = pollfd(fd: sock, events: Int16(POLLIN), revents: 0)
        let pr = poll(&pfd, 1, max(1, Int32(timeoutSeconds * 1000)))
        guard pr > 0 else { return nil }

        var buffer = [UInt8](repeating: 0, count: maxBytes)
        var sender = sockaddr_storage()
        var senderLen = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let n = withUnsafeMutablePointer(to: &sender) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.recvfrom(sock, &buffer, maxBytes, 0, $0, &senderLen)
            }
        }
        guard n > 0 else { return nil }
        return (Data(buffer[0..<n]), sender)
    }

    private func currentFD() -> Int32 {
        lock.lock()
        defer { lock.unlock() }
        return fd
    }

    public func close() {
        lock.lock()
        let current = fd
        fd = -1
        lock.unlock()
        if current >= 0 {
            Darwin.close(current)
        }
    }
}
