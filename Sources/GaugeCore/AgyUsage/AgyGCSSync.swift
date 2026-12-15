import Foundation

// MARK: - Zero-Config Cloud Sync (Local gcloud CLI or LAN SSH gcloud Relay)

public enum AgyCloudSyncOutcome: Equatable, Sendable {
    case synced(shards: [AgyUsageShard], bucket: String, project: String, relay: String, uploaded: Int)
    case unavailable(reason: String)
}

public struct AgyCloudCleanupResult: Equatable, Sendable {
    public var remoteReached: Bool
    public var deletedObjects: Int
    public var deletedBucket: Bool
    public var bucket: String
    public var relay: String
    public var message: String

    public init(
        remoteReached: Bool,
        deletedObjects: Int = 0,
        deletedBucket: Bool = false,
        bucket: String = "",
        relay: String = "",
        message: String
    ) {
        self.remoteReached = remoteReached
        self.deletedObjects = deletedObjects
        self.deletedBucket = deletedBucket
        self.bucket = bucket
        self.relay = relay
        self.message = message
    }
}

public struct AgyGCSSync: Sendable {
    public typealias LocalGcloudProvider = @Sendable () async throws -> (token: String, project: String)
    public typealias SSHRelayTransport = @Sendable (_ host: String, _ requestJSON: Data) async throws -> Data
    public typealias OAuthProvider = @Sendable () async throws -> (token: String, label: String)

    public static let defaultAPIBase = URL(string: "https://storage.googleapis.com")!
    public static let defaultResourceManagerBase = URL(string: "https://cloudresourcemanager.googleapis.com")!
    public static let defaultLocation = "US-WEST1"
    private static let maxHTTPBytes = 8 * 1024 * 1024
    private static let rfc3986Unreserved = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
    )

    /// Static Python 3 stdlib relay script executed on a LAN SSH host via `python3 -c '...'`.
    /// Reads a JSON request from stdin, fetches an ephemeral token via `gcloud` (never printed/stored),
    /// auto-creates `<project>-gauge-usage` on 404, syncs normalized `shards/<canonical>.json` objects,
    /// or cleans up local/managed shards and removes the bucket if empty.
    static let relayPythonScript: String = #"""
import json, os, re, shutil, subprocess, sys, urllib.error, urllib.parse, urllib.request

def emit(obj):
    sys.stdout.write(json.dumps(obj, separators=(",", ":")))
    sys.exit(0)

def find_gcloud():
    hit = shutil.which("gcloud")
    if hit:
        return hit
    for p in (
        os.path.expanduser("~/.local/bin/gcloud"),
        os.path.expanduser("~/google-cloud-sdk/bin/gcloud"),
        "/opt/homebrew/bin/gcloud",
        "/usr/local/bin/gcloud",
        "/snap/bin/gcloud",
        "/usr/bin/gcloud",
    ):
        if os.path.isfile(p) and os.access(p, os.X_OK):
            return p
    return None

def sanitize_device_id(raw):
    cleaned = re.sub(r"[^a-z0-9._-]+", "-", str(raw or "").strip().lower()).strip("-.")
    return cleaned[:64].strip("-.") or "device"

def canonical_key(raw):
    s = sanitize_device_id(raw)
    if s.startswith("ssh-") and len(s) > 4:
        return s[4:]
    return s

def default_bucket_name(project):
    slug = re.sub(r"[^a-z0-9]+", "-", str(project or "").strip().lower()).strip("-")
    suffix = "-gauge-usage"
    slug = slug[: 63 - len(suffix)].strip("-")
    if not slug:
        return None
    cand = slug + suffix
    if not re.fullmatch(r"[a-z0-9][a-z0-9._-]{1,61}[a-z0-9]", cand) or ".." in cand:
        return None
    return cand

def is_safe_shard_name(name):
    if not isinstance(name, str) or not (name.startswith("shards/") and name.endswith(".json")):
        return False
    stem = name[len("shards/"):-len(".json")]
    return bool(stem) and len(stem.encode("utf-8")) <= 128 and "/" not in stem and ".." not in stem and "\\" not in stem

MAX_HTTP_BYTES = 8 * 1024 * 1024

def raw_request(url, token, project, method="GET", body=None, content_type=None, timeout=20):
    headers = {"Authorization": "Bearer " + token, "User-Agent": "gauge/1.0"}
    if project:
        headers["x-goog-user-project"] = project
    if content_type:
        headers["Content-Type"] = content_type
    req = urllib.request.Request(url, data=body, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return resp.status, resp.read(MAX_HTTP_BYTES)
    except urllib.error.HTTPError as exc:
        return exc.code, exc.read(MAX_HTTP_BYTES)
    except Exception as exc:
        emit({"ok": False, "code": "network_error", "error": str(exc)[:200]})

def best_effort_get(url, token, project=None, timeout=8):
    headers = {"Authorization": "Bearer " + token, "User-Agent": "gauge/1.0"}
    if project:
        headers["x-goog-user-project"] = project
    req = urllib.request.Request(url, headers=headers, method="GET")
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return resp.status, resp.read(MAX_HTTP_BYTES)
    except urllib.error.HTTPError as exc:
        return exc.code, exc.read(MAX_HTTP_BYTES)
    except Exception:
        return 0, b""

def find_existing_bucket_across_projects(api_base, rm_base, token, skip_project):
    q = urllib.parse.quote("lifecycleState:ACTIVE", safe="")
    url = f"{rm_base}/v1/projects?filter={q}"
    code, data = best_effort_get(url, token, project=None, timeout=8)
    if not (200 <= code < 300):
        return None
    try:
        parsed = json.loads(data.decode("utf-8", errors="ignore") or "{}")
    except Exception:
        return None
    projects = parsed.get("projects") if isinstance(parsed, dict) else []
    seen = set()
    for item in (projects or []):
        if not isinstance(item, dict):
            continue
        pid = str(item.get("projectId") or "").strip()
        state = item.get("lifecycleState")
        if not pid or pid == skip_project or pid in seen:
            continue
        if state is not None and state != "ACTIVE":
            continue
        seen.add(pid)
        cand = default_bucket_name(pid)
        if not cand:
            continue
        l_url = f"{api_base}/storage/v1/b/{cand}/o?prefix=" + urllib.parse.quote("shards/", safe="")
        l_code, l_data = best_effort_get(l_url, token, project=pid, timeout=8)
        if 200 <= l_code < 300:
            try:
                l_parsed = json.loads(l_data.decode("utf-8", errors="ignore") or "{}")
            except Exception:
                continue
            items = l_parsed.get("items") if isinstance(l_parsed, dict) else []
            names = [it["name"] for it in (items or []) if isinstance(it, dict) and isinstance(it.get("name"), str)]
            if isinstance(l_parsed, dict) and l_parsed.get("nextPageToken"):
                full = list_objects(api_base, cand, token, pid, prefix="shards/")
                if full is not None:
                    names = full
            return pid, cand, names
    return None

def fail_http(code, body):
    snippet = (body or b"").decode("utf-8", errors="ignore").strip()[:180]
    emit({"ok": False, "code": "http_error", "status": code, "error": snippet or f"HTTP {code}"})

def list_objects(api_base, bucket, token, project, prefix=None, max_results=None):
    names = []
    page_token = None
    for _ in range(10):
        qs = []
        if prefix:
            qs.append("prefix=" + urllib.parse.quote(prefix, safe=""))
        if max_results:
            qs.append("maxResults=" + str(max_results))
        if page_token:
            qs.append("pageToken=" + urllib.parse.quote(page_token, safe=""))
        url = f"{api_base}/storage/v1/b/{bucket}/o" + (("?" + "&".join(qs)) if qs else "")
        code, data = raw_request(url, token, project, method="GET", timeout=15)
        if code == 404:
            return None
        if not (200 <= code < 300):
            fail_http(code, data)
        try:
            parsed = json.loads(data.decode("utf-8", errors="ignore") or "{}")
        except Exception as exc:
            emit({"ok": False, "code": "invalid_response", "error": str(exc)[:160]})
        items = parsed.get("items") if isinstance(parsed, dict) else []
        for it in (items or []):
            if isinstance(it, dict) and isinstance(it.get("name"), str):
                names.append(it["name"])
        page_token = (parsed.get("nextPageToken") if isinstance(parsed, dict) else None) if not max_results else None
        if not page_token:
            break
    return names

def create_private_bucket(api_base, bucket, project, location):
    q_proj = urllib.parse.quote(project, safe="")
    url = f"{api_base}/storage/v1/b?project={q_proj}"
    payload = json.dumps({
        "name": bucket,
        "location": location,
        "storageClass": "STANDARD",
        "iamConfiguration": {
            "publicAccessPrevention": "enforced",
            "uniformBucketLevelAccess": {"enabled": True},
        },
    }).encode("utf-8")
    code, data = raw_request(url, token, project, method="POST", body=payload, content_type="application/json", timeout=20)
    if code not in (200, 201, 409):
        fail_http(code, data)

try:
    req = json.loads(sys.stdin.read() or "{}")
    if not isinstance(req, dict):
        emit({"ok": False, "code": "invalid_request", "error": "request must be a JSON object"})
except Exception as exc:
    emit({"ok": False, "code": "invalid_request", "error": str(exc)[:160]})

action = str(req.get("action") or "").strip()
location = str(req.get("location") or "US-WEST1").strip() or "US-WEST1"

api_base = "https://storage.googleapis.com"
raw_base = req.get("apiBase")
if isinstance(raw_base, str):
    rb = raw_base.strip().rstrip("/")
    if rb.startswith("http://127.0.0.1:") or rb.startswith("http://localhost:"):
        api_base = rb

rm_base = "https://cloudresourcemanager.googleapis.com"
raw_rm = req.get("resourceManagerBase")
if isinstance(raw_rm, str):
    rr = raw_rm.strip().rstrip("/")
    if rr.startswith("http://127.0.0.1:") or rr.startswith("http://localhost:"):
        rm_base = rr

gcloud_bin = find_gcloud()
if not gcloud_bin:
    emit({"ok": False, "code": "no_gcloud", "error": "gcloud CLI not found"})

try:
    tok_proc = subprocess.run(
        [gcloud_bin, "auth", "print-access-token"],
        capture_output=True, timeout=10, check=False,
    )
except Exception as exc:
    emit({"ok": False, "code": "no_gcloud", "error": f"gcloud failed: {exc}"})

token = (tok_proc.stdout or b"").decode("utf-8", errors="ignore").strip()
if tok_proc.returncode != 0 or not token:
    err_text = (tok_proc.stderr or b"").decode("utf-8", errors="ignore").strip()
    err_line = (err_text.splitlines()[:1] or [f"gcloud exited {tok_proc.returncode}"])[0]
    emit({"ok": False, "code": "no_gcloud", "error": err_line[:160]})

project = ""
try:
    proj_proc = subprocess.run(
        [gcloud_bin, "config", "get-value", "project"],
        capture_output=True, timeout=5, check=False,
    )
    val = (proj_proc.stdout or b"").decode("utf-8", errors="ignore").strip()
    if proj_proc.returncode == 0 and val and val != "(unset)":
        project = val
except Exception:
    pass

bucket = default_bucket_name(project)
if not project or not bucket:
    emit({"ok": False, "code": "no_gcloud", "error": "gcloud default project is not configured"})

if action == "sync":
    shards_in = req.get("shards") if isinstance(req.get("shards"), list) else []
    skip_raw = req.get("skipCanonicalKeys") if isinstance(req.get("skipCanonicalKeys"), list) else []
    skip_canon = {canonical_key(k) for k in skip_raw if isinstance(k, str) and k.strip()}

    all_names = list_objects(api_base, bucket, token, project, prefix="shards/")
    if all_names is None:
        reused = find_existing_bucket_across_projects(api_base, rm_base, token, project)
        if reused is not None:
            project, bucket, all_names = reused
        else:
            create_private_bucket(api_base, bucket, project, location)
            all_names = []

    uploaded = 0
    for sh in shards_in:
        if not isinstance(sh, dict):
            continue
        canon = canonical_key(sh.get("device_id") or sh.get("device_name") or "device")
        skip_canon.add(canon)
        normalized_sh = dict(sh)
        normalized_sh["device_id"] = canon
        obj_q = urllib.parse.quote(f"shards/{canon}.json", safe="")
        url = f"{api_base}/upload/storage/v1/b/{bucket}/o?uploadType=media&name={obj_q}"
        body = json.dumps(normalized_sh, separators=(",", ":")).encode("utf-8")
        code, data = raw_request(url, token, project, method="POST", body=body, content_type="application/json", timeout=20)
        if not (200 <= code < 300):
            fail_http(code, data)
        uploaded += 1

    downloaded = []
    for name in all_names:
        if not is_safe_shard_name(name):
            continue
        stem = name[len("shards/"):-len(".json")]
        if canonical_key(stem) in skip_canon:
            continue
        enc_obj = urllib.parse.quote(name, safe="")
        url = f"{api_base}/storage/v1/b/{bucket}/o/{enc_obj}?alt=media"
        code, data = raw_request(url, token, project, method="GET", timeout=15)
        if not (200 <= code < 300):
            continue
        try:
            raw_shard = json.loads(data.decode("utf-8", errors="ignore") or "{}")
        except Exception:
            continue
        if not isinstance(raw_shard, dict):
            continue
        rcanon = canonical_key(raw_shard.get("device_id") or stem)
        if rcanon in skip_canon:
            continue
        raw_shard["device_id"] = rcanon
        raw_shard["source_kind"] = "cloud"
        downloaded.append(raw_shard)

    emit({"ok": True, "bucket": bucket, "project": project, "shards": downloaded, "uploaded": uploaded})

elif action == "cleanup":
    raw_keys = req.get("canonicalKeys") if isinstance(req.get("canonicalKeys"), list) else []
    target_keys = {canonical_key(k) for k in raw_keys if isinstance(k, str) and k.strip()}

    all_names = list_objects(api_base, bucket, token, project, prefix="shards/")
    if all_names is None:
        reused = find_existing_bucket_across_projects(api_base, rm_base, token, project)
        if reused is not None:
            project, bucket, all_names = reused
    if all_names is None:
        emit({"ok": True, "bucket": bucket, "project": project, "deletedObjects": 0, "deletedBucket": False})

    deleted_objects = 0
    for name in all_names:
        if not is_safe_shard_name(name):
            continue
        stem = name[len("shards/"):-len(".json")]
        if canonical_key(stem) not in target_keys:
            continue
        enc_obj = urllib.parse.quote(name, safe="")
        url = f"{api_base}/storage/v1/b/{bucket}/o/{enc_obj}"
        code, data = raw_request(url, token, project, method="DELETE", timeout=15)
        if code in (200, 204):
            deleted_objects += 1
        elif code != 404:
            fail_http(code, data)

    remaining = list_objects(api_base, bucket, token, project, prefix=None, max_results=5)
    deleted_bucket = False
    if remaining is not None and len(remaining) == 0:
        url = f"{api_base}/storage/v1/b/{bucket}"
        code, data = raw_request(url, token, project, method="DELETE", timeout=15)
        if code in (200, 204):
            deleted_bucket = True
        elif code not in (404, 409):
            fail_http(code, data)

    emit({"ok": True, "bucket": bucket, "project": project, "deletedObjects": deleted_objects, "deletedBucket": deleted_bucket})

else:
    emit({"ok": False, "code": "invalid_request", "error": f"unknown action: {action}"})
"""#

    private let deps: ProviderDeps
    private let apiBase: URL
    private let resourceManagerBase: URL
    private let localGcloud: LocalGcloudProvider?
    private let sshRelay: SSHRelayTransport?
    private let oauthProvider: OAuthProvider?

    public init(
        deps: ProviderDeps,
        apiBase: URL = AgyGCSSync.defaultAPIBase,
        resourceManagerBase: URL = AgyGCSSync.defaultResourceManagerBase,
        localGcloud: LocalGcloudProvider? = nil,
        sshRelay: SSHRelayTransport? = nil,
        oauthProvider: OAuthProvider? = nil
    ) {
        self.deps = deps
        self.apiBase = apiBase
        self.resourceManagerBase = resourceManagerBase
        self.localGcloud = localGcloud
        self.sshRelay = sshRelay
        self.oauthProvider = oauthProvider
    }

    public static func isValidBucketName(_ raw: String) -> Bool {
        let b = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard b.count >= 3, b.count <= 63 else { return false }
        let bytes = Array(b.utf8)
        let isLowAlphaNum: (UInt8) -> Bool = { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x7A) }
        guard isLowAlphaNum(bytes.first!), isLowAlphaNum(bytes.last!) else { return false }
        for c in bytes {
            if !(isLowAlphaNum(c) || c == 0x2D || c == 0x5F || c == 0x2E) { return false }
        }
        return !b.contains("..")
    }

    /// Deterministic private GCS bucket name derived from a GCP project ID (`<slug>-gauge-usage`, <= 63 chars).
    public static func defaultBucketName(project rawProject: String) -> String? {
        let lowered = rawProject.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var slug = ""
        var prevDash = false
        for scalar in lowered.unicodeScalars {
            let v = scalar.value
            let isAlnum = (v >= 97 && v <= 122) || (v >= 48 && v <= 57)
            if isAlnum {
                slug.unicodeScalars.append(scalar)
                prevDash = false
            } else if !prevDash && !slug.isEmpty {
                slug.append("-")
                prevDash = true
            }
        }
        while slug.hasSuffix("-") { slug.removeLast() }
        let suffix = "-gauge-usage"
        var trimmed = String(slug.prefix(63 - suffix.count))
        while trimmed.hasSuffix("-") { trimmed.removeLast() }
        guard !trimmed.isEmpty else { return nil }
        let candidate = trimmed + suffix
        return isValidBucketName(candidate) ? candidate : nil
    }

    static func isSafeShardObjectName(_ name: String) -> Bool {
        guard name.hasPrefix("shards/"), name.hasSuffix(".json") else { return false }
        let stem = String(name.dropFirst("shards/".count).dropLast(".json".count))
        guard !stem.isEmpty, stem.utf8.count <= 128 else { return false }
        return !stem.contains("/") && !stem.contains("..") && !stem.contains("\\")
    }

    static func findLocalGcloudBinary() -> String? {
        let fm = FileManager.default
        let envPath = ProcessInfo.processInfo.environment["PATH"] ?? ""
        var candidates = envPath
            .split(separator: ":")
            .map { URL(fileURLWithPath: String($0), isDirectory: true).appendingPathComponent("gcloud").path }
        let home = fm.homeDirectoryForCurrentUser.path
        candidates.append(contentsOf: [
            "/opt/homebrew/bin/gcloud",
            "/usr/local/bin/gcloud",
            "\(home)/.local/bin/gcloud",
            "\(home)/google-cloud-sdk/bin/gcloud",
        ])
        for path in candidates where fm.isExecutableFile(atPath: path) {
            return path
        }
        return nil
    }

    static func fetchLocalGcloud() async throws -> (token: String, project: String) {
        guard let bin = findLocalGcloudBinary() else {
            throw ProviderError.notConfigured("local gcloud CLI not found")
        }
        let (tokOut, _, tokCode) = try await AgySSHScanner.runProcess(
            executable: bin,
            arguments: ["auth", "print-access-token"],
            stdinData: Data(),
            timeout: 8,
            maxBytes: 64 * 1024
        )
        let token = String(decoding: tokOut, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard tokCode == 0, !token.isEmpty else {
            throw ProviderError.notConfigured("local gcloud is not signed in")
        }
        let (projOut, _, projCode) = try await AgySSHScanner.runProcess(
            executable: bin,
            arguments: ["config", "get-value", "project"],
            stdinData: Data(),
            timeout: 5,
            maxBytes: 16 * 1024
        )
        let project = String(decoding: projOut, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard projCode == 0, !project.isEmpty, project != "(unset)" else {
            throw ProviderError.notConfigured("local gcloud default project is not configured")
        }
        return (token, project)
    }

    private func resolveLocalGcloud() async throws -> (token: String, project: String, bucket: String)? {
        do {
            let (token, project) = if let localGcloud {
                try await localGcloud()
            } else {
                try await Self.fetchLocalGcloud()
            }
            guard !token.isEmpty, let bucket = Self.defaultBucketName(project: project) else { return nil }
            return (token, project, bucket)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return nil
        }
    }

    private func resolveOAuth() async throws -> (token: String, label: String)? {
        if let oauthProvider {
            do {
                let res = try await oauthProvider()
                return res.token.isEmpty ? nil : res
            } catch is CancellationError {
                throw CancellationError()
            } catch let err as ProviderError where err.isNotConfigured {
                return nil
            } catch let err as ProviderError where err.isExpiredAuth {
                await deps.flushTokens()
                throw err
            }
        }

        var lastAuthError: Error?
        for slot in 1...AntigravityConstants.maxAccounts {
            do {
                let auth = try await deps.googleAuth(scopes: AntigravityConstants.scopes, source: .antigravity(slot: slot))
                if !auth.token.isEmpty { return (auth.token, "Google sign-in") }
            } catch is CancellationError {
                throw CancellationError()
            } catch let err as ProviderError where err.isNotConfigured {
                continue
            } catch let err as ProviderError where err.isExpiredAuth {
                lastAuthError = err
            } catch {
                if lastAuthError == nil { lastAuthError = error }
            }
        }

        do {
            let auth = try await deps.googleAuth(scopes: ["https://www.googleapis.com/auth/cloud-platform"], source: .gcp)
            if !auth.token.isEmpty { return (auth.token, "GCP ADC") }
        } catch is CancellationError {
            throw CancellationError()
        } catch let err as ProviderError where err.isNotConfigured {
            // Fall through
        } catch let err as ProviderError where err.isExpiredAuth {
            lastAuthError = err
        } catch {
            if lastAuthError == nil { lastAuthError = error }
        }

        if let err = lastAuthError {
            if let prov = err as? ProviderError, prov.isExpiredAuth {
                await deps.flushTokens()
            }
            throw err
        }
        return nil
    }

    private func session(for base: URL) async -> URLSession {
        if let host = base.host?.lowercased(), host == "127.0.0.1" || host == "localhost" {
            return deps.localDirectSession()
        }
        return await deps.session()
    }

    private func loopbackURLString(_ base: URL) -> String? {
        guard let host = base.host?.lowercased(), host == "127.0.0.1" || host == "localhost" else { return nil }
        return base.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    // MARK: - Zero-Config 3-Tier Sync & Cleanup (Local gcloud -> LAN SSH gcloud -> Built-in Google OAuth/ADC)

    /// Syncs normalized `shards/<canonicalHostKey>.json` objects across a 3-tier zero-config chain:
    /// 1) Local `gcloud` CLI, 2) LAN SSH `gcloud` relay, 3) Gauge built-in Google OAuth / `.gcp` ADC.
    /// Guarantees existing `*-gauge-usage` buckets are reused across active projects before ever creating one.
    public func sync(
        localShards: [AgyUsageShard],
        skipCanonicalKeys: Set<String> = [],
        relayHosts: [String] = [],
        preferredTarget: (project: String, bucket: String)? = nil
    ) async throws -> AgyCloudSyncOutcome {
        let allSkip = skipCanonicalKeys.union(localShards.map { AgyUsageShard.canonicalHostKey(for: $0.deviceId) })
        let validRelays = AgySSHScanner.dedupeValidHosts(relayHosts)
        var fallbackError: Error?

        // Tier 1: Local gcloud CLI
        if let local = try await resolveLocalGcloud() {
            do {
                let res = try await directGcloudSync(
                    token: local.token,
                    defaultProject: local.project,
                    defaultBucket: local.bucket,
                    localShards: localShards,
                    skipCanonicalKeys: allSkip
                )
                return .synced(shards: res.remoteShards, bucket: res.bucket, project: res.project, relay: "local gcloud", uploaded: res.uploaded)
            } catch is CancellationError {
                throw CancellationError()
            } catch let directErr {
                if Self.shouldFallbackToRelay(directErr) {
                    fallbackError = directErr
                } else {
                    throw directErr
                }
            }
        }

        // Tier 2: LAN SSH gcloud relay
        if !validRelays.isEmpty {
            let payload = RelayRequest(
                action: "sync",
                location: Self.defaultLocation,
                shards: localShards,
                skipCanonicalKeys: Array(allSkip).sorted(),
                canonicalKeys: nil,
                apiBase: loopbackURLString(apiBase),
                resourceManagerBase: loopbackURLString(resourceManagerBase)
            )
            do {
                switch try await executeSSHRelay(request: payload, relayHosts: validRelays) {
                case .succeeded(let reply, let host):
                    var remoteShards: [AgyUsageShard] = []
                    for var remote in (reply.shards ?? []) {
                        let canon = AgyUsageShard.canonicalHostKey(for: remote.deviceId)
                        if allSkip.contains(canon) { continue }
                        remote.deviceId = canon
                        remote.sourceKind = .cloud
                        remoteShards.append(remote)
                    }
                    return .synced(
                        shards: remoteShards,
                        bucket: reply.bucket ?? "",
                        project: reply.project ?? "",
                        relay: host,
                        uploaded: reply.uploaded ?? localShards.count
                    )
                case .unavailable:
                    break
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                fallbackError = error
            }
        }

        // Tier 3: Built-in Google OAuth (slot 1...3) + local GCP ADC
        if let oauth = try await resolveOAuth() {
            let res = try await directOAuthSync(
                token: oauth.token,
                localShards: localShards,
                skipCanonicalKeys: allSkip,
                preferredTarget: preferredTarget
            )
            return .synced(shards: res.remoteShards, bucket: res.bucket, project: res.project, relay: oauth.label, uploaded: res.uploaded)
        }

        if let err = fallbackError {
            throw err
        }
        return .unavailable(reason: "Sign in or use a LAN gcloud host")
    }

    /// Deletes all remote shards belonging to `canonicalKeys` (including legacy `shards/ssh-<host>.json` duplicates)
    /// and deletes the bucket itself if no objects remain. Never creates a bucket.
    public func cleanup(
        canonicalKeys: Set<String>,
        relayHosts: [String] = [],
        preferredTarget: (project: String, bucket: String)? = nil
    ) async -> AgyCloudCleanupResult {
        let cleanKeys = Set(canonicalKeys.map { AgyUsageShard.canonicalHostKey(for: $0) }).filter { !$0.isEmpty }

        // Tier 1: Local gcloud CLI
        if let local = try? await resolveLocalGcloud() {
            if let res = try? await directGcloudCleanup(
                token: local.token,
                defaultProject: local.project,
                defaultBucket: local.bucket,
                canonicalKeys: cleanKeys,
                preferredTarget: preferredTarget
            ) {
                return Self.formatCleanupResult(
                    remoteReached: true,
                    deletedObjects: res.deletedObjects,
                    deletedBucket: res.deletedBucket,
                    bucket: res.bucket,
                    relay: "local gcloud"
                )
            }
        }

        // Tier 2: LAN SSH gcloud relay
        let validRelays = AgySSHScanner.dedupeValidHosts(relayHosts)
        var relayFailed = false
        if !validRelays.isEmpty {
            let payload = RelayRequest(
                action: "cleanup",
                location: nil,
                shards: nil,
                skipCanonicalKeys: nil,
                canonicalKeys: Array(cleanKeys).sorted(),
                apiBase: loopbackURLString(apiBase),
                resourceManagerBase: loopbackURLString(resourceManagerBase)
            )
            do {
                switch try await executeSSHRelay(request: payload, relayHosts: validRelays) {
                case .succeeded(let reply, let host):
                    return Self.formatCleanupResult(
                        remoteReached: true,
                        deletedObjects: reply.deletedObjects ?? 0,
                        deletedBucket: reply.deletedBucket ?? false,
                        bucket: reply.bucket ?? "",
                        relay: host
                    )
                case .unavailable:
                    break
                }
            } catch {
                relayFailed = true
            }
        }

        // Tier 3: Built-in Google OAuth / GCP ADC (Pass 1 scan only, never creates bucket)
        if let oauth = try? await resolveOAuth() {
            if let res = try? await directOAuthCleanup(
                token: oauth.token,
                canonicalKeys: cleanKeys,
                preferredTarget: preferredTarget
            ) {
                return Self.formatCleanupResult(
                    remoteReached: true,
                    deletedObjects: res.deletedObjects,
                    deletedBucket: res.deletedBucket,
                    bucket: res.bucket,
                    relay: oauth.label
                )
            }
            relayFailed = true
        }

        return AgyCloudCleanupResult(
            remoteReached: false,
            message: relayFailed
                ? "Cloud sync off · local cleared (remote cleanup skipped)"
                : "Cloud sync off · local cache cleared"
        )
    }

    private static func formatCleanupResult(
        remoteReached: Bool,
        deletedObjects: Int,
        deletedBucket: Bool,
        bucket: String,
        relay: String
    ) -> AgyCloudCleanupResult {
        let message: String
        if deletedBucket {
            message = "Cloud sync off · removed bucket"
        } else if deletedObjects > 0 {
            message = "Cloud sync off · cleaned \(deletedObjects) remote shard\(deletedObjects == 1 ? "" : "s")"
        } else {
            message = "Cloud sync off"
        }
        return AgyCloudCleanupResult(
            remoteReached: remoteReached,
            deletedObjects: deletedObjects,
            deletedBucket: deletedBucket,
            bucket: bucket,
            relay: relay,
            message: message
        )
    }

    // MARK: - Direct GCS & Resource Manager REST Operations

    private enum BucketListProbe {
        case found([String])
        case notFound
        case forbidden(String)
        case unauthorized(String)
    }

    private func listActiveProjects(token: String, flushOnAuthError: Bool) async throws -> [String] {
        struct ProjectsReply: Decodable {
            struct Project: Decodable {
                let projectId: String?
                let lifecycleState: String?
            }
            let projects: [Project]?
            let nextPageToken: String?
        }

        let rmSession = await session(for: resourceManagerBase)
        var result: [String] = []
        var seen = Set<String>()
        var pageToken: String? = nil
        var pages = 0

        repeat {
            var comps = URLComponents(url: resourceManagerBase.appendingPathComponent("v1/projects"), resolvingAgainstBaseURL: false)!
            var query = [URLQueryItem(name: "filter", value: "lifecycleState:ACTIVE")]
            if let pageToken { query.append(URLQueryItem(name: "pageToken", value: pageToken)) }
            comps.queryItems = query
            guard let url = comps.url else { throw ProviderError.invalidResponse("invalid Resource Manager URL") }

            // Intentionally omit x-goog-user-project header on Resource Manager project listing.
            let (data, http) = try await sendGCSRequest(
                method: "GET",
                url: url,
                token: token,
                project: "",
                timeout: 12,
                session: rmSession
            )
            if http.statusCode == 401 || http.statusCode == 403 {
                if flushOnAuthError { await deps.flushTokens() }
                throw ProviderError.expiredAuth("GCP projects HTTP \(http.statusCode): \(HTTPClientHelper.snippet(data, limit: 180))")
            }
            try Self.validateStatus(http.statusCode, data: data, context: "list projects")
            let reply = try JSONCoding.decode(ProjectsReply.self, from: data)
            for item in (reply.projects ?? []) {
                guard let pid = item.projectId?.trimmingCharacters(in: .whitespacesAndNewlines), !pid.isEmpty else { continue }
                if let state = item.lifecycleState, state != "ACTIVE" { continue }
                if seen.insert(pid).inserted { result.append(pid) }
            }
            pageToken = reply.nextPageToken
            pages += 1
        } while pageToken != nil && pages < 5

        return result
    }

    private func findExistingBucketAcrossProjects(
        token: String,
        projects: [String],
        excluding: String? = nil,
        session: URLSession,
        flushOnUnauthorized: Bool
    ) async throws -> (found: (project: String, bucket: String, names: [String])?, missingCandidates: [(project: String, bucket: String)], forbiddenError: String?) {
        var missingCandidates: [(project: String, bucket: String)] = []
        var firstForbidden: String?

        for project in projects where project != excluding {
            try Task.checkCancellation()
            guard let bucket = Self.defaultBucketName(project: project) else { continue }
            switch try await probeBucketObjects(bucket: bucket, project: project, token: token, session: session, prefix: "shards/") {
            case .found(let names):
                return ((project, bucket, names), missingCandidates, firstForbidden)
            case .notFound:
                missingCandidates.append((project, bucket))
            case .forbidden(let msg):
                if firstForbidden == nil { firstForbidden = msg }
            case .unauthorized(let msg):
                if flushOnUnauthorized { await deps.flushTokens() }
                throw ProviderError.expiredAuth(msg)
            }
        }
        return (nil, missingCandidates, firstForbidden)
    }

    private func directGcloudSync(
        token: String,
        defaultProject: String,
        defaultBucket: String,
        localShards: [AgyUsageShard],
        skipCanonicalKeys: Set<String>
    ) async throws -> (remoteShards: [AgyUsageShard], project: String, bucket: String, uploaded: Int) {
        let gcsSession = await session(for: apiBase)
        var activeProject = defaultProject
        var activeBucket = defaultBucket
        let objectNames: [String]

        switch try await probeBucketObjects(bucket: defaultBucket, project: defaultProject, token: token, session: gcsSession, prefix: "shards/") {
        case .found(let names):
            objectNames = names
        case .notFound:
            // Best-effort cross-project reuse check before creating a new bucket on the default project.
            if let projects = try? await listActiveProjects(token: token, flushOnAuthError: false),
               let scan = try? await findExistingBucketAcrossProjects(
                   token: token,
                   projects: projects,
                   excluding: defaultProject,
                   session: gcsSession,
                   flushOnUnauthorized: false
               ),
               let reused = scan.found {
                activeProject = reused.project
                activeBucket = reused.bucket
                objectNames = reused.names
            } else {
                try await createPrivateBucket(bucket: defaultBucket, project: defaultProject, location: Self.defaultLocation, token: token, session: gcsSession)
                objectNames = []
            }
        case .unauthorized(let msg), .forbidden(let msg):
            throw ProviderError.expiredAuth(msg)
        }

        let (remoteShards, uploaded) = try await uploadAndDownload(
            objectNames: objectNames,
            bucket: activeBucket,
            project: activeProject,
            token: token,
            session: gcsSession,
            localShards: localShards,
            skipCanonicalKeys: skipCanonicalKeys,
            flushOnAuthError: false
        )
        return (remoteShards, activeProject, activeBucket, uploaded)
    }

    private func directOAuthSync(
        token: String,
        localShards: [AgyUsageShard],
        skipCanonicalKeys: Set<String>,
        preferredTarget: (project: String, bucket: String)?
    ) async throws -> (remoteShards: [AgyUsageShard], project: String, bucket: String, uploaded: Int) {
        let gcsSession = await session(for: apiBase)

        // Fast path: reuse cached (project, bucket) directly in 1 request without scanning /v1/projects.
        if let pref = preferredTarget, !pref.project.isEmpty, !pref.bucket.isEmpty {
            switch try await probeBucketObjects(bucket: pref.bucket, project: pref.project, token: token, session: gcsSession, prefix: "shards/") {
            case .found(let names):
                let (remoteShards, uploaded) = try await uploadAndDownload(
                    objectNames: names,
                    bucket: pref.bucket,
                    project: pref.project,
                    token: token,
                    session: gcsSession,
                    localShards: localShards,
                    skipCanonicalKeys: skipCanonicalKeys,
                    flushOnAuthError: true
                )
                return (remoteShards, pref.project, pref.bucket, uploaded)
            case .unauthorized(let msg):
                await deps.flushTokens()
                throw ProviderError.expiredAuth(msg)
            case .notFound, .forbidden:
                break
            }
        }

        // Pass 1: Scan all active projects and reuse the first existing `*-gauge-usage` bucket (never create).
        let projects = try await listActiveProjects(token: token, flushOnAuthError: true)
        guard !projects.isEmpty else {
            throw ProviderError.notConfigured("No active Google Cloud project found for this account")
        }
        let scan = try await findExistingBucketAcrossProjects(
            token: token,
            projects: projects,
            session: gcsSession,
            flushOnUnauthorized: true
        )

        let activeProject: String
        let activeBucket: String
        let objectNames: [String]

        if let reused = scan.found {
            activeProject = reused.project
            activeBucket = reused.bucket
            objectNames = reused.names
        } else {
            // Pass 2: Zero existing buckets across the entire account -> create once on the first eligible project.
            var candidates = scan.missingCandidates
            let missingSet = Set(candidates.map(\.project))
            for project in projects where !missingSet.contains(project) {
                if let bucket = Self.defaultBucketName(project: project) {
                    candidates.append((project, bucket))
                }
            }
            var created: (project: String, bucket: String)?
            var lastErr: Error?
            for cand in candidates {
                try Task.checkCancellation()
                do {
                    try await createPrivateBucket(bucket: cand.bucket, project: cand.project, location: Self.defaultLocation, token: token, session: gcsSession)
                    created = cand
                    break
                } catch is CancellationError {
                    throw CancellationError()
                } catch let err as ProviderError where err.isExpiredAuth {
                    if err.localizedDescription.contains("HTTP 401") {
                        await deps.flushTokens()
                        throw err
                    }
                    if lastErr == nil { lastErr = err }
                } catch {
                    if lastErr == nil { lastErr = error }
                }
            }
            guard let chosen = created else {
                if let lastErr { throw lastErr }
                throw ProviderError.httpStatus(403, scan.forbiddenError ?? "No GCP project with Cloud Storage access")
            }
            activeProject = chosen.project
            activeBucket = chosen.bucket
            objectNames = []
        }

        let (remoteShards, uploaded) = try await uploadAndDownload(
            objectNames: objectNames,
            bucket: activeBucket,
            project: activeProject,
            token: token,
            session: gcsSession,
            localShards: localShards,
            skipCanonicalKeys: skipCanonicalKeys,
            flushOnAuthError: true
        )
        return (remoteShards, activeProject, activeBucket, uploaded)
    }

    private func uploadAndDownload(
        objectNames: [String],
        bucket: String,
        project: String,
        token: String,
        session: URLSession,
        localShards: [AgyUsageShard],
        skipCanonicalKeys: Set<String>,
        flushOnAuthError: Bool
    ) async throws -> (remoteShards: [AgyUsageShard], uploaded: Int) {
        var skipCanon = skipCanonicalKeys
        var uploaded = 0
        for shard in localShards {
            let canon = AgyUsageShard.canonicalHostKey(for: shard.deviceId)
            skipCanon.insert(canon)
            var normalized = shard
            normalized.deviceId = canon
            do {
                try await uploadShard(normalized, canonicalId: canon, bucket: bucket, project: project, token: token, session: session)
            } catch let err as ProviderError where err.isExpiredAuth && flushOnAuthError {
                await deps.flushTokens()
                throw err
            }
            uploaded += 1
        }

        var remoteShards: [AgyUsageShard] = []
        for name in objectNames {
            try Task.checkCancellation()
            guard Self.isSafeShardObjectName(name) else { continue }
            let stem = String(name.dropFirst("shards/".count).dropLast(".json".count))
            if skipCanon.contains(AgyUsageShard.canonicalHostKey(for: stem)) { continue }
            do {
                var remote = try await downloadShard(objectName: name, bucket: bucket, project: project, token: token, session: session)
                let canon = AgyUsageShard.canonicalHostKey(for: remote.deviceId)
                if skipCanon.contains(canon) { continue }
                remote.deviceId = canon
                remote.sourceKind = .cloud
                remoteShards.append(remote)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                continue
            }
        }
        return (remoteShards, uploaded)
    }

    private func directGcloudCleanup(
        token: String,
        defaultProject: String,
        defaultBucket: String,
        canonicalKeys: Set<String>,
        preferredTarget: (project: String, bucket: String)?
    ) async throws -> (deletedObjects: Int, deletedBucket: Bool, bucket: String) {
        let gcsSession = await session(for: apiBase)
        if let pref = preferredTarget, !pref.project.isEmpty, !pref.bucket.isEmpty,
           case .found(let names) = try await probeBucketObjects(bucket: pref.bucket, project: pref.project, token: token, session: gcsSession, prefix: "shards/") {
            let res = try await deleteShardsAndEmptyBucket(names: names, bucket: pref.bucket, project: pref.project, token: token, session: gcsSession, canonicalKeys: canonicalKeys)
            return (res.deletedObjects, res.deletedBucket, pref.bucket)
        }
        switch try await probeBucketObjects(bucket: defaultBucket, project: defaultProject, token: token, session: gcsSession, prefix: "shards/") {
        case .found(let names):
            let res = try await deleteShardsAndEmptyBucket(names: names, bucket: defaultBucket, project: defaultProject, token: token, session: gcsSession, canonicalKeys: canonicalKeys)
            return (res.deletedObjects, res.deletedBucket, defaultBucket)
        case .notFound:
            if let projects = try? await listActiveProjects(token: token, flushOnAuthError: false),
               let scan = try? await findExistingBucketAcrossProjects(token: token, projects: projects, excluding: defaultProject, session: gcsSession, flushOnUnauthorized: false),
               let reused = scan.found {
                let res = try await deleteShardsAndEmptyBucket(names: reused.names, bucket: reused.bucket, project: reused.project, token: token, session: gcsSession, canonicalKeys: canonicalKeys)
                return (res.deletedObjects, res.deletedBucket, reused.bucket)
            }
            return (0, false, defaultBucket)
        case .unauthorized(let msg), .forbidden(let msg):
            throw ProviderError.expiredAuth(msg)
        }
    }

    private func directOAuthCleanup(
        token: String,
        canonicalKeys: Set<String>,
        preferredTarget: (project: String, bucket: String)?
    ) async throws -> (deletedObjects: Int, deletedBucket: Bool, bucket: String) {
        let gcsSession = await session(for: apiBase)
        if let pref = preferredTarget, !pref.project.isEmpty, !pref.bucket.isEmpty {
            switch try await probeBucketObjects(bucket: pref.bucket, project: pref.project, token: token, session: gcsSession, prefix: "shards/") {
            case .found(let names):
                let res = try await deleteShardsAndEmptyBucket(names: names, bucket: pref.bucket, project: pref.project, token: token, session: gcsSession, canonicalKeys: canonicalKeys)
                return (res.deletedObjects, res.deletedBucket, pref.bucket)
            case .unauthorized(let msg):
                await deps.flushTokens()
                throw ProviderError.expiredAuth(msg)
            case .notFound, .forbidden:
                break
            }
        }
        let projects = try await listActiveProjects(token: token, flushOnAuthError: true)
        let scan = try await findExistingBucketAcrossProjects(token: token, projects: projects, session: gcsSession, flushOnUnauthorized: true)
        guard let reused = scan.found else {
            return (0, false, "")
        }
        let res = try await deleteShardsAndEmptyBucket(names: reused.names, bucket: reused.bucket, project: reused.project, token: token, session: gcsSession, canonicalKeys: canonicalKeys)
        return (res.deletedObjects, res.deletedBucket, reused.bucket)
    }

    private func deleteShardsAndEmptyBucket(
        names: [String],
        bucket: String,
        project: String,
        token: String,
        session: URLSession,
        canonicalKeys: Set<String>
    ) async throws -> (deletedObjects: Int, deletedBucket: Bool) {
        var deletedObjects = 0
        for name in names where Self.isSafeShardObjectName(name) {
            let stem = String(name.dropFirst("shards/".count).dropLast(".json".count))
            guard canonicalKeys.contains(AgyUsageShard.canonicalHostKey(for: stem)) else { continue }
            if try await deleteObject(objectName: name, bucket: bucket, project: project, token: token, session: session) {
                deletedObjects += 1
            }
        }
        let remainingProbe = try await probeBucketObjects(bucket: bucket, project: project, token: token, session: session, prefix: nil, maxResults: 5)
        var deletedBucket = false
        if case .found(let remaining) = remainingProbe, remaining.isEmpty {
            deletedBucket = try await deleteBucket(bucket: bucket, project: project, token: token, session: session)
        }
        return (deletedObjects, deletedBucket)
    }

    private func objectURL(bucket: String, objectName: String, query: String = "") throws -> URL {
        guard Self.isSafeShardObjectName(objectName),
              let encodedObj = objectName.addingPercentEncoding(withAllowedCharacters: Self.rfc3986Unreserved) else {
            throw ProviderError.invalidResponse("unsafe GCS object name")
        }
        let baseStr = apiBase.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let suffix = query.isEmpty ? "" : "?\(query)"
        guard let url = URL(string: "\(baseStr)/storage/v1/b/\(bucket)/o/\(encodedObj)\(suffix)") else {
            throw ProviderError.invalidResponse("invalid GCS object URL")
        }
        return url
    }

    private func sendGCSRequest(
        method: String,
        url: URL,
        token: String,
        project: String,
        body: Data? = nil,
        contentType: String? = nil,
        timeout: TimeInterval = 15,
        session: URLSession
    ) async throws -> (Data, HTTPURLResponse) {
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = timeout
        req.httpBody = body
        if let contentType {
            req.setValue(contentType, forHTTPHeaderField: "Content-Type")
        }
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if !project.isEmpty {
            req.setValue(project, forHTTPHeaderField: "x-goog-user-project")
        }
        return try await HTTPClientHelper.doData(session: session, request: req, maxBytes: Self.maxHTTPBytes)
    }

    private func createPrivateBucket(bucket: String, project: String, location: String, token: String, session: URLSession) async throws {
        var comps = URLComponents(url: apiBase.appendingPathComponent("storage/v1/b"), resolvingAgainstBaseURL: false)!
        comps.queryItems = [URLQueryItem(name: "project", value: project)]
        guard let url = comps.url else { throw ProviderError.invalidResponse("invalid bucket endpoint URL") }
        let payload: [String: Any] = [
            "name": bucket,
            "location": location,
            "storageClass": "STANDARD",
            "iamConfiguration": [
                "publicAccessPrevention": "enforced",
                "uniformBucketLevelAccess": ["enabled": true],
            ],
        ]
        let (data, http) = try await sendGCSRequest(
            method: "POST",
            url: url,
            token: token,
            project: project,
            body: try JSONSerialization.data(withJSONObject: payload),
            contentType: "application/json",
            timeout: 20,
            session: session
        )
        if http.statusCode == 200 || http.statusCode == 201 || http.statusCode == 409 { return }
        try Self.validateStatus(http.statusCode, data: data, context: "create bucket")
    }

    private func uploadShard(
        _ shard: AgyUsageShard,
        canonicalId: String,
        bucket: String,
        project: String,
        token: String,
        session: URLSession
    ) async throws {
        var comps = URLComponents(url: apiBase.appendingPathComponent("upload/storage/v1/b/\(bucket)/o"), resolvingAgainstBaseURL: false)!
        comps.queryItems = [
            URLQueryItem(name: "uploadType", value: "media"),
            URLQueryItem(name: "name", value: "shards/\(canonicalId).json"),
        ]
        guard let url = comps.url else { throw ProviderError.invalidResponse("invalid upload URL") }
        let (data, http) = try await sendGCSRequest(
            method: "POST",
            url: url,
            token: token,
            project: project,
            body: try JSONCoding.encode(shard),
            contentType: "application/json",
            timeout: 20,
            session: session
        )
        try Self.validateStatus(http.statusCode, data: data, context: "upload shard")
    }

    /// Probes a bucket's objects, distinguishing 200 (found), 404 (notFound), 403 (forbidden), and 401 (unauthorized).
    private func probeBucketObjects(
        bucket: String,
        project: String,
        token: String,
        session: URLSession,
        prefix: String?,
        maxResults: Int? = nil
    ) async throws -> BucketListProbe {
        struct ListReply: Decodable {
            struct Item: Decodable { let name: String }
            let items: [Item]?
            let nextPageToken: String?
        }

        var allNames: [String] = []
        var pageToken: String? = nil
        var pages = 0

        repeat {
            var comps = URLComponents(url: apiBase.appendingPathComponent("storage/v1/b/\(bucket)/o"), resolvingAgainstBaseURL: false)!
            var items: [URLQueryItem] = []
            if let prefix { items.append(URLQueryItem(name: "prefix", value: prefix)) }
            if let maxResults { items.append(URLQueryItem(name: "maxResults", value: String(maxResults))) }
            if let pageToken { items.append(URLQueryItem(name: "pageToken", value: pageToken)) }
            if !items.isEmpty { comps.queryItems = items }
            guard let url = comps.url else { throw ProviderError.invalidResponse("invalid list URL") }

            let (data, http) = try await sendGCSRequest(method: "GET", url: url, token: token, project: project, session: session)
            if http.statusCode == 404 { return .notFound }
            if http.statusCode == 401 {
                return .unauthorized("GCS list objects HTTP 401: \(HTTPClientHelper.snippet(data, limit: 180))")
            }
            if http.statusCode == 403 {
                return .forbidden("GCS list objects HTTP 403: \(HTTPClientHelper.snippet(data, limit: 180))")
            }
            try Self.validateStatus(http.statusCode, data: data, context: "list objects")
            let reply = try JSONCoding.decode(ListReply.self, from: data)
            allNames.append(contentsOf: (reply.items ?? []).map(\.name))
            pageToken = maxResults == nil ? reply.nextPageToken : nil
            pages += 1
        } while pageToken != nil && pages < 10

        return .found(allNames)
    }

    private func downloadShard(
        objectName: String,
        bucket: String,
        project: String,
        token: String,
        session: URLSession
    ) async throws -> AgyUsageShard {
        let url = try objectURL(bucket: bucket, objectName: objectName, query: "alt=media")
        let (data, http) = try await sendGCSRequest(method: "GET", url: url, token: token, project: project, session: session)
        try Self.validateStatus(http.statusCode, data: data, context: "download shard")
        return try JSONCoding.decode(AgyUsageShard.self, from: data)
    }

    private func deleteObject(
        objectName: String,
        bucket: String,
        project: String,
        token: String,
        session: URLSession
    ) async throws -> Bool {
        guard let url = try? objectURL(bucket: bucket, objectName: objectName) else { return false }
        let (data, http) = try await sendGCSRequest(method: "DELETE", url: url, token: token, project: project, session: session)
        if http.statusCode == 200 || http.statusCode == 204 { return true }
        if http.statusCode == 404 { return false }
        try Self.validateStatus(http.statusCode, data: data, context: "delete shard")
        return false
    }

    private func deleteBucket(bucket: String, project: String, token: String, session: URLSession) async throws -> Bool {
        let url = apiBase.appendingPathComponent("storage/v1/b/\(bucket)")
        let (data, http) = try await sendGCSRequest(method: "DELETE", url: url, token: token, project: project, session: session)
        if http.statusCode == 200 || http.statusCode == 204 { return true }
        if http.statusCode == 404 || http.statusCode == 409 { return false }
        try Self.validateStatus(http.statusCode, data: data, context: "delete bucket")
        return false
    }

    private static func validateStatus(_ code: Int, data: Data, context: String) throws {
        switch code {
        case 200..<300: return
        case 401, 403: throw ProviderError.expiredAuth("GCS \(context) HTTP \(code): \(HTTPClientHelper.snippet(data, limit: 180))")
        case 404: throw ProviderError.httpStatus(404, "GCS bucket or object not found (\(context))")
        case 429: throw ProviderError.rateLimited("GCS \(context) HTTP 429")
        default: throw ProviderError.httpStatus(code, "GCS \(context): \(HTTPClientHelper.snippet(data, limit: 180))")
        }
    }

    // MARK: - LAN SSH gcloud Relay Execution

    private struct RelayRequest: Encodable {
        let action: String
        let location: String?
        let shards: [AgyUsageShard]?
        let skipCanonicalKeys: [String]?
        let canonicalKeys: [String]?
        let apiBase: String?
        let resourceManagerBase: String?
    }

    private struct RelayReply: Decodable {
        let ok: Bool
        let code: String?
        let status: Int?
        let error: String?
        let bucket: String?
        let project: String?
        let uploaded: Int?
        let shards: [AgyUsageShard]?
        let deletedObjects: Int?
        let deletedBucket: Bool?
    }

    private enum RelayOutcome {
        case succeeded(RelayReply, host: String)
        case unavailable(reason: String)
    }

    private static func shouldFallbackToRelay(_ error: Error) -> Bool {
        guard let prov = error as? ProviderError else { return true }
        switch prov {
        case .notConfigured, .expiredAuth: return true
        case .httpStatus, .rateLimited, .network, .invalidResponse: return false
        }
    }

    private func executeSSHRelay(request: RelayRequest, relayHosts: [String]) async throws -> RelayOutcome {
        let reqData = try JSONCoding.encode(request)
        var bestError: ProviderError?
        var authError: ProviderError?

        for host in relayHosts {
            try Task.checkCancellation()
            let rawOut: Data
            do {
                if let sshRelay {
                    rawOut = try await sshRelay(host, reqData)
                } else {
                    let escaped = Self.relayPythonScript.replacingOccurrences(of: "'", with: "'\\''")
                    rawOut = try await AgySSHScanner.runSSH(
                        host: host,
                        remoteCommand: "python3 -c '\(escaped)'",
                        stdinData: reqData,
                        timeout: 25
                    )
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                continue
            }

            guard let reply = try? JSONCoding.decode(RelayReply.self, from: rawOut) else {
                if bestError == nil { bestError = .invalidResponse("invalid relay response from \(host)") }
                continue
            }
            if reply.ok { return .succeeded(reply, host: host) }

            let code = reply.code ?? ""
            let status = reply.status ?? 0
            let msg = reply.error ?? "relay failed"

            if code == "no_gcloud" { continue }
            if code == "http_error" {
                if status == 401 || status == 403 {
                    if authError == nil { authError = .expiredAuth("\(host): HTTP \(status) \(msg)") }
                } else if status == 429 {
                    if bestError == nil { bestError = .rateLimited("GCS \(request.action) via \(host) HTTP 429") }
                } else {
                    if bestError == nil { bestError = .httpStatus(status > 0 ? status : 500, "GCS \(request.action) via \(host): \(msg)") }
                }
                continue
            }
            if code == "network_error" {
                if bestError == nil { bestError = .network("GCS \(request.action) via \(host): \(msg)") }
                continue
            }
            if bestError == nil { bestError = .invalidResponse("\(host): \(msg)") }
        }

        if let err = bestError ?? authError {
            throw err
        }
        return .unavailable(reason: "No gcloud host on LAN")
    }
}
