import Foundation

public struct HTTPRequest: Sendable, Hashable {
    public let method: String
    public let target: String
    public let version: String
    /// Header names lower-cased.
    public let headers: [String: String]
    /// Present only for POST, which only registered routes accept (`Router.post`).
    public var body: Data

    public init(method: String, target: String, version: String = "HTTP/1.1", headers: [String: String] = [:], body: Data = Data()) {
        self.method = method
        self.target = target
        self.version = version
        self.headers = headers
        self.body = body
    }

    public var contentLength: Int { Int(headers["content-length"] ?? "") ?? 0 }

    /// Query parameters, percent-decoded; the last one wins on repeats.
    public var query: [String: String] {
        guard let raw = target.split(separator: "?", maxSplits: 1).dropFirst().first else { return [:] }
        var result: [String: String] = [:]
        for pair in raw.split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let key = String(kv[0]).removingPercentEncoding ?? String(kv[0])
            result[key] = kv.count > 1 ? (String(kv[1]).removingPercentEncoding ?? String(kv[1])) : ""
        }
        return result
    }

    /// Percent-decoded path without the query string.
    public var path: String {
        let raw = target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? target
        return raw.removingPercentEncoding ?? raw
    }

    public var keepAlive: Bool {
        if version == "HTTP/1.0" {
            return headers["connection"]?.lowercased() == "keep-alive"
        }
        return headers["connection"]?.lowercased() != "close"
    }
}

public enum HTTPBody: Sendable {
    case empty
    /// Small bodies only (≤ 1 MiB).
    case data(Data)
    /// Streamed in chunks; `range` is the inclusive byte window served (nil = whole file).
    case file(URL, range: ClosedRange<Int64>?, totalSize: Int64)
}

public struct HTTPResponse: Sendable {
    public var status: Int
    public var headers: [(String, String)]
    public var body: HTTPBody
    /// True when the response represents an immutable game asset safe for the server's small-file LRU cache.
    public var isCacheable: Bool = false

    public init(status: Int, headers: [(String, String)] = [], body: HTTPBody = .empty, isCacheable: Bool = false) {
        self.status = status
        self.headers = headers
        self.body = body
        self.isCacheable = isCacheable
    }

    public static func text(_ status: Int, _ message: String) -> HTTPResponse {
        HTTPResponse(status: status, headers: [("Content-Type", "text/plain; charset=utf-8")], body: .data(Data(message.utf8)))
    }

    public var contentLength: Int64 {
        switch body {
        case .empty: 0
        case let .data(d): Int64(d.count)
        case let .file(_, range, total): range.map { $0.upperBound - $0.lowerBound + 1 } ?? total
        }
    }

    static func reason(_ status: Int) -> String {
        switch status {
        case 200: "OK"
        case 206: "Partial Content"
        case 400: "Bad Request"
        case 403: "Forbidden"
        case 404: "Not Found"
        case 405: "Method Not Allowed"
        case 409: "Conflict"
        case 413: "Content Too Large"
        case 416: "Range Not Satisfiable"
        case 429: "Too Many Requests"
        case 431: "Request Header Fields Too Large"
        case 500: "Internal Server Error"
        case 503: "Service Unavailable"
        default: "Status \(status)"
        }
    }
}

public enum HTTPParseError: Error, Equatable, Sendable {
    case headersTooLarge
    case bodyTooLarge
    case malformed(String)
    case incomplete
}

/// Incremental HTTP/1.1 request-head parser. Only POST may carry a body, with a `Content-Length` up to `bodyCap`
/// (no chunked uploads); the connection reads it after the head.
public enum HTTPRequestParser {
    public static let headerCap = 8 << 10
    public static let bodyCap = 64 << 20

    /// Returns the request and the number of bytes consumed, or `.incomplete` when more bytes are needed.
    /// Set `maxBody` to `Int64.max` (or a larger cap) for streaming upload endpoints that write straight to disk.
    public static func parse(_ buffer: Data, maxBody: Int64 = Int64(bodyCap)) throws -> (HTTPRequest, Int) {
        guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else {
            if buffer.count > headerCap {
                throw HTTPParseError.headersTooLarge
            }
            throw HTTPParseError.incomplete
        }
        let headBytes = buffer[buffer.startIndex ..< end.lowerBound]
        if headBytes.count > headerCap {
            throw HTTPParseError.headersTooLarge
        }
        guard let head = String(bytes: headBytes, encoding: .utf8) else { throw HTTPParseError.malformed("non-UTF-8 header") }
        var lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ", omittingEmptySubsequences: false)
        guard requestLine.count == 3, !requestLine[1].isEmpty,
              requestLine[2].hasPrefix("HTTP/1.") else { throw HTTPParseError.malformed("request line") }
        var headers: [String: String] = [:]
        for line in lines where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { throw HTTPParseError.malformed("header line") }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            guard !name.isEmpty,
                  name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" })
            else { throw HTTPParseError.malformed("header name") }
            headers[name] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        if headers["transfer-encoding"] != nil {
            throw HTTPParseError.malformed("request body not accepted")
        }
        if let raw = headers["content-length"] {
            guard let length = Int64(raw), length >= 0 else { throw HTTPParseError.malformed("content-length") }
            if length > 0, requestLine[0] != "POST" {
                throw HTTPParseError.malformed("request body not accepted")
            }
            if length > maxBody {
                throw HTTPParseError.bodyTooLarge
            }
        }
        let request = HTTPRequest(
            method: String(requestLine[0]),
            target: String(requestLine[1]),
            version: String(requestLine[2]),
            headers: headers
        )
        return (request, end.upperBound - buffer.startIndex)
    }
}

/// `Range: bytes=a-b | a- | -n` for a resource of `size` bytes. Nil = no header; `.unsatisfiable` → 416.
public enum ByteRange {
    public enum Parsed: Equatable, Sendable { case satisfiable(ClosedRange<Int64>), unsatisfiable, ignore }

    public static func parse(_ header: String?, size: Int64) -> Parsed {
        guard let header, header.hasPrefix("bytes=") else { return .ignore }
        let spec = header.dropFirst(6).trimmingCharacters(in: .whitespaces)
        if spec.contains(",") {
            return .ignore
        } // multiple ranges: serve the whole file
        let parts = spec.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return .unsatisfiable }
        let lhs = parts[0], rhs = parts[1]
        guard lhs.allSatisfy(\.isASCII) && lhs.allSatisfy(\.isNumber),
              rhs.allSatisfy(\.isASCII) && rhs.allSatisfy(\.isNumber) else { return .unsatisfiable }
        guard size > 0 else { return .unsatisfiable }
        switch (lhs.isEmpty ? nil : Int64(lhs), rhs.isEmpty ? nil : Int64(rhs)) {
        case let (a?, b?): return a >= 0 && a <= b && a < size ? .satisfiable(a ... min(b, size - 1)) : .unsatisfiable
        case let (a?, nil): return a >= 0 && a < size ? .satisfiable(a ... size - 1) : .unsatisfiable
        case let (nil, n?): return n > 0 ? .satisfiable(max(0, size - n) ... size - 1) : .unsatisfiable
        default: return .unsatisfiable
        }
    }
}
