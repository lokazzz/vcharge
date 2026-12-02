import Foundation

// Minimal HTTP/1.1 message model and an incremental, socket-free request parser (PID §6.8).
// Supported: request line, case-insensitive headers, Content-Length bodies, keep-alive/close, Expect: 100-continue.
// Not supported (rejected): chunked or other transfer codings, obs-fold header continuation lines.

/// Case-insensitive header list that preserves order and original spelling.
public struct HTTPHeaders: Sendable, Equatable {
    public struct Field: Sendable, Equatable {
        public var name: String
        public var value: String
    }

    public private(set) var fields: [Field] = []

    public init(_ pairs: [(String, String)] = []) {
        for (n, v) in pairs { add(n, v) }
    }

    public mutating func add(_ name: String, _ value: String) { fields.append(Field(name: name, value: value)) }

    /// First value for `name` (case-insensitive).
    public subscript(_ name: String) -> String? {
        fields.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    /// All values for `name` (case-insensitive).
    public func values(_ name: String) -> [String] {
        fields.filter { $0.name.caseInsensitiveCompare(name) == .orderedSame }.map(\.value)
    }

    /// Comma-separated tokens across all `name` headers, lower-cased (e.g. `Connection: keep-alive, Upgrade`).
    public func tokens(_ name: String) -> [String] {
        values(name).flatMap { $0.split(separator: ",") }.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
    }
}

public struct HTTPRequest: Sendable, Equatable {
    public var method: String
    /// Raw request target, e.g. `/v1/history?metric=level`.
    public var target: String
    /// Percent-decoded, non-empty path segments: `/v1/config/limit` → `["v1", "config", "limit"]`.
    public var pathSegments: [String]
    /// Decoded query parameters (last value wins).
    public var query: [String: String]
    public var version: String
    public var headers: HTTPHeaders
    public var body: Data
    /// Whether the connection may stay open after the response.
    public var keepAlive: Bool

    public var path: String { "/" + pathSegments.joined(separator: "/") }
}

public struct HTTPResponse: Sendable {
    public var status: Int
    public var headers: HTTPHeaders
    public var body: Data

    public init(status: Int, headers: HTTPHeaders = HTTPHeaders(), body: Data = Data()) {
        self.status = status; self.headers = headers; self.body = body
    }

    /// Serialises the response. `Content-Length` and `Connection` are added here.
    public func serialized(keepAlive: Bool) -> Data {
        var head = "HTTP/1.1 \(status) \(HTTPResponse.reason(status))\r\n"
        for f in headers.fields { head += "\(f.name): \(f.value)\r\n" }
        head += "Content-Length: \(body.count)\r\n"
        head += "Connection: \(keepAlive ? "keep-alive" : "close")\r\n\r\n"
        var data = Data(head.utf8)
        data.append(body)
        return data
    }

    public static func reason(_ status: Int) -> String {
        switch status {
        case 100: "Continue"
        case 200: "OK"
        case 201: "Created"
        case 204: "No Content"
        case 400: "Bad Request"
        case 401: "Unauthorized"
        case 403: "Forbidden"
        case 404: "Not Found"
        case 405: "Method Not Allowed"
        case 408: "Request Timeout"
        case 409: "Conflict"
        case 413: "Content Too Large"
        case 423: "Locked"
        case 429: "Too Many Requests"
        case 431: "Request Header Fields Too Large"
        case 500: "Internal Server Error"
        case 501: "Not Implemented"
        case 503: "Service Unavailable"
        case 505: "HTTP Version Not Supported"
        default: "Status \(status)"
        }
    }
}

public enum HTTPParseError: Error, Equatable, Sendable {
    case malformed(String)
    case headersTooLarge
    case bodyTooLarge(declared: Int)
    case unsupportedTransferEncoding
    case unsupportedVersion

    /// HTTP status used to reject the request.
    public var status: Int {
        switch self {
        case .malformed: 400
        case .headersTooLarge: 431
        case .bodyTooLarge: 413
        case .unsupportedTransferEncoding: 501
        case .unsupportedVersion: 505
        }
    }

    public var message: String {
        switch self {
        case .malformed(let why): "malformed request: \(why)"
        case .headersTooLarge: "request head too large"
        case .bodyTooLarge(let n): "request body of \(n) bytes exceeds the limit"
        case .unsupportedTransferEncoding: "Transfer-Encoding is not supported; send a Content-Length body"
        case .unsupportedVersion: "only HTTP/1.0 and HTTP/1.1 are supported"
        }
    }
}

public enum HTTPParseResult: Equatable, Sendable {
    /// More bytes are needed. `expectsContinue` is true once the head is complete and the client sent
    /// `Expect: 100-continue` (the server should then answer `100 Continue` once).
    case needMore(expectsContinue: Bool)
    case complete(HTTPRequest, consumed: Int)
    case failure(HTTPParseError)
}

public enum HTTPRequestParser {
    public static let defaultMaxHeadBytes = 16 * 1024
    public static let defaultMaxBodyBytes = 64 * 1024

    private static let crlfcrlf: [UInt8] = [13, 10, 13, 10]
    private static let tokenChars = Set("!#$%&'*+-.^_`|~0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ".utf8)

    /// Parses one request from the start of `buffer`.
    public static func parse(_ buffer: [UInt8], maxHeadBytes: Int = defaultMaxHeadBytes,
                             maxBodyBytes: Int = defaultMaxBodyBytes) -> HTTPParseResult {
        // Tolerate (RFC 9112 §2.2) a few empty lines before the request line.
        var start = 0
        while start + 1 < buffer.count, buffer[start] == 13, buffer[start + 1] == 10, start < 8 { start += 2 }

        guard let headEnd = find(crlfcrlf, in: buffer, from: start) else {
            return buffer.count - start > maxHeadBytes ? .failure(.headersTooLarge) : .needMore(expectsContinue: false)
        }
        if headEnd - start > maxHeadBytes { return .failure(.headersTooLarge) }

        // Reject control characters (other than HTAB) inside the head; CR/LF only as line terminators.
        var lines: [String] = []
        var lineStart = start
        var i = start
        while i < headEnd {
            let b = buffer[i]
            if b == 13 {
                guard buffer[i + 1] == 10 else { return .failure(.malformed("bare CR in head")) }
                lines.append(String(decoding: buffer[lineStart..<i], as: UTF8.self))
                i += 2; lineStart = i
                continue
            }
            if b == 10 { return .failure(.malformed("bare LF in head")) }
            if (b < 0x20 && b != 9) || b == 0x7f { return .failure(.malformed("control character in head")) }
            i += 1
        }
        lines.append(String(decoding: buffer[lineStart..<headEnd], as: UTF8.self))

        // Request line.
        let parts = lines[0].split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return .failure(.malformed("invalid request line")) }
        let method = String(parts[0]), target = String(parts[1]), version = String(parts[2])
        guard !method.isEmpty, method.utf8.allSatisfy({ $0 >= 65 && $0 <= 90 }) else {
            return .failure(.malformed("invalid method"))
        }
        guard version.hasPrefix("HTTP/") else { return .failure(.malformed("invalid HTTP version")) }
        guard version == "HTTP/1.1" || version == "HTTP/1.0" else { return .failure(.unsupportedVersion) }
        guard target.hasPrefix("/"), !target.contains(where: { $0 == " " }) else {
            return .failure(.malformed("request target must be an absolute path"))
        }

        // Header fields.
        var headers = HTTPHeaders()
        for line in lines.dropFirst() {
            guard let first = line.utf8.first else { return .failure(.malformed("empty header line")) }
            if first == 32 || first == 9 { return .failure(.malformed("obsolete header folding")) }
            guard let colon = line.firstIndex(of: ":") else { return .failure(.malformed("header without ':'")) }
            let name = String(line[..<colon])
            guard !name.isEmpty, name.utf8.allSatisfy({ tokenChars.contains($0) }) else {
                return .failure(.malformed("invalid header name"))
            }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
            headers.add(name, value)
        }

        if !headers.values("Transfer-Encoding").isEmpty { return .failure(.unsupportedTransferEncoding) }

        // Content-Length: digits only; repeated values must agree.
        var contentLength = 0
        let lengths = headers.values("Content-Length").flatMap { $0.split(separator: ",") }
            .map { $0.trimmingCharacters(in: .whitespaces) }
        if !lengths.isEmpty {
            guard Set(lengths).count == 1, let text = lengths.first, !text.isEmpty, text.count <= 18,
                  text.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }), let n = Int(text) else {
                return .failure(.malformed("invalid Content-Length"))
            }
            contentLength = n
        }
        if contentLength > maxBodyBytes { return .failure(.bodyTooLarge(declared: contentLength)) }

        let bodyStart = headEnd + 4
        guard buffer.count - bodyStart >= contentLength else {
            let expects = headers.tokens("Expect").contains("100-continue")
            return .needMore(expectsContinue: expects)
        }

        // Target → path segments + query.
        var pathPart = Substring(target), queryPart: Substring = ""
        if let q = target.firstIndex(of: "?") { pathPart = target[..<q]; queryPart = target[target.index(after: q)...] }
        if let h = queryPart.firstIndex(of: "#") { queryPart = queryPart[..<h] }
        var segments: [String] = []
        for raw in pathPart.split(separator: "/") {
            guard let decoded = String(raw).removingPercentEncoding else { return .failure(.malformed("invalid percent-encoding in path")) }
            segments.append(decoded)
        }
        var query: [String: String] = [:]
        for pair in queryPart.split(separator: "&") where !pair.isEmpty {
            let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            func dec(_ s: Substring) -> String? { String(s).replacingOccurrences(of: "+", with: " ").removingPercentEncoding }
            guard let k = dec(kv[0]), let v = kv.count > 1 ? dec(kv[1]) : "" else {
                return .failure(.malformed("invalid percent-encoding in query"))
            }
            query[k] = v
        }

        let connection = headers.tokens("Connection")
        let keepAlive = version == "HTTP/1.1" ? !connection.contains("close") : connection.contains("keep-alive")

        let request = HTTPRequest(method: method, target: target, pathSegments: segments, query: query, version: version,
                                  headers: headers, body: Data(buffer[bodyStart..<(bodyStart + contentLength)]),
                                  keepAlive: keepAlive)
        return .complete(request, consumed: bodyStart + contentLength)
    }

    private static func find(_ needle: [UInt8], in haystack: [UInt8], from: Int) -> Int? {
        guard haystack.count >= needle.count + from else { return nil }
        var i = from
        let last = haystack.count - needle.count
        while i <= last {
            if haystack[i] == needle[0], haystack[i + 1] == needle[1], haystack[i + 2] == needle[2], haystack[i + 3] == needle[3] {
                return i
            }
            i += 1
        }
        return nil
    }
}
