import CryptoKit
import Darwin
import Foundation
import GaugeCore
import Network
import ObjectiveC.runtime
import SQLite3

// MARK: - Temp Directory & SQLite Helpers

func makeTempDir(prefix: String = "gauge-test") throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

func makeTestKey(seed: String = "gauge-unit-test-key") -> SymmetricKey {
    SymmetricKey(data: Data(SHA256.hash(data: Data(seed.utf8))))
}

func makeTestStore(in dir: URL, directProxy: Bool = true) async throws -> SQLiteStore {
    let dbURL = dir.appendingPathComponent("quota.db")
    let store = try SQLiteStore(path: dbURL.path, key: makeTestKey())
    if directProxy {
        try await store.set(ProxyResolver.proxySettingKey, value: "direct")
    }
    return store
}

enum RawSQLite {
    static func exec(path: String, sql: String) throws {
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            throw SQLiteStoreError.openFailed("raw open failed: \(path)")
        }
        defer { sqlite3_close(db) }
        var errMsg: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &errMsg) != SQLITE_OK {
            let msg = errMsg.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(db))
            if let errMsg { sqlite3_free(errMsg) }
            throw SQLiteStoreError.executeFailed(msg)
        }
    }

    static func queryInt64(db: OpaquePointer, sql: String) throws -> Int64 {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw SQLiteStoreError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else {
            throw SQLiteStoreError.stepFailed(String(cString: sqlite3_errmsg(db)))
        }
        return sqlite3_column_int64(stmt, 0)
    }

    static func queryStrings(path: String, sql: String) throws -> [String] {
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            throw SQLiteStoreError.openFailed("readonly open failed: \(path)")
        }
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw SQLiteStoreError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        var out: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let c = sqlite3_column_text(stmt, 0) {
                out.append(String(cString: c))
            }
        }
        return out
    }
}

// MARK: - Async Serial Mutex (Env & Global HTTP Interception)

actor AsyncMutex {
    private var locked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func withLock<T: Sendable>(_ body: @Sendable () async throws -> T) async rethrows -> T {
        if locked {
            await withCheckedContinuation { cont in
                waiters.append(cont)
            }
        } else {
            locked = true
        }
        defer {
            if waiters.isEmpty {
                locked = false
            } else {
                waiters.removeFirst().resume()
            }
        }
        return try await body()
    }
}

enum TestLocks {
    static let env = AsyncMutex()
    static let http = AsyncMutex()
}

func withEnvironment<T: Sendable>(
    _ overrides: [String: String?],
    _ body: @Sendable () async throws -> T
) async rethrows -> T {
    try await TestLocks.env.withLock {
        var previous: [String: String?] = [:]
        for (k, v) in overrides {
            previous[k] = ProcessInfo.processInfo.environment[k]
            if let v {
                setenv(k, v, 1)
            } else {
                unsetenv(k)
            }
        }
        defer {
            for (k, old) in previous {
                if let old {
                    setenv(k, old, 1)
                } else {
                    unsetenv(k)
                }
            }
        }
        return try await body()
    }
}

// MARK: - Scoped URLProtocol Interceptor (Swizzles URLSessionConfiguration.ephemeral once)

struct CapturedHTTPRequest: Sendable {
    let url: URL
    let method: String
    let headers: [String: String]
    let body: Data
}

struct MockHTTPResponse: Sendable {
    let statusCode: Int
    let headers: [String: String]
    let body: Data

    init(statusCode: Int = 200, headers: [String: String] = ["Content-Type": "application/json"], body: Data = Data()) {
        self.statusCode = statusCode
        self.headers = headers
        self.body = body
    }

    init(statusCode: Int = 200, json: String, headers: [String: String] = ["Content-Type": "application/json"]) {
        self.init(statusCode: statusCode, headers: headers, body: Data(json.utf8))
    }
}

final class MockHTTPRegistry: @unchecked Sendable {
    typealias Matcher = @Sendable (URLRequest) -> Bool
    typealias Handler = @Sendable (CapturedHTTPRequest) throws -> MockHTTPResponse

    static let shared = MockHTTPRegistry()

    private let lock = NSLock()
    private var entries: [(matcher: Matcher, handler: Handler)] = []

    static let installOnce: Bool = {
        let cls: AnyClass = URLSessionConfiguration.self
        guard let orig = class_getClassMethod(cls, #selector(getter: URLSessionConfiguration.ephemeral)),
              let swizzled = class_getClassMethod(cls, #selector(getter: URLSessionConfiguration.gaugeTest_ephemeral))
        else { return false }
        method_exchangeImplementations(orig, swizzled)
        return true
    }()

    func set(matcher: @escaping Matcher, handler: @escaping Handler) {
        _ = Self.installOnce
        lock.withLock { entries.append((matcher, handler)) }
    }

    func clear() {
        lock.withLock { entries.removeAll() }
    }

    func match(_ request: URLRequest) -> Handler? {
        lock.withLock {
            for entry in entries.reversed() where entry.matcher(request) {
                return entry.handler
            }
            return nil
        }
    }
}

extension URLSessionConfiguration {
    @objc dynamic class var gaugeTest_ephemeral: URLSessionConfiguration {
        let cfg = Self.gaugeTest_ephemeral
        var classes = cfg.protocolClasses ?? []
        if !classes.contains(where: { $0 == MockURLProtocol.self }) {
            classes.insert(MockURLProtocol.self, at: 0)
            cfg.protocolClasses = classes
        }
        return cfg
    }
}

final class MockURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool {
        MockHTTPRegistry.shared.match(request) != nil
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = MockHTTPRegistry.shared.match(request), let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let body = Self.readBody(from: request)
        let captured = CapturedHTTPRequest(
            url: url,
            method: request.httpMethod ?? "GET",
            headers: request.allHTTPHeaderFields ?? [:],
            body: body
        )
        do {
            let reply = try handler(captured)
            guard let http = HTTPURLResponse(
                url: url, statusCode: reply.statusCode, httpVersion: "HTTP/1.1", headerFields: reply.headers
            ) else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
            if !reply.body.isEmpty {
                client?.urlProtocol(self, didLoad: reply.body)
            }
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}

    private static func readBody(from request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            if read > 0 { data.append(buffer, count: read) } else { break }
        }
        return data
    }
}

func withMockHTTP<T: Sendable>(
    matching: @escaping MockHTTPRegistry.Matcher = { req in
        guard let host = req.url?.host?.lowercased() else { return false }
        return host != "127.0.0.1" && host != "localhost" && host != "mock.example.test" && host != "www.google.com"
    },
    handler: @escaping MockHTTPRegistry.Handler,
    _ body: @Sendable () async throws -> T
) async rethrows -> T {
    try await TestLocks.http.withLock {
        MockHTTPRegistry.shared.clear()
        MockHTTPRegistry.shared.set(matcher: matching, handler: handler)
        defer { MockHTTPRegistry.shared.clear() }
        return try await body()
    }
}

// MARK: - Real Loopback TCP HTTP Server (127.0.0.1:0)

struct LoopbackRequest: Sendable {
    let method: String
    let target: String
    let headers: [String: String]
    let rawFirstLine: String
    let body: Data

    init(method: String, target: String, headers: [String: String], rawFirstLine: String, body: Data = Data()) {
        self.method = method
        self.target = target
        self.headers = headers
        self.rawFirstLine = rawFirstLine
        self.body = body
    }
}

struct LoopbackResponse: Sendable {
    let statusLine: String
    let headers: [String: String]
    let body: Data

    init(statusLine: String = "200 OK", headers: [String: String] = ["Content-Type": "application/json"], body: Data = Data()) {
        self.statusLine = statusLine
        self.headers = headers
        self.body = body
    }
}

final class LoopbackHTTPServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "com.gauge.tests.loopback")
    private let handler: @Sendable (LoopbackRequest) -> LoopbackResponse
    private let lock = NSLock()
    private var recorded: [LoopbackRequest] = []
    let port: UInt16

    var requests: [LoopbackRequest] { lock.withLock { recorded } }

    private init(listener: NWListener, port: UInt16, handler: @escaping @Sendable (LoopbackRequest) -> LoopbackResponse) {
        self.listener = listener
        self.port = port
        self.handler = handler
    }

    static func start(handler: @escaping @Sendable (LoopbackRequest) -> LoopbackResponse) async throws -> LoopbackHTTPServer {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: params)
        let queue = DispatchQueue(label: "com.gauge.tests.loopback.start")

        let serverBox = ServerBox()
        listener.newConnectionHandler = { conn in
            serverBox.server?.handle(conn)
        }

        let port: UInt16 = try await withCheckedThrowingContinuation { cont in
            let once = OneShotFlag()
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready where once.mark():
                    if let p = listener.port?.rawValue, p > 0 { cont.resume(returning: p) }
                    else { cont.resume(throwing: URLError(.cannotConnectToHost)) }
                case .failed(let err) where once.mark():
                    cont.resume(throwing: err)
                case .cancelled where once.mark():
                    cont.resume(throwing: URLError(.cancelled))
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }

        let server = LoopbackHTTPServer(listener: listener, port: port, handler: handler)
        serverBox.server = server
        return server
    }

    func stop() {
        listener.cancel()
    }

    private func handle(_ conn: NWConnection) {
        conn.start(queue: queue)
        receiveMore(conn, buffer: Data())
    }

    private func receiveMore(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] chunk, _, isComplete, _ in
            guard let self else { conn.cancel(); return }
            var acc = buffer
            if let chunk { acc.append(chunk) }
            let sep = Data("\r\n\r\n".utf8)
            if let headerEnd = acc.range(of: sep) {
                let headerText = String(decoding: acc[..<headerEnd.lowerBound], as: UTF8.self)
                let bodyStart = headerEnd.upperBound
                let lines = headerText.components(separatedBy: "\r\n")
                let first = lines.first ?? ""
                let parts = first.split(separator: " ")
                let method = parts.count > 0 ? String(parts[0]) : ""
                let target = parts.count > 1 ? String(parts[1]) : ""
                var headers: [String: String] = [:]
                for line in lines.dropFirst() where !line.isEmpty {
                    if let colon = line.firstIndex(of: ":") {
                        let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                        let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                        headers[k] = v
                    }
                }
                let expectedLength = Int(headers["content-length"] ?? "0") ?? 0
                let currentBodyLen = acc.count - bodyStart
                if currentBodyLen >= expectedLength || isComplete {
                    let body = expectedLength > 0
                        ? Data(acc[bodyStart..<min(acc.count, bodyStart + expectedLength)])
                        : Data()
                    let req = LoopbackRequest(method: method, target: target, headers: headers, rawFirstLine: first, body: body)
                    self.lock.withLock { self.recorded.append(req) }
                    let resp = self.handler(req)
                    var raw = "HTTP/1.1 \(resp.statusLine)\r\n"
                    for (k, v) in resp.headers {
                        raw += "\(k): \(v)\r\n"
                    }
                    raw += "Content-Length: \(resp.body.count)\r\nConnection: close\r\n\r\n"
                    var bytes = Data(raw.utf8)
                    bytes.append(resp.body)
                    conn.send(content: bytes, completion: .contentProcessed { _ in conn.cancel() })
                    return
                }
            }
            if isComplete {
                conn.cancel()
            } else {
                self.receiveMore(conn, buffer: acc)
            }
        }
    }
}

private final class OneShotFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func mark() -> Bool {
        lock.withLock {
            if done { return false }
            done = true
            return true
        }
    }
}

private final class ServerBox: @unchecked Sendable {
    private let lock = NSLock()
    private weak var ref: LoopbackHTTPServer?
    var server: LoopbackHTTPServer? {
        get { lock.withLock { ref } }
        set { lock.withLock { ref = newValue } }
    }
}

// MARK: - Thread-Safe Test Boxes

final class AtomicCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var val = 0
    @discardableResult func increment() -> Int { lock.withLock { val += 1; return val } }
    var value: Int { lock.withLock { val } }
}

final class LockedArray<Element: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Element] = []
    func append(_ item: Element) { lock.withLock { items.append(item) } }
    func clear() { lock.withLock { items.removeAll() } }
    var all: [Element] { lock.withLock { items } }
}

final class LockedValue<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var val: Value
    init(_ initial: Value) { self.val = initial }
    func get() -> Value { lock.withLock { val } }
    func set(_ newValue: Value) { lock.withLock { val = newValue } }
}
