import Darwin
import Foundation
import SystemConfiguration

public enum ProxyError: Error, LocalizedError, Sendable {
    case invalidURL(String)
    public var errorDescription: String? { switch self { case .invalidURL(let msg): msg } }
}

/// Trust delegate strictly scoped to `127.0.0.1` for local IDE self-signed TLS endpoints.
private final class LocalLoopbackTrustDelegate: NSObject, URLSessionDelegate, Sendable {
    func urlSession(
        _ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           challenge.protectionSpace.host == "127.0.0.1",
           let trust = challenge.protectionSpace.serverTrust {
            return completionHandler(.useCredential, URLCredential(trust: trust))
        }
        completionHandler(.performDefaultHandling, nil)
    }
}

/// Resolves egress proxy configuration using SystemConfiguration (zero fork/exec),
/// caches configured URLSessions, and probes common local proxy ports concurrently.
public actor ProxyResolver {
    public static let proxySettingKey = "proxy_url"
    public static let probeURL = URL(string: "https://www.google.com/generate_204")!
    public static let proxyPorts = [7890, 7897, 7891, 1087, 1080, 10808, 6152, 8080, 8888, 8118]
    private static let cacheTTL: TimeInterval = 15

    private let store: (any QuotaStore)?
    private var cachedConfig: ProxyConfig?
    private var cachedAt: Date?
    private var cachedSessionConfig: ProxyConfig?
    private var cachedSession: URLSession?
    private nonisolated let localDelegate = LocalLoopbackTrustDelegate()
    private nonisolated let directSession: URLSession

    public init(store: (any QuotaStore)?) {
        self.store = store
        self.directSession = Self.makeSession(for: ProxyConfig(), requestTimeout: 10, resourceTimeout: 20, delegate: localDelegate)
    }

    deinit { directSession.invalidateAndCancel() }

    // MARK: - Static Resolution & Validation (Aligned with internal/providers/proxy.go)

    public static func resolve(setting: String) -> ProxyConfig {
        let s = setting.trimmingCharacters(in: .whitespacesAndNewlines)
        switch s.lowercased() {
        case "":
            if let u = envProxy() { return ProxyConfig(setting: s, url: u, source: "environment", direct: false) }
            if let u = systemProxy() { return ProxyConfig(setting: s, url: u, source: "system", direct: false) }
            return ProxyConfig(setting: s, url: "", source: "none", direct: true)
        case "off", "none", "direct":
            return ProxyConfig(setting: s, url: "", source: "setting", direct: true)
        default:
            return ProxyConfig(setting: s, url: normalizeURL(s), source: "setting", direct: false)
        }
    }

    public static func validate(_ raw: String) throws {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if ["", "off", "none", "direct"].contains(s.lowercased()) { return }
        guard let c = URLComponents(string: normalizeURL(s)), let scheme = c.scheme else {
            throw ProxyError.invalidURL("proxy must be a URL like http://127.0.0.1:7890")
        }
        guard ["http", "https", "socks5", "socks5h"].contains(scheme.lowercased()) else {
            throw ProxyError.invalidURL("unsupported proxy scheme \"\(scheme)\"")
        }
        guard let host = c.host, !host.isEmpty, let port = c.port, (1...65535).contains(port) else {
            throw ProxyError.invalidURL("proxy needs a host and a port")
        }
    }

    public static func normalizeURL(_ raw: String) -> String {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return "" }
        if s.contains("://"), let c = URLComponents(string: s), !(c.scheme ?? "").isEmpty, !(c.host ?? "").isEmpty { return s }
        return "http://" + (s.hasPrefix("//") ? String(s.dropFirst(2)) : s)
    }

    public static func envProxy() -> String? {
        let env = ProcessInfo.processInfo.environment
        for key in ["HTTPS_PROXY", "https_proxy", "ALL_PROXY", "all_proxy", "HTTP_PROXY", "http_proxy"] {
            if let val = env[key]?.trimmingCharacters(in: .whitespacesAndNewlines), !val.isEmpty { return normalizeURL(val) }
        }
        return nil
    }

    /// Reads macOS system proxy via SystemConfiguration (HTTPS -> HTTP -> SOCKS). Zero fork/exec.
    public static func systemProxy() -> String? {
        guard let dict = SCDynamicStoreCopyProxies(nil) as? [String: Any] else { return nil }
        let entries: [(CFString, CFString, CFString, String)] = [
            (kSCPropNetProxiesHTTPSEnable, kSCPropNetProxiesHTTPSProxy, kSCPropNetProxiesHTTPSPort, "http"),
            (kSCPropNetProxiesHTTPEnable, kSCPropNetProxiesHTTPProxy, kSCPropNetProxiesHTTPPort, "http"),
            (kSCPropNetProxiesSOCKSEnable, kSCPropNetProxiesSOCKSProxy, kSCPropNetProxiesSOCKSPort, "socks5"),
        ]
        for (en, h, p, scheme) in entries {
            guard (dict[en as String] as? NSNumber)?.intValue == 1,
                  let host = dict[h as String] as? String, !host.isEmpty,
                  let port = (dict[p as String] as? NSNumber)?.intValue, port > 0 else { continue }
            let formatted = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
            return "\(scheme)://\(formatted):\(port)"
        }
        return nil
    }

    /// Explicit proxy dictionary (defaults to all-disabled so direct/off never inherits system proxy).
    public static func connectionProxyDictionary(for config: ProxyConfig) -> [AnyHashable: Any] {
        var dict: [AnyHashable: Any] = [
            kCFNetworkProxiesHTTPEnable: 0, kCFNetworkProxiesHTTPSEnable: 0, kCFNetworkProxiesSOCKSEnable: 0,
            kCFNetworkProxiesProxyAutoConfigEnable: 0, kCFNetworkProxiesProxyAutoDiscoveryEnable: 0,
        ]
        guard !config.direct, !config.url.isEmpty,
              let c = URLComponents(string: config.url), let scheme = c.scheme?.lowercased(),
              let host = c.host, !host.isEmpty, let port = c.port, port > 0 else { return dict }
        let exceptions = ["127.0.0.1", "localhost", "::1"]
        if scheme == "http" || scheme == "https" {
            dict[kCFNetworkProxiesHTTPEnable] = 1
            dict[kCFNetworkProxiesHTTPProxy] = host
            dict[kCFNetworkProxiesHTTPPort] = port
            dict[kCFNetworkProxiesHTTPSEnable] = 1
            dict[kCFNetworkProxiesHTTPSProxy] = host
            dict[kCFNetworkProxiesHTTPSPort] = port
            dict[kCFNetworkProxiesExceptionsList] = exceptions
        } else if scheme == "socks5" || scheme == "socks5h" {
            dict[kCFNetworkProxiesSOCKSEnable] = 1
            dict[kCFNetworkProxiesSOCKSProxy] = host
            dict[kCFNetworkProxiesSOCKSPort] = port
            dict[kCFNetworkProxiesExceptionsList] = exceptions
        }
        return dict
    }

    // MARK: - Instance API & Probes

    public func config() async -> ProxyConfig {
        if let cachedConfig, let cachedAt, Date().timeIntervalSince(cachedAt) < Self.cacheTTL { return cachedConfig }
        let resolved = Self.resolve(setting: (try? await store?.get(Self.proxySettingKey)) ?? "")
        cachedConfig = resolved
        cachedAt = Date()
        return resolved
    }

    public func invalidate() {
        cachedAt = nil
        cachedConfig = nil
    }

    public func session() async -> URLSession {
        let cfg = await config()
        if let existing = cachedSession, cachedSessionConfig == cfg { return existing }
        let s = Self.makeSession(for: cfg)
        cachedSession = s
        cachedSessionConfig = cfg
        return s
    }

    public func makeEphemeralSession(requestTimeout: TimeInterval = 20, resourceTimeout: TimeInterval = 300, delegate: URLSessionDelegate? = nil) async -> URLSession {
        Self.makeSession(for: await config(), requestTimeout: requestTimeout, resourceTimeout: resourceTimeout, delegate: delegate)
    }

    public nonisolated func localDirectSession() -> URLSession { directSession }

    public static func makeSession(for proxy: ProxyConfig, requestTimeout: TimeInterval = 30, resourceTimeout: TimeInterval = 60, delegate: URLSessionDelegate? = nil) -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = requestTimeout
        cfg.timeoutIntervalForResource = resourceTimeout
        cfg.httpCookieAcceptPolicy = .never
        cfg.httpShouldSetCookies = false
        cfg.httpMaximumConnectionsPerHost = 8
        cfg.connectionProxyDictionary = connectionProxyDictionary(for: proxy)
        return URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
    }

    public static func probe(config: ProxyConfig, timeout: TimeInterval = 5) async throws -> TimeInterval {
        let session = makeSession(for: config, requestTimeout: timeout, resourceTimeout: timeout)
        defer { session.finishTasksAndInvalidate() }
        var req = URLRequest(url: probeURL)
        req.timeoutInterval = timeout
        req.setValue("Gauge", forHTTPHeaderField: "User-Agent")
        let started = ContinuousClock.now
        _ = try await session.data(for: req)
        let elapsed = ContinuousClock.now - started
        return Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
    }

    public static func detectLocalProxies(probeTimeout: TimeInterval = 3) async -> [ProxyCandidate] {
        await withTaskGroup(of: ProxyCandidate?.self) { group in
            for port in proxyPorts {
                group.addTask {
                    guard tcpPortOpen(host: "127.0.0.1", port: UInt16(port), timeoutMS: 250) else { return nil }
                    let urlStr = "http://127.0.0.1:\(port)"
                    let cfg = ProxyConfig(setting: urlStr, url: urlStr, source: "setting", direct: false)
                    guard let rtt = try? await probe(config: cfg, timeout: probeTimeout) else { return nil }
                    return ProxyCandidate(url: urlStr, latencyMS: Int64((rtt * 1000).rounded()))
                }
            }
            var found: [ProxyCandidate] = []
            for await cand in group { if let cand { found.append(cand) } }
            return found.sorted { $0.latencyMS < $1.latencyMS }
        }
    }

    private static func tcpPortOpen(host: String, port: UInt16, timeoutMS: Int32) -> Bool {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        let flags = fcntl(fd, F_GETFL, 0)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else { return false }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard inet_pton(AF_INET, host, &addr.sin_addr) == 1 else { return false }
        let res = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        if res == 0 { return true }
        guard errno == EINPROGRESS else { return false }
        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        guard Darwin.poll(&pfd, 1, timeoutMS) > 0, (pfd.revents & Int16(POLLOUT)) != 0 else { return false }
        var soError: Int32 = 0, optLen = socklen_t(MemoryLayout<Int32>.size)
        return getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &optLen) == 0 && soError == 0
    }
}
