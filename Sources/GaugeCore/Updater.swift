import CryptoKit
import Darwin
import Foundation

public enum UpdaterError: Error, LocalizedError, Sendable {
    case message(String)
    public var errorDescription: String? { switch self { case .message(let m): m } }
}

/// Validates every HTTP redirect hop against the trusted GitHub / CDN allowlist.
private final class UpdateRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let repo: String, allowLocalhost: Bool, lock = NSLock()
    private var hops = 0, rejected: String?

    init(repo: String, allowLocalhost: Bool) {
        self.repo = repo
        self.allowLocalhost = allowLocalhost
    }

    var lastRejectedURL: String? { lock.withLock { rejected } }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        let count = lock.withLock {
            hops += 1
            return hops
        }
        guard count <= 10, let urlStr = request.url?.absoluteString else { return completionHandler(nil) }
        guard (try? UpdateManager.validateDownloadURL(urlStr, repo: repo, allowLocalhost: allowLocalhost)) != nil else {
            lock.withLock { rejected = urlStr }
            return completionHandler(nil)
        }
        completionHandler(request)
    }
}

/// Seamless Ed25519-verified auto-update manager.
public actor UpdateManager {
    public static let appSlug = "gauge", defaultRepo = "Lyears/gauge"
    public static let expectedBundleID = "com.abcdlsj.gauge", expectedBundleName = "Gauge.app"
    public static let updatePubKeyB64 = "C6ikWmbWCHuhq66nNoT47ME0gtZlWSp+ByeNB3+BTN0="
    private static let checkInterval: TimeInterval = 6 * 3600, initialDelay: TimeInterval = 20, handoffTTL: TimeInterval = 120
    private static let manualCheckCooldown: TimeInterval = 30, maxManifestBytes = 1 << 20, maxSigBytes = 4096, maxAssetBytes: Int64 = 512 << 20

    public struct Config: Sendable {
        public var currentVersion: String
        public var dataDir, cacheDir: URL
        public var enableApply: Bool
        public var autoDownload: Bool
        public var onQuit: (@Sendable () -> Void)?
        var targetAppOverride: String?

        public init(
            currentVersion: String = "dev",
            dataDir: URL,
            cacheDir: URL,
            enableApply: Bool = true,
            autoDownload: Bool = true,
            onQuit: (@Sendable () -> Void)? = nil
        ) {
            self.currentVersion = currentVersion
            self.dataDir = dataDir
            self.cacheDir = cacheDir
            self.enableApply = enableApply
            self.autoDownload = autoDownload
            self.onQuit = onQuit
        }
    }

    private struct ReleaseManifest: Decodable {
        let schema_version: Int
        let app, version: String
        let release_url, notes: String?
        let platforms: [String: PlatformAsset]
    }

    private struct PlatformAsset: Decodable {
        let url, signature, sha256: String
        let size: Int64
        let format, bundle_name, bundle_id: String?
    }

    private typealias Semver = (Int, Int, Int)

    private let repo = defaultRepo, currentRaw, manifestURL, targetApp: String
    private let currentVer: Semver?
    private let allowLocalhost, selfUpdatable, autoDownload: Bool
    private let pubKey: Curve25519.Signing.PublicKey
    private let proxy: ProxyResolver
    private let cacheDir, handoffPath: URL
    private let onQuit: (@Sendable () -> Void)?
    private var onStatusChange: (@Sendable (UpdateStatus) -> Void)?
    private var periodicTask: Task<Void, Never>?
    private var status: UpdateStatus
    private var etag = "", lastCheck: Date?
    private var autoDownloadAttemptedVersion: String?
    private var selected: (version: String, platform: String, asset: PlatformAsset)?
    private var staged: (version: String, stageDir: URL, app: URL)?
    private var startupHandoff: HandoffPayload?

    public init(config: Config, proxy: ProxyResolver, onStatusChange: (@Sendable (UpdateStatus) -> Void)? = nil) {
        let envManifest = Self.debugTestEnv("GAUGE_UPDATE_MANIFEST_URL")
        self.allowLocalhost = envManifest != nil
        self.manifestURL = envManifest ?? "https://github.com/\(Self.defaultRepo)/releases/latest/download/latest.json"
        let keyB64 = Self.debugTestEnv("GAUGE_UPDATE_TEST_PUBKEY") ?? Self.updatePubKeyB64
        self.pubKey = (try? CryptoHelper.decodeEd25519PublicKey(keyB64)) ?? (try! CryptoHelper.decodeEd25519PublicKey(Self.updatePubKeyB64))
        self.proxy = proxy
        self.cacheDir = config.cacheDir
        self.handoffPath = config.dataDir.appendingPathComponent("update-handoff.json")
        self.onQuit = config.onQuit
        self.onStatusChange = onStatusChange

        let rawVer = Self.debugTestEnv("GAUGE_UPDATE_CURRENT_VERSION") ?? Self.nonEmpty(config.currentVersion) ?? ""
        self.currentRaw = rawVer
        self.currentVer = Self.parseSemver(rawVer)
        if let override = config.targetAppOverride {
            self.targetApp = override
            self.selfUpdatable = config.enableApply && !override.isEmpty
        } else {
            (self.targetApp, self.selfUpdatable) = config.enableApply ? Self.detectSelfAppBundle() : ("", false)
        }
        self.autoDownload = config.autoDownload
        self.startupHandoff = Self.consumeHandoffFile(at: self.handoffPath)
        Self.cleanupStaleStaging(in: self.cacheDir)
        self.status = UpdateStatus(current: self.currentVer.map { "\($0.0).\($0.1).\($0.2)" } ?? rawVer, state: .idle)
    }

    public func setOnStatusChange(_ handler: (@Sendable (UpdateStatus) -> Void)?) { self.onStatusChange = handler }
    public func currentStatus() -> UpdateStatus { status }
    public func takeStartupHandoff() -> HandoffPayload? {
        defer { startupHandoff = nil }
        return startupHandoff
    }

    public func start() {
        guard currentVer != nil, periodicTask == nil else { return }
        periodicTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.initialDelay))
            while !Task.isCancelled, let self {
                _ = await self.check(manual: false)
                try? await Task.sleep(for: .seconds(Self.checkInterval))
            }
        }
    }

    public func stop() {
        periodicTask?.cancel()
        periodicTask = nil
    }

    private func setState(_ state: UpdateState, progress: Int? = nil, error: String? = nil) {
        status.state = state
        if let progress { status.progress = progress }
        if let error { status.error = error }
        onStatusChange?(status)
    }

    // MARK: - Check, Download, Verify & Commit

    public func check(manual: Bool) async -> UpdateStatus {
        guard let currentVer else { return status }
        if manual, let last = lastCheck, Date().timeIntervalSince(last) < Self.manualCheckCooldown { return status }
        if ([.checking, .downloading, .verifying, .readyToRestart, .installing] as Set).contains(status.state) { return status }
        let prevState = status.state
        setState(.checking, error: manual ? "" : nil)
        do {
            let manifest = try await fetchVerifiedManifest(etag: manual ? "" : etag)
            guard status.state == .checking else { return status }
            lastCheck = Date()
            guard let manifest, let latest = Self.parseSemver(manifest.version) else {
                setState(prevState)
                return status
            }
            let ver = "\(latest.0).\(latest.1).\(latest.2)"
            let url = Self.nonEmpty(manifest.release_url) ?? "https://github.com/\(repo)/releases/tag/v\(ver)"
            let resolved = latest > currentVer ? Self.resolvePlatformAsset(manifest.platforms) : nil
            selected = resolved.map { (ver, $0.0, $0.1) }
            let canApply = resolved != nil && selfUpdatable
            status = UpdateStatus(
                current: status.current, latest: ver, available: latest > currentVer,
                state: latest > currentVer ? .available : .idle,
                canApply: canApply, releaseURL: url, notes: latest > currentVer ? (manifest.notes ?? "") : ""
            )
            onStatusChange?(status)
            if latest > currentVer, canApply, autoDownload, let sel = selected, (manual || autoDownloadAttemptedVersion != ver) {
                autoDownloadAttemptedVersion = ver
                startDownload(sel, automatic: true)
            }
        } catch {
            if status.state == .checking { setState(manual ? .error : prevState, error: manual ? error.localizedDescription : nil) }
        }
        return status
    }

    public func apply() throws {
        if ([.downloading, .verifying, .readyToRestart, .installing] as Set).contains(status.state) { return }
        guard status.available else { throw UpdaterError.message("no update available") }
        guard status.canApply, let sel = selected else { throw UpdaterError.message("automatic install is unavailable for this installation") }
        startDownload(sel, automatic: false)
    }

    private func startDownload(_ sel: (version: String, platform: String, asset: PlatformAsset), automatic: Bool) {
        if ([.downloading, .verifying, .readyToRestart, .installing] as Set).contains(status.state) { return }
        setState(.downloading, progress: 0, error: "")
        Task { [weak self] in await self?.runDownloadAndStage(sel, automatic: automatic) }
    }

    private func runDownloadAndStage(_ sel: (version: String, platform: String, asset: PlatformAsset), automatic: Bool) async {
        let stageDir = cacheDir.appendingPathComponent(sel.version)
        do {
            try Self.validateDownloadURL(sel.asset.url, repo: repo, allowLocalhost: allowLocalhost)
            guard (1...Self.maxAssetBytes).contains(sel.asset.size) else { throw UpdaterError.message("release asset size out of allowed bounds") }
            try? FileManager.default.removeItem(at: stageDir)
            try FileManager.default.createDirectory(at: stageDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

            let archivePath = stageDir.appendingPathComponent("update.archive")
            let (gotSHA256, gotSize) = try await downloadFile(from: sel.asset.url, to: archivePath, expectedSize: sel.asset.size)
            setState(.verifying, progress: 100)
            guard gotSize == sel.asset.size else { throw UpdaterError.message("archive size mismatch (got \(gotSize), expected \(sel.asset.size))") }
            guard gotSHA256.caseInsensitiveCompare(sel.asset.sha256) == .orderedSame else { throw UpdaterError.message("archive SHA-256 checksum mismatch") }
            let canonical = "v1:\(Self.appSlug):\(sel.version):\(sel.platform):\(gotSHA256.lowercased()):\(gotSize)"
            try CryptoHelper.verifyEd25519(publicKey: pubKey, message: Data(canonical.utf8), signatureBase64: sel.asset.signature)

            let bundleName = Self.nonEmpty(sel.asset.bundle_name) ?? Self.expectedBundleName
            let bundleID = Self.nonEmpty(sel.asset.bundle_id) ?? Self.expectedBundleID
            guard bundleID == Self.expectedBundleID else { throw UpdaterError.message("manifest bundle ID \"\(bundleID)\" does not match \"\(Self.expectedBundleID)\"") }
            staged = (sel.version, stageDir, try Self.extractAndVerifyBundle(archivePath, stageDir, sel.asset.format ?? "", bundleName, bundleID))
            setState(.readyToRestart, progress: 100, error: "")
        } catch {
            try? FileManager.default.removeItem(at: stageDir)
            if automatic {
                // Keep update available for manual retry without flashing a background failure toast.
                setState(.available, progress: 0, error: "")
            } else {
                setState(.error, progress: 0, error: error.localizedDescription)
            }
        }
    }

    public func commitRestart(appState: [String: JSONValue] = [:]) async throws {
        if status.state == .installing { return }
        guard let staged else { throw UpdaterError.message("no verified staged update ready to install") }
        guard !targetApp.isEmpty else { throw UpdaterError.message("target app bundle path unavailable") }
        setState(.installing, progress: 100, error: "")
        let handoff = HandoffPayload(
            fromVersion: status.current, toVersion: staged.version,
            createdAtMS: Int64(Date().timeIntervalSince1970 * 1000), ttlMS: Int64(Self.handoffTTL * 1000), appState: appState
        )
        do { try await withAtomicFile(at: handoffPath, ext: "tmp") { try $0.write(contentsOf: try JSONCoding.encode(handoff, pretty: true)) } }
        catch {
            setState(.readyToRestart)
            throw error
        }
        do {
            let scriptURL = staged.stageDir.appendingPathComponent("apply.sh")
            try Data(Self.applyScript.utf8).write(to: scriptURL, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptURL.path)
            try Self.runCommand("/bin/sh", [
                "-c", #"nohup /bin/sh "$1" "$2" "$3" "$4" "$5" "$6" </dev/null >/dev/null 2>&1 &"#,
                "gauge-updater-launcher", scriptURL.path, String(ProcessInfo.processInfo.processIdentifier),
                targetApp, staged.app.path, staged.stageDir.path, Self.expectedBundleID,
            ], "launch update helper")
        } catch {
            try? FileManager.default.removeItem(at: handoffPath)
            setState(.error, error: error.localizedDescription)
            throw error
        }
        if let onQuit {
            Task {
                try? await Task.sleep(for: .milliseconds(80))
                onQuit()
            }
        }
    }

    // MARK: - Network & Atomic File Helpers

    private func makeSession(_ reqT: TimeInterval, _ resT: TimeInterval) async -> (URLSession, UpdateRedirectDelegate) {
        let d = UpdateRedirectDelegate(repo: repo, allowLocalhost: allowLocalhost)
        return (await proxy.makeEphemeralSession(requestTimeout: reqT, resourceTimeout: resT, delegate: d), d)
    }

    private func uaRequest(_ url: URL, accept: String? = nil, etag: String = "") -> URLRequest {
        var req = URLRequest(url: url)
        req.setValue("Gauge/\(currentRaw)", forHTTPHeaderField: "User-Agent")
        if let accept { req.setValue(accept, forHTTPHeaderField: "Accept") }
        if !etag.isEmpty { req.setValue(etag, forHTTPHeaderField: "If-None-Match") }
        return req
    }

    private func fetchVerifiedManifest(etag reqETag: String) async throws -> ReleaseManifest? {
        try Self.validateDownloadURL(manifestURL, repo: repo, allowLocalhost: allowLocalhost)
        guard let url = URL(string: manifestURL), let sigURL = URL(string: manifestURL + ".sig") else { throw UpdaterError.message("invalid manifest URL") }
        let (session, delegate) = await makeSession(15, 30)
        defer { session.finishTasksAndInvalidate() }

        func fetch(_ target: URL, accept: String?, etag: String, label: String) async throws -> (Data, HTTPURLResponse) {
            let (data, resp) = try await session.data(for: uaRequest(target, accept: accept, etag: etag))
            if let rejected = delegate.lastRejectedURL { throw UpdaterError.message("refusing untrusted \(label) redirect: \(rejected)") }
            guard let http = resp as? HTTPURLResponse else { throw UpdaterError.message("invalid \(label) response") }
            return (data, http)
        }
        let (manifestData, http) = try await fetch(url, accept: "application/json", etag: reqETag, label: "manifest")
        if http.statusCode == 304 { return nil }
        guard http.statusCode == 200 else { throw UpdaterError.message("manifest returned HTTP \(http.statusCode)") }
        guard manifestData.count <= Self.maxManifestBytes else { throw UpdaterError.message("manifest exceeds maximum allowed size") }

        let (sigData, sigHTTP) = try await fetch(sigURL, accept: nil, etag: "", label: "signature")
        guard sigHTTP.statusCode == 200 else { throw UpdaterError.message("manifest signature returned HTTP \(sigHTTP.statusCode)") }
        let sig = String(decoding: sigData.prefix(Self.maxSigBytes), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        try CryptoHelper.verifyEd25519(publicKey: pubKey, message: manifestData, signatureBase64: sig)

        let manifest = try JSONCoding.decode(ReleaseManifest.self, from: manifestData)
        guard manifest.schema_version == 1 else { throw UpdaterError.message("unsupported manifest schema_version \(manifest.schema_version)") }
        guard manifest.app == Self.appSlug else { throw UpdaterError.message("manifest app mismatch: \(manifest.app)") }
        if let newETag = http.value(forHTTPHeaderField: "ETag"), !newETag.isEmpty { etag = newETag }
        return manifest
    }

    private func downloadFile(from rawURL: String, to destURL: URL, expectedSize: Int64) async throws -> (String, Int64) {
        guard let url = URL(string: rawURL) else { throw UpdaterError.message("invalid download URL") }
        let (session, delegate) = await makeSession(60, 300)
        defer { session.finishTasksAndInvalidate() }
        let (bytes, response) = try await session.bytes(for: uaRequest(url))
        if let rejected = delegate.lastRejectedURL { throw UpdaterError.message("refusing untrusted download redirect: \(rejected)") }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw UpdaterError.message("download returned HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)")
        }
        let total = http.expectedContentLength > 0 ? http.expectedContentLength : expectedSize
        return try await withAtomicFile(at: destURL, ext: "part") { handle in
            var hasher = SHA256(), written: Int64 = 0, lastPct = -1, buf: [UInt8] = []
            buf.reserveCapacity(32 * 1024)
            func flush() throws {
                guard !buf.isEmpty else { return }
                written += Int64(buf.count)
                guard written <= Self.maxAssetBytes else { throw UpdaterError.message("download exceeds maximum allowed size") }
                let chunk = Data(buf)
                try handle.write(contentsOf: chunk)
                hasher.update(data: chunk)
                buf.removeAll(keepingCapacity: true)
                let pct = total > 0 ? min(99, Int(written * 100 / total)) : -1
                if pct >= 0, pct != lastPct, self.status.state == .downloading {
                    lastPct = pct
                    self.setState(.downloading, progress: pct)
                }
            }
            for try await byte in bytes {
                buf.append(byte)
                if buf.count >= 32 * 1024 { try flush() }
            }
            try flush()
            return (hasher.finalize().map { String(format: "%02x", $0) }.joined(), written)
        }
    }

    private func withAtomicFile<T>(at url: URL, ext: String, _ write: (FileHandle) async throws -> T) async throws -> T {
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let tmp = url.appendingPathExtension(ext)
        fm.createFile(atPath: tmp.path, contents: nil, attributes: [.posixPermissions: 0o600])
        let handle = try FileHandle(forWritingTo: tmp)
        let result: T
        do {
            result = try await write(handle)
            try handle.synchronize()
            try handle.close()
        } catch {
            try? handle.close()
            try? fm.removeItem(at: tmp)
            throw error
        }
        guard Darwin.rename(tmp.path, url.path) == 0 else {
            try? fm.removeItem(at: tmp)
            throw UpdaterError.message("failed to persist \(url.lastPathComponent)")
        }
        return result
    }

    // MARK: - Static Security & macOS Bundle Helpers

    public static func validateDownloadURL(_ rawURL: String, repo: String = defaultRepo, allowLocalhost: Bool = false) throws {
        if allowLocalhost && (rawURL.hasPrefix("http://127.0.0.1:") || rawURL.hasPrefix("http://localhost:")) { return }
        let r = repo.isEmpty ? defaultRepo : repo
        let allowed = ["https://github.com/\(r)/", "https://objects.githubusercontent.com/", "https://release-assets.githubusercontent.com/"]
        guard allowed.contains(where: { rawURL.hasPrefix($0) }) else { throw UpdaterError.message("refusing untrusted update URL: \(rawURL)") }
    }

    private static func resolvePlatformAsset(_ platforms: [String: PlatformAsset]) -> (String, PlatformAsset)? {
        #if arch(arm64)
        let keys = ["darwin-aarch64", "darwin-universal"]
        #elseif arch(x86_64)
        let keys = ["darwin-x86_64", "darwin-universal"]
        #else
        let keys = ["darwin-universal"]
        #endif
        return keys.first(where: { platforms[$0] != nil }).map { ($0, platforms[$0]!) }
    }

    public static func detectSelfAppBundle() -> (path: String, updatable: Bool) {
        guard let exe = Bundle.main.executablePath ?? ProcessInfo.processInfo.arguments.first else { return ("", false) }
        let macos = URL(fileURLWithPath: exe).resolvingSymlinksInPath().deletingLastPathComponent()
        let contents = macos.deletingLastPathComponent(), appDir = contents.deletingLastPathComponent()
        guard macos.lastPathComponent == "MacOS", contents.lastPathComponent == "Contents", appDir.pathExtension == "app",
              !appDir.path.hasPrefix("/Volumes/"), !appDir.path.contains("AppTranslocation") else { return ("", false) }
        let probe = appDir.deletingLastPathComponent().appendingPathComponent(".gauge-update-probe-\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: probe.path, contents: Data()) else { return ("", false) }
        try? FileManager.default.removeItem(at: probe)
        return (appDir.path, true)
    }

    private static func extractAndVerifyBundle(_ archivePath: URL, _ stageDir: URL, _ format: String, _ bundleName: String, _ expectedBundleID: String) throws -> URL {
        let extractDir = stageDir.appendingPathComponent("extracted")
        try FileManager.default.createDirectory(at: extractDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let (exe, args) = format == "app-tar-gz"
            ? ("/usr/bin/tar", ["-xzf", archivePath.path, "-C", extractDir.path])
            : ("/usr/bin/ditto", ["-x", "-k", archivePath.path, extractDir.path])
        try runCommand(exe, args, "extract archive")
        let stagedApp = extractDir.appendingPathComponent(bundleName)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: stagedApp.path, isDirectory: &isDir), isDir.boolValue else { throw UpdaterError.message("extracted archive missing \(bundleName)") }
        guard let plistData = try? Data(contentsOf: stagedApp.appendingPathComponent("Contents/Info.plist")),
              let plist = try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any],
              let actualID = plist["CFBundleIdentifier"] as? String else { throw UpdaterError.message("read staged Info.plist failed") }
        guard actualID == expectedBundleID else { throw UpdaterError.message("staged bundle ID mismatch (got \"\(actualID)\", expected \"\(expectedBundleID)\")") }
        let exeName = nonEmpty(plist["CFBundleExecutable"] as? String) ?? "Gauge"
        guard FileManager.default.isExecutableFile(atPath: stagedApp.appendingPathComponent("Contents/MacOS/\(exeName)").path) else {
            throw UpdaterError.message("extracted bundle is missing executable Gauge binary")
        }
        try runCommand("/usr/bin/codesign", ["--verify", "--deep", "--strict", stagedApp.path], "verify bundle signature")
        return stagedApp
    }

    private static func runCommand(_ executable: String, _ args: [String], _ label: String) throws {
        let proc = Process(), pipe = Pipe()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = args
        proc.standardOutput = pipe
        proc.standardError = pipe
        try proc.run()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else {
            let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw UpdaterError.message("\(label) failed (exit \(proc.terminationStatus)): \(out)")
        }
    }

    private static func consumeHandoffFile(at url: URL) -> HandoffPayload? {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else { return nil }
        let consuming = url.appendingPathExtension("consuming")
        try? fm.removeItem(at: consuming)
        guard (try? fm.moveItem(at: url, to: consuming)) != nil else {
            try? fm.removeItem(at: url)
            return nil
        }
        defer { try? fm.removeItem(at: consuming) }
        guard let data = try? Data(contentsOf: consuming), let p = try? JSONCoding.decode(HandoffPayload.self, from: data) else { return nil }
        let ageMS = max(0, Int64(Date().timeIntervalSince1970 * 1000) - p.createdAtMS)
        return (p.schemaVersion == 1 && p.ttlMS > 0 && ageMS <= p.ttlMS) ? p : nil
    }

    private static func cleanupStaleStaging(in cacheDir: URL) {
        let cutoff = Date().addingTimeInterval(-3600)
        for e in (try? FileManager.default.contentsOfDirectory(at: cacheDir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
            if let mod = (try? e.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate, mod < cutoff { try? FileManager.default.removeItem(at: e) }
        }
    }

    private static func parseSemver(_ raw: String) -> Semver? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("v") { s.removeFirst() }
        if let idx = s.firstIndex(where: { $0 == "-" || $0 == "+" }) { s = String(s[..<idx]) }
        let rawParts = s.split(separator: ".", omittingEmptySubsequences: false)
        let parts = rawParts.compactMap { Int($0) }
        guard rawParts.count == parts.count, (2...3).contains(parts.count), parts.allSatisfy({ $0 >= 0 }) else { return nil }
        return (parts[0], parts[1], parts.count == 3 ? parts[2] : 0)
    }

    private static func nonEmpty(_ raw: String?) -> String? {
        guard let s = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        return s
    }

    static func debugTestEnv(_ key: String) -> String? {
        #if DEBUG
        return nonEmpty(ProcessInfo.processInfo.environment[key])
        #else
        return nil
        #endif
    }

    static let applyScript = #"""
#!/bin/sh
set -eu
OLD_PID="$1"
TARGET_APP="$2"
STAGED_APP="$3"
STAGE_DIR="$4"
EXPECTED_BUNDLE_ID="$5"
exec >>"$STAGE_DIR/apply.log" 2>&1
KEYCHAIN="${HOME}/Library/Keychains/login.keychain-db"
PRESERVE_ID=""
CUR_AUTH=$(/usr/bin/codesign -dvv "$TARGET_APP" 2>&1 | /usr/bin/sed -n 's/^Authority=//p' | /usr/bin/head -n 1 || true)
if [ -n "$CUR_AUTH" ] && /usr/bin/codesign -dvv "$STAGED_APP" 2>&1 | /usr/bin/grep -q '^Signature=adhoc'; then
  /usr/bin/security find-identity -v -p codesigning "$KEYCHAIN" 2>/dev/null | /usr/bin/grep -Fq "\"${CUR_AUTH}\"" && PRESERVE_ID="$CUR_AUTH"
fi
[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$STAGED_APP/Contents/Info.plist" 2>/dev/null || true)" = "$EXPECTED_BUNDLE_ID" ] || exit 1
i=0
while /bin/kill -0 "$OLD_PID" 2>/dev/null; do
  i=$((i + 1))
  [ "$i" -lt 150 ] || exit 1
  /bin/sleep 0.1
done
/usr/bin/xattr -dr com.apple.quarantine "$STAGED_APP" 2>/dev/null || true
if [ -n "$PRESERVE_ID" ]; then
  [ -d "$STAGED_APP/Contents/Frameworks" ] && /usr/bin/find "$STAGED_APP/Contents/Frameworks" -maxdepth 1 -name '*.dylib' -print0 \
    | /usr/bin/xargs -0 -I{} /usr/bin/codesign --force --keychain "$KEYCHAIN" --sign "$PRESERVE_ID" "{}"
  /usr/bin/codesign --force --deep --keychain "$KEYCHAIN" --sign "$PRESERVE_ID" "$STAGED_APP"
fi
/usr/bin/codesign --verify --deep --strict "$STAGED_APP"
NEW_TMP="$(/usr/bin/dirname "$TARGET_APP")/.$(/usr/bin/basename "$TARGET_APP").new.$$"
OLD_TMP="$(/usr/bin/dirname "$TARGET_APP")/.$(/usr/bin/basename "$TARGET_APP").old.$$"
/usr/bin/ditto "$STAGED_APP" "$NEW_TMP"
if ! /bin/mv "$TARGET_APP" "$OLD_TMP"; then
  /bin/rm -rf "$NEW_TMP"
  exit 1
fi
if ! /bin/mv "$NEW_TMP" "$TARGET_APP"; then
  /bin/mv "$OLD_TMP" "$TARGET_APP" || true
  /bin/rm -rf "$NEW_TMP"
  exit 1
fi
/bin/rm -rf "$OLD_TMP" || true
if ! /usr/bin/open "$TARGET_APP"; then
  rc=$?
  echo "[updater] relaunch failed rc=$rc"
  /bin/mkdir -p "${HOME}/Library/Logs" 2>/dev/null || true
  /bin/cp "$STAGE_DIR/apply.log" "${HOME}/Library/Logs/gauge-updater.log" 2>/dev/null || true
  exit "$rc"
fi
/bin/rm -rf "$STAGE_DIR" || true
"""#
}
