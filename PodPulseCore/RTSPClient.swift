import Foundation

public struct RTSPResponse {
    public let statusCode: Int
    public let reason: String
    public let headers: [String: String]
    public let body: Data
}

/// HTTP/1.1 (pairing) + RTSP/1.0 (AirPlay 2 session control) framing over TCP + optional HAPSession encryption.
public final class RTSPClient {
    private let socket: TCPClientSocket
    private var hap: HAPSession?
    private var readBuffer = Data()
    private let lock = NSLock()

    public let sessionID: UInt32
    public let dacpID: String
    public let activeRemote: UInt32
    public var sharedSecret: Data = Data()
    private var cseq: Int = 0

    public var rtspURI: String {
        let ip = socket.localAddress.contains(":") ? "[\(socket.localAddress)]" : socket.localAddress
        return "rtsp://\(ip)/\(sessionID)"
    }

    public var localAddress: String { socket.localAddress }
    public var isIPv6: Bool { socket.localAddress.contains(":") }

    public init(socket: TCPClientSocket) {
        self.socket = socket
        self.sessionID = UInt32.random(in: 100_000...UInt32.max)
        self.dacpID = String(format: "%016llX", UInt64.random(in: 1...UInt64.max))
        self.activeRemote = UInt32.random(in: 1...UInt32.max)
    }

    public func enableEncryption(writeKey: Data, readKey: Data) {
        lock.lock()
        defer { lock.unlock() }
        self.hap = HAPSession(outKey: writeKey, inKey: readKey)
    }

    /// Plain HTTP/1.1 request used during HAP transient pairing (before encryption is enabled).
    public func httpRequest(
        method: String,
        uri: String,
        headers: [(String, String)] = [],
        body: Data? = nil,
        timeoutSeconds: TimeInterval = 5.0
    ) throws -> RTSPResponse {
        lock.lock()
        defer { lock.unlock() }

        var head = "\(method) \(uri) HTTP/1.1\r\n"
        head += "User-Agent: AirPlay/320.20\r\n"
        head += "Connection: keep-alive\r\n"
        head += "X-Apple-HKP: 4\r\n"
        for (k, v) in headers {
            head += "\(k): \(v)\r\n"
        }
        if let body {
            head += "Content-Type: application/octet-stream\r\n"
            head += "Content-Length: \(body.count)\r\n"
        }
        head += "\r\n"

        var raw = Data(head.utf8)
        if let body { raw.append(body) }
        try sendRaw(raw)
        return try readResponseLocked(expectedCSeq: nil, timeoutSeconds: timeoutSeconds)
    }

    /// RTSP/1.0 request sent after HAP encryption is enabled.
    public func rtspRequest(
        method: String,
        uri: String? = nil,
        extraHeaders: [(String, String)] = [],
        contentType: String? = nil,
        body: Data? = nil,
        timeoutSeconds: TimeInterval = 5.0,
        allowNon200: Bool = false
    ) throws -> RTSPResponse {
        lock.lock()
        defer { lock.unlock() }

        cseq += 1
        let thisCSeq = cseq
        let targetURI = uri ?? rtspURI

        var head = "\(method) \(targetURI) RTSP/1.0\r\n"
        head += "User-Agent: AirPlay/745.83.1\r\n"
        head += "CSeq: \(thisCSeq)\r\n"
        head += "DACP-ID: \(dacpID)\r\n"
        head += "Active-Remote: \(activeRemote)\r\n"
        head += "Client-Instance: \(dacpID)\r\n"
        for (k, v) in extraHeaders {
            head += "\(k): \(v)\r\n"
        }
        if let body, let contentType {
            head += "Content-Type: \(contentType)\r\n"
            head += "Content-Length: \(body.count)\r\n"
        }
        head += "\r\n"

        var raw = Data(head.utf8)
        if let body { raw.append(body) }
        try sendRaw(raw)

        let resp = try readResponseLocked(expectedCSeq: thisCSeq, timeoutSeconds: timeoutSeconds)
        if !allowNon200 && resp.statusCode != 200 {
            throw AirPlay2Error.rtspError(resp.statusCode, "\(method) \(targetURI) -> \(resp.reason)")
        }
        return resp
    }

    public func rtspPlistRequest(
        method: String,
        uri: String? = nil,
        extraHeaders: [(String, String)] = [],
        plistDictionary: [String: Any],
        timeoutSeconds: TimeInterval = 5.0
    ) throws -> RTSPResponse {
        let data = try PropertyListSerialization.data(
            fromPropertyList: plistDictionary,
            format: .binary,
            options: 0
        )
        return try rtspRequest(
            method: method,
            uri: uri,
            extraHeaders: extraHeaders,
            contentType: "application/x-apple-binary-plist",
            body: data,
            timeoutSeconds: timeoutSeconds
        )
    }

    public static func decodePlist(_ data: Data) throws -> [String: Any] {
        let obj = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        guard let dict = obj as? [String: Any] else {
            throw AirPlay2Error.protocolError("返回体不是合法的 Binary Plist 字典")
        }
        return dict
    }

    private func sendRaw(_ plain: Data) throws {
        let wire: Data
        if let hap {
            wire = try hap.encrypt(plain)
        } else {
            wire = plain
        }
        try socket.send(wire)
    }

    private func readResponseLocked(expectedCSeq: Int?, timeoutSeconds: TimeInterval) throws -> RTSPResponse {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        let separator = Data([0x0D, 0x0A, 0x0D, 0x0A])

        while true {
            if let range = readBuffer.range(of: separator) {
                let headerData = readBuffer[readBuffer.startIndex..<range.lowerBound]
                guard let headerString = String(data: headerData, encoding: .utf8) else {
                    throw AirPlay2Error.protocolError("无法解码 RTSP 响应头")
                }
                let lines = headerString.components(separatedBy: "\r\n")
                guard let statusLine = lines.first else {
                    throw AirPlay2Error.protocolError("空响应头")
                }
                let statusParts = statusLine.split(separator: " ", maxSplits: 2)
                let code = statusParts.count >= 2 ? (Int(statusParts[1]) ?? 0) : 0
                let reason = statusParts.count >= 3 ? String(statusParts[2]) : ""

                var headers: [String: String] = [:]
                for line in lines.dropFirst() {
                    if let colon = line.firstIndex(of: ":") {
                        let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                        let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                        headers[key] = val
                    }
                }
                let contentLength = Int(headers["content-length"] ?? "0") ?? 0
                let totalNeeded = range.upperBound - readBuffer.startIndex + contentLength

                if readBuffer.count >= totalNeeded {
                    let bodyStart = range.upperBound
                    let bodyEnd = bodyStart + contentLength
                    let body = Data(readBuffer[bodyStart..<bodyEnd])
                    readBuffer = Data(readBuffer[bodyEnd...])

                    // Skip stale RTSP responses from previous timed-out CSeq
                    if let expectedCSeq, let respCSeqStr = headers["cseq"], let respCSeq = Int(respCSeqStr), respCSeq < expectedCSeq {
                        continue
                    }
                    return RTSPResponse(statusCode: code, reason: reason, headers: headers, body: body)
                }
            }

            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 {
                throw AirPlay2Error.network("RTSP 响应超时")
            }
            let chunk = try socket.receive(maxBytes: 8192, timeoutSeconds: min(remaining, 1.0))
            if let hap {
                let plain = try hap.decrypt(chunk)
                readBuffer.append(plain)
            } else {
                readBuffer.append(chunk)
            }
        }
    }

    public func close() {
        socket.close()
    }
}
