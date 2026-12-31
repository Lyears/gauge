import Foundation

// MARK: - Zero-Config Cloud Sync (Local gcloud CLI, LAN SSH gcloud Relay, or Built-in Google OAuth/ADC)

public struct AgyCloudSyncHints: Equatable, Sendable {
    /// Known remote shard canonical keys (excluding local/SSH keys) from the last discovery/sync.
    /// When `allowSkipListObjects == true` and `forceDiscovery == false`, an empty list represents
    /// the 0-other-devices case and still skips `ListObjects`.
    public var knownRemoteKeys: [String]
    /// Canonical key -> last seen ETag string (raw HTTP `ETag` header or GCS `items[].etag`).
    public var knownETags: [String: String]
    /// When true, forces a `ListObjects` discovery pass even if `allowSkipListObjects` is true.
    public var forceDiscovery: Bool
    /// True when the caller has already completed discovery for the target bucket within the
    /// discovery cadence window. Distinguishes "never discovered" (`false`) from "0 remote peers" (`true`).
    public var allowSkipListObjects: Bool

    public init(
        knownRemoteKeys: [String] = [],
        knownETags: [String: String] = [:],
        forceDiscovery: Bool = false,
        allowSkipListObjects: Bool = false
    ) {
        self.knownRemoteKeys = knownRemoteKeys
        self.knownETags = knownETags
        self.forceDiscovery = forceDiscovery
        self.allowSkipListObjects = allowSkipListObjects
    }
}

public struct AgyCloudSyncResult: Equatable, Sendable {
    public var shards: [AgyUsageShard]
    public var bucket: String
    public var project: String
    public var relay: String
    public var uploaded: Int
    public var didDiscover: Bool
    public var knownRemoteKeys: [String]
    public var remoteETags: [String: String]
    public var unchangedKeys: Set<String>
    public var missingKeys: Set<String>
    /// When `didDiscover == true`, canonical keys in `skipCanonicalKeys ∪ localShards` confirmed
    /// present in `bucket` at the end of this sync (seen in `ListObjects` or uploaded now).
    /// `nil` when `didDiscover == false` or omitted by a legacy relay mock.
    public var presentSkippedKeys: Set<String>?

    public init(
        shards: [AgyUsageShard],
        bucket: String,
        project: String,
        relay: String,
        uploaded: Int,
        didDiscover: Bool = true,
        knownRemoteKeys: [String] = [],
        remoteETags: [String: String] = [:],
        unchangedKeys: Set<String> = [],
        missingKeys: Set<String> = [],
        presentSkippedKeys: Set<String>? = nil
    ) {
        self.shards = shards
        self.bucket = bucket
        self.project = project
        self.relay = relay
        self.uploaded = uploaded
        self.didDiscover = didDiscover
        self.knownRemoteKeys = knownRemoteKeys
        self.remoteETags = remoteETags
        self.unchangedKeys = unchangedKeys
        self.missingKeys = missingKeys
        self.presentSkippedKeys = presentSkippedKeys
    }
}

public enum AgyCloudSyncOutcome: Equatable, Sendable {
    case synced(AgyCloudSyncResult)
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
    /// Fetches an ephemeral token via `gcloud` (never printed/stored), skips Class A `ListObjects`
    /// on fresh direct-GET ticks using `If-None-Match` (Class B), auto-creates `<project>-gauge-usage`
    /// with soft-delete disabled on 404, syncs `shards/<canonical>.json`, or cleans up managed shards.
    static let relayPythonScript: String = #"""
import json, os, re, shutil, subprocess, sys, urllib.error, urllib.parse, urllib.request

MAX_HTTP_BYTES = 8 * 1024 * 1024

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
    return s[4:] if (s.startswith("ssh-") and len(s) > 4) else s

def is_valid_bucket_name(raw):
    if not isinstance(raw, str):
        return False
    b = raw.strip()
    return bool(re.fullmatch(r"[a-z0-9][a-z0-9._-]{1,61}[a-z0-9]", b)) and ".." not in b

def is_valid_project_id(raw):
    return isinstance(raw, str) and bool(re.fullmatch(r"[A-Za-z0-9.:_-]{1,100}", raw.strip()))

def default_bucket_name(project):
    slug = re.sub(r"[^a-z0-9]+", "-", str(project or "").strip().lower()).strip("-")
    suffix = "-gauge-usage"
    slug = slug[: 63 - len(suffix)].strip("-")
    cand = (slug + suffix) if slug else ""
    return cand if is_valid_bucket_name(cand) else None

def is_safe_shard_name(name):
    if not isinstance(name, str) or not (name.startswith("shards/") and name.endswith(".json")):
        return False
    stem = name[len("shards/"):-len(".json")]
    return bool(stem) and len(stem.encode("utf-8")) <= 128 and "/" not in stem and ".." not in stem and "\\" not in stem

def canonical_etag_value(raw):
    if not isinstance(raw, str):
        return None
    s = raw.strip()
    if s.startswith("W/") or s.startswith("w/"):
        s = s[2:]
    if s.startswith('"') and s.endswith('"') and len(s) >= 2:
        s = s[1:-1]
    if not s:
        return None
    for ch in s:
        o = ord(ch)
        if o <= 0x20 or o == 0x22 or o == 0x7F:
            return None
    return s

def normalize_etag(raw):
    opaque = canonical_etag_value(raw)
    return ('"' + opaque + '"') if opaque else None

def etags_match(a, b):
    ca, cb = canonical_etag_value(a), canonical_etag_value(b)
    return ca is not None and ca == cb

def is_bucket_not_found_404(data):
    text = (data or b"")[:2048].decode("utf-8", errors="ignore").lower()
    return ("bucket" in text and "does not exist" in text) or ("bucket not found" in text) or ("no such bucket" in text)

def is_object_not_found_404(data):
    text = (data or b"")[:2048].decode("utf-8", errors="ignore").lower()
    return ("no such object" in text) or ("object not found" in text)

def loopback_override(raw, default_url):
    if not isinstance(raw, str):
        return default_url
    try:
        p = urllib.parse.urlsplit(raw.strip())
        port = p.port
    except Exception:
        return default_url
    if (
        p.scheme == "http"
        and p.hostname in ("127.0.0.1", "localhost")
        and port is not None
        and p.username is None
        and p.password is None
        and p.path in ("", "/")
        and not p.query
        and not p.fragment
    ):
        return f"http://{p.hostname}:{port}"
    return default_url

def raw_request(url, token, project, method="GET", body=None, content_type=None, if_none_match=None, timeout=20, fail_on_network=True):
    headers = {"Authorization": "Bearer " + token, "User-Agent": "gauge/1.0"}
    if project:
        headers["x-goog-user-project"] = project
    if content_type:
        headers["Content-Type"] = content_type
    if if_none_match:
        headers["If-None-Match"] = if_none_match
    req = urllib.request.Request(url, data=body, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return resp.status, resp.read(MAX_HTTP_BYTES), resp.headers.get("ETag")
    except urllib.error.HTTPError as exc:
        return exc.code, exc.read(MAX_HTTP_BYTES), (exc.headers.get("ETag") if exc.headers else None)
    except Exception as exc:
        if fail_on_network:
            emit({"ok": False, "code": "network_error", "error": str(exc)[:200]})
        return 0, b"", None

def fail_http(code, body):
    snippet = (body or b"").decode("utf-8", errors="ignore").strip()[:180]
    emit({"ok": False, "code": "http_error", "status": code, "error": snippet or f"HTTP {code}"})

def list_objects(api_base, bucket, token, project, prefix=None, max_results=None, allow_forbidden=False, best_effort=False, timeout=15):
    items_out = []
    page_token = None
    fields = "items(name)" if max_results else "items(name,etag),nextPageToken"
    for _ in range(10):
        qs = ["fields=" + urllib.parse.quote(fields, safe="")]
        if prefix:
            qs.append("prefix=" + urllib.parse.quote(prefix, safe=""))
        if max_results:
            qs.append("maxResults=" + str(max_results))
        if page_token:
            qs.append("pageToken=" + urllib.parse.quote(page_token, safe=""))
        url = f"{api_base}/storage/v1/b/{bucket}/o?" + "&".join(qs)
        code, data, _ = raw_request(url, token, project, method="GET", timeout=timeout, fail_on_network=not best_effort)
        if code == 404 or (code == 403 and allow_forbidden) or (best_effort and not (200 <= code < 300)):
            return None
        if not (200 <= code < 300):
            fail_http(code, data)
        try:
            parsed = json.loads(data.decode("utf-8", errors="ignore") or "{}")
        except Exception as exc:
            if best_effort:
                return None
            emit({"ok": False, "code": "invalid_response", "error": str(exc)[:160]})
        if isinstance(parsed, dict):
            for it in (parsed.get("items") or []):
                if isinstance(it, dict) and isinstance(it.get("name"), str):
                    items_out.append((it["name"], it.get("etag") if isinstance(it.get("etag"), str) else None))
            page_token = parsed.get("nextPageToken") if not max_results else None
        else:
            page_token = None
        if not page_token:
            break
    return items_out

def find_existing_bucket_across_projects(api_base, rm_base, token, skip_project):
    q = urllib.parse.quote("lifecycleState:ACTIVE", safe="")
    code, data, _ = raw_request(f"{rm_base}/v1/projects?filter={q}", token, project=None, timeout=8, fail_on_network=False)
    if not (200 <= code < 300):
        return None
    try:
        parsed = json.loads(data.decode("utf-8", errors="ignore") or "{}")
    except Exception:
        return None
    seen = set()
    for item in ((parsed.get("projects") if isinstance(parsed, dict) else []) or []):
        if not isinstance(item, dict):
            continue
        pid = str(item.get("projectId") or "").strip()
        state = item.get("lifecycleState")
        if not pid or pid == skip_project or pid in seen or (state is not None and state != "ACTIVE") or not is_valid_project_id(pid):
            continue
        seen.add(pid)
        cand = default_bucket_name(pid)
        if not cand:
            continue
        items = list_objects(api_base, cand, token, pid, prefix="shards/", allow_forbidden=True, best_effort=True, timeout=8)
        if items is not None:
            return pid, cand, items
    return None

def resolve_existing_bucket(api_base, rm_base, token, default_project, default_bucket, preferred_target, skip_bucket=None):
    # Probe defaultBucket first so `gcloud config set project` takes effect on discovery, then preferredTarget (0 /v1/projects calls).
    if default_bucket != skip_bucket:
        probed = list_objects(api_base, default_bucket, token, default_project, prefix="shards/")
        if probed is not None:
            return default_project, default_bucket, probed
    if preferred_target is not None and preferred_target[1] != default_bucket and preferred_target[1] != skip_bucket:
        probed = list_objects(api_base, preferred_target[1], token, preferred_target[0], prefix="shards/", allow_forbidden=True)
        if probed is not None:
            return preferred_target[0], preferred_target[1], probed
    return find_existing_bucket_across_projects(api_base, rm_base, token, default_project)

def create_private_bucket(api_base, bucket, token, project, location):
    url = f"{api_base}/storage/v1/b?project=" + urllib.parse.quote(project, safe="")
    payload = json.dumps({
        "name": bucket,
        "location": location,
        "storageClass": "STANDARD",
        "iamConfiguration": {
            "publicAccessPrevention": "enforced",
            "uniformBucketLevelAccess": {"enabled": True},
        },
        "softDeletePolicy": {"retentionDurationSeconds": "0"},
    }).encode("utf-8")
    code, data, _ = raw_request(url, token, project, method="POST", body=payload, content_type="application/json", timeout=20)
    if code not in (200, 201, 409):
        fail_http(code, data)

def upload_shards(api_base, bucket, token, project, shards_in, skip_canon, allow_bucket_fallback=False, allow_forbidden_fallback=False):
    uploaded = 0
    uploaded_keys = set()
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
        code, data, _ = raw_request(url, token, project, method="POST", body=body, content_type="application/json", timeout=20)
        if (code == 404 and allow_bucket_fallback) or (code == 403 and allow_forbidden_fallback):
            return None, uploaded_keys
        if not (200 <= code < 300):
            fail_http(code, data)
        uploaded += 1
        uploaded_keys.add(canon)
    return uploaded, uploaded_keys

def fetch_remote_shards(api_base, bucket, token, project, targets, known_etags, is_discovery=False, allow_forb_fb=False, bucket_proven_live=False):
    downloaded, direct_keys, updated_etags, unchanged_keys = [], [], {}, []
    missing_keys, seen_keys = set(), set()

    def mark_seen(key, is_canonical, etag=None, unchanged=False):
        seen_keys.add(key)
        if is_canonical:
            direct_keys.append(key)
        if unchanged:
            unchanged_keys.append(key)
        if etag:
            updated_etags[key] = etag

    for key, obj_name, is_canonical, list_etag in targets:
        prev_etag = known_etags.get(key)
        norm_list_etag = normalize_etag(list_etag)
        if norm_list_etag and prev_etag and etags_match(norm_list_etag, prev_etag):
            mark_seen(key, is_canonical, norm_list_etag, unchanged=True)
            continue

        enc_obj = urllib.parse.quote(obj_name, safe="")
        url = f"{api_base}/storage/v1/b/{bucket}/o/{enc_obj}?alt=media"
        inm = prev_etag if not norm_list_etag else None
        code, data, resp_etag = raw_request(url, token, project, method="GET", if_none_match=inm, timeout=15, fail_on_network=False)
        if code == 400 and inm:
            code, data, resp_etag = raw_request(url, token, project, method="GET", timeout=15, fail_on_network=False)
        norm_resp_etag = normalize_etag(resp_etag)

        if code == 304:
            bucket_proven_live = True
            mark_seen(key, is_canonical, norm_resp_etag or prev_etag, unchanged=True)
        elif 200 <= code < 300:
            bucket_proven_live = True
            try:
                raw_shard = json.loads(data.decode("utf-8", errors="ignore") or "{}")
            except Exception:
                raw_shard = None
            if not isinstance(raw_shard, dict):
                mark_seen(key, is_canonical)
                continue
            raw_shard["device_id"] = key
            raw_shard["source_kind"] = "cloud"
            downloaded.append(raw_shard)
            mark_seen(key, is_canonical, norm_resp_etag or norm_list_etag)
        elif code == 404:
            if not is_discovery:
                if is_bucket_not_found_404(data):
                    return None
                if not bucket_proven_live and not is_object_not_found_404(data):
                    b_code, b_data, _ = raw_request(f"{api_base}/storage/v1/b/{bucket}?fields=name", token, project, timeout=15, fail_on_network=False)
                    if 200 <= b_code < 300:
                        bucket_proven_live = True
                    elif b_code == 404:
                        return None
                    elif b_code == 401:
                        fail_http(b_code, b_data)
                    elif b_code == 403:
                        if allow_forb_fb:
                            return None
                        fail_http(b_code, b_data)
                    else:
                        mark_seen(key, is_canonical, prev_etag)
                        continue
            missing_keys.add(key)
        elif code == 401:
            fail_http(code, data)
        elif code == 403 and not is_discovery and not bucket_proven_live:
            if allow_forb_fb:
                return None
            fail_http(code, data)
        else:
            mark_seen(key, is_canonical, prev_etag)

    return downloaded, sorted(set(direct_keys)), updated_etags, sorted(set(unchanged_keys)), missing_keys, seen_keys

try:
    req = json.loads(sys.stdin.read() or "{}")
    if not isinstance(req, dict):
        emit({"ok": False, "code": "invalid_request", "error": "request must be a JSON object"})
except Exception as exc:
    emit({"ok": False, "code": "invalid_request", "error": str(exc)[:160]})

action = str(req.get("action") or "").strip()
location = str(req.get("location") or "US-WEST1").strip() or "US-WEST1"
api_base = loopback_override(req.get("apiBase"), "https://storage.googleapis.com")
rm_base = loopback_override(req.get("resourceManagerBase"), "https://cloudresourcemanager.googleapis.com")

gcloud_bin = find_gcloud()
if not gcloud_bin:
    emit({"ok": False, "code": "no_gcloud", "error": "gcloud CLI not found"})

try:
    tok_proc = subprocess.run([gcloud_bin, "auth", "print-access-token"], capture_output=True, timeout=10, check=False)
except Exception as exc:
    emit({"ok": False, "code": "no_gcloud", "error": f"gcloud failed: {exc}"})

token = (tok_proc.stdout or b"").decode("utf-8", errors="ignore").strip()
if tok_proc.returncode != 0 or not token:
    err_text = (tok_proc.stderr or b"").decode("utf-8", errors="ignore").strip()
    err_line = (err_text.splitlines()[:1] or [f"gcloud exited {tok_proc.returncode}"])[0]
    emit({"ok": False, "code": "no_gcloud", "error": err_line[:160]})

default_project = ""
try:
    proj_proc = subprocess.run([gcloud_bin, "config", "get-value", "project"], capture_output=True, timeout=5, check=False)
    val = (proj_proc.stdout or b"").decode("utf-8", errors="ignore").strip()
    if proj_proc.returncode == 0 and val and val != "(unset)" and is_valid_project_id(val):
        default_project = val
except Exception:
    pass

default_bucket = default_bucket_name(default_project)
if not default_project or not default_bucket:
    emit({"ok": False, "code": "no_gcloud", "error": "gcloud default project is not configured"})

pref_project = str(req.get("preferredProject") or "").strip()
pref_bucket = str(req.get("preferredBucket") or "").strip()
preferred_target = (pref_project, pref_bucket) if (is_valid_project_id(pref_project) and is_valid_bucket_name(pref_bucket)) else None

if action == "sync":
    shards_in = req.get("shards") if isinstance(req.get("shards"), list) else []
    skip_raw = req.get("skipCanonicalKeys") if isinstance(req.get("skipCanonicalKeys"), list) else []
    skip_canon = {canonical_key(k) for k in skip_raw if isinstance(k, str) and k.strip()}
    for sh in shards_in:
        if isinstance(sh, dict):
            skip_canon.add(canonical_key(sh.get("device_id") or sh.get("device_name") or "device"))

    known_keys = sorted({
        canonical_key(k)
        for k in (req.get("knownRemoteKeys") if isinstance(req.get("knownRemoteKeys"), list) else [])
        if isinstance(k, str) and k.strip()
        and canonical_key(k) not in skip_canon
        and is_safe_shard_name(f"shards/{canonical_key(k)}.json")
    })
    known_etags = {}
    for k, v in (req.get("knownETags") if isinstance(req.get("knownETags"), dict) else {}).items():
        if isinstance(k, str) and isinstance(v, str):
            norm = normalize_etag(v)
            if norm:
                known_etags[canonical_key(k)] = norm

    failed_fast_bucket = None
    if bool(req.get("allowSkipListObjects")) and not bool(req.get("forceDiscovery")):
        target_project, target_bucket = preferred_target or (default_project, default_bucket)
        allow_forb_fb = preferred_target is not None and preferred_target[1] != default_bucket
        uploaded, _ = upload_shards(
            api_base, target_bucket, token, target_project, shards_in, set(skip_canon),
            allow_bucket_fallback=True, allow_forbidden_fallback=allow_forb_fb,
        )
        if uploaded is not None:
            targets = [(k, f"shards/{k}.json", True, None) for k in known_keys]
            fetched = fetch_remote_shards(
                api_base, target_bucket, token, target_project, targets, known_etags,
                is_discovery=False, allow_forb_fb=allow_forb_fb, bucket_proven_live=(uploaded > 0),
            )
            if fetched is not None:
                downloaded, direct_keys, updated_etags, unchanged_keys, missing_keys, _ = fetched
                emit({
                    "ok": True, "bucket": target_bucket, "project": target_project,
                    "shards": downloaded, "uploaded": uploaded, "didDiscover": False,
                    "knownRemoteKeys": direct_keys, "remoteETags": updated_etags,
                    "unchangedKeys": unchanged_keys, "missingKeys": sorted(missing_keys),
                })
        failed_fast_bucket = target_bucket

    found = resolve_existing_bucket(api_base, rm_base, token, default_project, default_bucket, preferred_target, skip_bucket=failed_fast_bucket)
    if found is not None:
        project, bucket, all_items = found
    else:
        create_private_bucket(api_base, default_bucket, token, default_project, location)
        project, bucket, all_items = default_project, default_bucket, []

    active_etags = known_etags if (preferred_target is None or preferred_target[1] == bucket) else {}
    uploaded, uploaded_keys = upload_shards(api_base, bucket, token, project, shards_in, skip_canon)

    selected = {}
    present_skipped = set(uploaded_keys)
    for name, item_etag in all_items:
        if not is_safe_shard_name(name):
            continue
        stem = name[len("shards/"):-len(".json")]
        canon = canonical_key(stem)
        if canon in skip_canon:
            present_skipped.add(canon)
            continue
        is_canonical = (stem == canon)
        if canon not in selected or (is_canonical and not selected[canon][2]):
            selected[canon] = (name, item_etag, is_canonical)

    targets = [(c, selected[c][0], selected[c][2], selected[c][1]) for c in sorted(selected.keys())]
    downloaded, direct_keys, updated_etags, unchanged_keys, missing_keys, seen_keys = fetch_remote_shards(
        api_base, bucket, token, project, targets, active_etags, is_discovery=True, bucket_proven_live=True,
    )
    for prev_k in known_keys:
        if prev_k not in skip_canon and prev_k not in seen_keys:
            missing_keys.add(prev_k)

    emit({
        "ok": True, "bucket": bucket, "project": project,
        "shards": downloaded, "uploaded": uploaded, "didDiscover": True,
        "knownRemoteKeys": direct_keys, "remoteETags": updated_etags,
        "unchangedKeys": unchanged_keys, "missingKeys": sorted(missing_keys),
        "presentSkippedKeys": sorted(present_skipped),
    })

elif action == "cleanup":
    raw_keys = req.get("canonicalKeys") if isinstance(req.get("canonicalKeys"), list) else []
    target_keys = {canonical_key(k) for k in raw_keys if isinstance(k, str) and k.strip()}

    found = resolve_existing_bucket(api_base, rm_base, token, default_project, default_bucket, preferred_target)
    if found is None:
        emit({"ok": True, "bucket": default_bucket, "project": default_project, "deletedObjects": 0, "deletedBucket": False})
    project, bucket, all_items = found

    deleted_objects = 0
    for name, _ in all_items:
        if not is_safe_shard_name(name):
            continue
        stem = name[len("shards/"):-len(".json")]
        if canonical_key(stem) not in target_keys:
            continue
        url = f"{api_base}/storage/v1/b/{bucket}/o/" + urllib.parse.quote(name, safe="")
        code, data, _ = raw_request(url, token, project, method="DELETE", timeout=15)
        if code in (200, 204):
            deleted_objects += 1
        elif code != 404:
            fail_http(code, data)

    remaining = list_objects(api_base, bucket, token, project, prefix=None, max_results=5)
    deleted_bucket = False
    if remaining is not None and len(remaining) == 0:
        code, data, _ = raw_request(f"{api_base}/storage/v1/b/{bucket}", token, project, method="DELETE", timeout=15)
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

    // MARK: - Bucket, Project, Object & ETag Validation Helpers

    public static func isValidBucketName(_ raw: String) -> Bool {
        let b = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard b.count >= 3, b.count <= 63 else { return false }
        let bytes = Array(b.utf8)
        let isLowAlphaNum: (UInt8) -> Bool = { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x7A) }
        guard isLowAlphaNum(bytes.first!), isLowAlphaNum(bytes.last!) else { return false }
        return bytes.allSatisfy { isLowAlphaNum($0) || $0 == 0x2D || $0 == 0x5F || $0 == 0x2E } && !b.contains("..")
    }

    static func isValidProjectID(_ raw: String) -> Bool {
        let p = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !p.isEmpty, p.utf8.count <= 100 else { return false }
        return p.utf8.allSatisfy { c in
            (c >= 0x30 && c <= 0x39) || (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A)
                || c == 0x2D || c == 0x5F || c == 0x2E || c == 0x3A
        }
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

    /// Extracts validated RFC 9110 `etagc` opaque value (stripping optional `W/` and outer quotes),
    /// rejecting empty values, interior quotes, whitespace, or control chars.
    static func canonicalETagValue(_ raw: String?) -> String? {
        guard var s = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        if s.hasPrefix("W/") || s.hasPrefix("w/") { s = String(s.dropFirst(2)) }
        if s.hasPrefix("\""), s.hasSuffix("\""), s.count >= 2 { s = String(s.dropFirst().dropLast()) }
        guard !s.isEmpty, s.utf8.allSatisfy({ $0 > 0x20 && $0 != 0x22 && $0 != 0x7F }) else { return nil }
        return s
    }

    /// Normalizes a raw HTTP `ETag` header or unquoted GCS `items[].etag` into a strong RFC 9110
    /// entity-tag (`"<opaque>"`) suitable for GCS `If-None-Match` preconditions.
    static func normalizeETagForHeader(_ raw: String?) -> String? {
        canonicalETagValue(raw).map { "\"\($0)\"" }
    }

    static func etagsMatch(_ lhs: String?, _ rhs: String?) -> Bool {
        guard let a = canonicalETagValue(lhs), let b = canonicalETagValue(rhs) else { return false }
        return a == b
    }

    static func isBucketNotFound404(_ data: Data) -> Bool {
        let text = String(decoding: data.prefix(2048), as: UTF8.self).lowercased()
        return (text.contains("bucket") && text.contains("does not exist"))
            || text.contains("bucket not found")
            || text.contains("no such bucket")
    }

    static func isObjectNotFound404(_ data: Data) -> Bool {
        let text = String(decoding: data.prefix(2048), as: UTF8.self).lowercased()
        return text.contains("no such object") || text.contains("object not found")
    }

    private static func validTarget(_ target: (project: String, bucket: String)?) -> (project: String, bucket: String)? {
        guard let target else { return nil }
        let project = target.project.trimmingCharacters(in: .whitespacesAndNewlines)
        let bucket = target.bucket.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isValidProjectID(project), isValidBucketName(bucket) else { return nil }
        return (project, bucket)
    }

    private static func normalizedKnownKeys(_ rawKeys: [String], excluding skipCanon: Set<String>) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for raw in rawKeys {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let canon = AgyUsageShard.canonicalHostKey(for: trimmed)
            guard !skipCanon.contains(canon),
                  isSafeShardObjectName("shards/\(canon).json"),
                  seen.insert(canon).inserted else { continue }
            out.append(canon)
        }
        return out.sorted()
    }

    private static func normalizedETagMap(_ rawMap: [String: String], excluding skipCanon: Set<String> = []) -> [String: String] {
        var out: [String: String] = [:]
        for (rawKey, rawVal) in rawMap {
            let canon = AgyUsageShard.canonicalHostKey(for: rawKey)
            guard !skipCanon.contains(canon), let norm = normalizeETagForHeader(rawVal) else { continue }
            out[canon] = norm
        }
        return out
    }

    // MARK: - Auth & Session Resolution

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
        return candidates.first { fm.isExecutableFile(atPath: $0) }
    }

    static func fetchLocalGcloud() async throws -> (token: String, project: String) {
        guard let bin = findLocalGcloudBinary() else {
            throw ProviderError.notConfigured("local gcloud CLI not found")
        }
        let (tokOut, _, tokCode) = try await AgySSHScanner.runProcess(
            executable: bin, arguments: ["auth", "print-access-token"], stdinData: Data(), timeout: 8, maxBytes: 64 * 1024
        )
        let token = String(decoding: tokOut, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard tokCode == 0, !token.isEmpty else {
            throw ProviderError.notConfigured("local gcloud is not signed in")
        }
        let (projOut, _, projCode) = try await AgySSHScanner.runProcess(
            executable: bin, arguments: ["config", "get-value", "project"], stdinData: Data(), timeout: 5, maxBytes: 16 * 1024
        )
        let project = String(decoding: projOut, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard projCode == 0, !project.isEmpty, project != "(unset)" else {
            throw ProviderError.notConfigured("local gcloud default project is not configured")
        }
        return (token, project)
    }

    private func resolveLocalGcloud() async throws -> (token: String, project: String, bucket: String)? {
        do {
            let (token, rawProject) = if let localGcloud { try await localGcloud() } else { try await Self.fetchLocalGcloud() }
            let project = rawProject.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !token.isEmpty, Self.isValidProjectID(project), let bucket = Self.defaultBucketName(project: project) else { return nil }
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

        let sources: [(AuthSource, [String], String)] =
            (1...AntigravityConstants.maxAccounts).map { (.antigravity(slot: $0), AntigravityConstants.scopes, "Google sign-in") }
            + [(.gcp, ["https://www.googleapis.com/auth/cloud-platform"], "GCP ADC")]

        var lastAuthError: Error?
        for (source, scopes, label) in sources {
            do {
                let auth = try await deps.googleAuth(scopes: scopes, source: source)
                if !auth.token.isEmpty { return (auth.token, label) }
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

        if let err = lastAuthError {
            if let prov = err as? ProviderError, prov.isExpiredAuth { await deps.flushTokens() }
            throw err
        }
        return nil
    }

    private func session(for base: URL) async -> URLSession {
        if Self.loopbackURLString(base) != nil { return deps.localDirectSession() }
        return await deps.session()
    }

    static func loopbackURLString(_ base: URL) -> String? {
        guard base.scheme?.lowercased() == "http",
              let host = base.host?.lowercased(), host == "127.0.0.1" || host == "localhost",
              let port = base.port,
              base.user == nil, base.password == nil,
              base.path.isEmpty || base.path == "/",
              base.query == nil, base.fragment == nil else { return nil }
        return "http://\(host):\(port)"
    }

    // MARK: - Zero-Config 3-Tier Sync & Cleanup (Local gcloud -> LAN SSH gcloud -> Built-in Google OAuth/ADC)

    /// Syncs normalized `shards/<canonicalHostKey>.json` objects across a 3-tier zero-config chain:
    /// 1) Local `gcloud` CLI, 2) LAN SSH `gcloud` relay, 3) Gauge built-in Google OAuth / `.gcp` ADC.
    /// Skips Class A `ListObjects` when `hints.allowSkipListObjects && !hints.forceDiscovery` and a target
    /// bucket is known, falling back seamlessly to discovery/create on bucket-not-found `404`.
    public func sync(
        localShards: [AgyUsageShard],
        skipCanonicalKeys: Set<String> = [],
        relayHosts: [String] = [],
        preferredTarget: (project: String, bucket: String)? = nil,
        hints: AgyCloudSyncHints = AgyCloudSyncHints()
    ) async throws -> AgyCloudSyncOutcome {
        let allSkip = skipCanonicalKeys.union(localShards.map { AgyUsageShard.canonicalHostKey(for: $0.deviceId) })
        let validPref = Self.validTarget(preferredTarget)
        let validRelays = AgySSHScanner.dedupeValidHosts(relayHosts)
        var fallbackError: Error?

        // Tier 1: Local gcloud CLI
        if let local = try await resolveLocalGcloud() {
            do {
                return .synced(try await directSync(
                    token: local.token,
                    relayLabel: "local gcloud",
                    mode: .localGcloud(defaultProject: local.project, defaultBucket: local.bucket),
                    localShards: localShards,
                    skipCanonicalKeys: allSkip,
                    preferredTarget: validPref,
                    hints: hints
                ))
            } catch is CancellationError {
                throw CancellationError()
            } catch let directErr {
                if Self.shouldFallbackToRelay(directErr) { fallbackError = directErr } else { throw directErr }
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
                preferredProject: validPref?.project,
                preferredBucket: validPref?.bucket,
                knownRemoteKeys: Self.normalizedKnownKeys(hints.knownRemoteKeys, excluding: allSkip),
                knownETags: Self.normalizedETagMap(hints.knownETags, excluding: allSkip),
                forceDiscovery: hints.forceDiscovery,
                allowSkipListObjects: hints.allowSkipListObjects,
                apiBase: Self.loopbackURLString(apiBase),
                resourceManagerBase: Self.loopbackURLString(resourceManagerBase)
            )
            do {
                if let (reply, host) = try await executeSSHRelay(request: payload, relayHosts: validRelays) {
                    var remoteShards: [AgyUsageShard] = []
                    for var remote in (reply.shards ?? []) {
                        let canon = AgyUsageShard.canonicalHostKey(for: remote.deviceId)
                        if allSkip.contains(canon) { continue }
                        remote.deviceId = canon
                        remote.sourceKind = .cloud
                        remoteShards.append(remote)
                    }
                    let knownKeys = Self.normalizedKnownKeys(reply.knownRemoteKeys ?? remoteShards.map(\.deviceId), excluding: allSkip)
                    return .synced(AgyCloudSyncResult(
                        shards: remoteShards,
                        bucket: reply.bucket ?? "",
                        project: reply.project ?? "",
                        relay: host,
                        uploaded: reply.uploaded ?? localShards.count,
                        didDiscover: reply.didDiscover ?? true,
                        knownRemoteKeys: knownKeys,
                        remoteETags: Self.normalizedETagMap(reply.remoteETags ?? [:], excluding: allSkip),
                        unchangedKeys: Set((reply.unchangedKeys ?? []).map { AgyUsageShard.canonicalHostKey(for: $0) }).subtracting(allSkip),
                        missingKeys: Set((reply.missingKeys ?? []).map { AgyUsageShard.canonicalHostKey(for: $0) }).subtracting(allSkip),
                        presentSkippedKeys: reply.presentSkippedKeys.map { Set($0.map { AgyUsageShard.canonicalHostKey(for: $0) }) }
                    ))
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                fallbackError = error
            }
        }

        // Tier 3: Built-in Google OAuth (slot 1...3) + local GCP ADC
        if let oauth = try await resolveOAuth() {
            return .synced(try await directSync(
                token: oauth.token,
                relayLabel: oauth.label,
                mode: .oauth,
                localShards: localShards,
                skipCanonicalKeys: allSkip,
                preferredTarget: validPref,
                hints: hints
            ))
        }

        if let err = fallbackError { throw err }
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
        let validPref = Self.validTarget(preferredTarget)

        // Tier 1: Local gcloud CLI
        if let local = try? await resolveLocalGcloud(),
           let res = try? await directCleanup(
               token: local.token,
               mode: .localGcloud(defaultProject: local.project, defaultBucket: local.bucket),
               canonicalKeys: cleanKeys,
               preferredTarget: validPref
           ) {
            return Self.formatCleanupResult(remoteReached: true, deletedObjects: res.deletedObjects, deletedBucket: res.deletedBucket, bucket: res.bucket, relay: "local gcloud")
        }

        // Tier 2: LAN SSH gcloud relay
        let validRelays = AgySSHScanner.dedupeValidHosts(relayHosts)
        var relayFailed = false
        if !validRelays.isEmpty {
            let payload = RelayRequest(
                action: "cleanup", location: nil, shards: nil, skipCanonicalKeys: nil,
                canonicalKeys: Array(cleanKeys).sorted(),
                preferredProject: validPref?.project, preferredBucket: validPref?.bucket,
                knownRemoteKeys: nil, knownETags: nil, forceDiscovery: nil, allowSkipListObjects: nil,
                apiBase: Self.loopbackURLString(apiBase), resourceManagerBase: Self.loopbackURLString(resourceManagerBase)
            )
            do {
                if let (reply, host) = try await executeSSHRelay(request: payload, relayHosts: validRelays) {
                    return Self.formatCleanupResult(
                        remoteReached: true,
                        deletedObjects: reply.deletedObjects ?? 0,
                        deletedBucket: reply.deletedBucket ?? false,
                        bucket: reply.bucket ?? "",
                        relay: host
                    )
                }
            } catch {
                relayFailed = true
            }
        }

        // Tier 3: Built-in Google OAuth / GCP ADC (scan only, never creates bucket)
        if let oauth = try? await resolveOAuth() {
            if let res = try? await directCleanup(token: oauth.token, mode: .oauth, canonicalKeys: cleanKeys, preferredTarget: validPref) {
                return Self.formatCleanupResult(remoteReached: true, deletedObjects: res.deletedObjects, deletedBucket: res.deletedBucket, bucket: res.bucket, relay: oauth.label)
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
        remoteReached: Bool, deletedObjects: Int, deletedBucket: Bool, bucket: String, relay: String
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
            remoteReached: remoteReached, deletedObjects: deletedObjects, deletedBucket: deletedBucket,
            bucket: bucket, relay: relay, message: message
        )
    }

    // MARK: - Unified Direct GCS & Resource Manager Operations (Tier 1 & Tier 3)

    private enum DirectAuthMode {
        case localGcloud(defaultProject: String, defaultBucket: String)
        case oauth

        var flushOnAuthError: Bool {
            if case .oauth = self { return true }
            return false
        }

        var defaultTarget: (project: String, bucket: String)? {
            if case .localGcloud(let project, let bucket) = self { return (project, bucket) }
            return nil
        }
    }

    private struct GCSObjectMeta: Sendable {
        let name: String
        let etag: String?
    }

    private struct RemoteFetchTarget {
        let key: String
        let objectName: String
        let isCanonical: Bool
        let listETag: String?
    }

    private struct RemoteFetchBatch {
        let shards: [AgyUsageShard]
        let directKeys: [String]
        let updatedETags: [String: String]
        let unchangedKeys: Set<String>
        let missingKeys: Set<String>
        let seenKeys: Set<String>
    }

    private enum BucketListProbe {
        case found([GCSObjectMeta])
        case notFound
        case forbidden(String)
        case unauthorized(String)
    }

    private enum ShardDownloadOutcome {
        case downloaded(AgyUsageShard, etag: String?)
        case notModified(etag: String?)
        case objectNotFound
        case bucketNotFound
        case ambiguousNotFound
        case unauthorized(String)
        case forbidden(String)
        case transientError
    }

    private enum UploadBatchOutcome {
        case uploaded(Int, Set<String>)
        case bucketNotFound
        case forbidden(String)
    }

    private struct ExistingBucketLookup {
        let found: (project: String, bucket: String, items: [GCSObjectMeta])?
        let projects: [String]
        let missingCandidates: [(project: String, bucket: String)]
        let forbiddenError: String?
    }

    private func directSync(
        token: String,
        relayLabel: String,
        mode: DirectAuthMode,
        localShards: [AgyUsageShard],
        skipCanonicalKeys: Set<String>,
        preferredTarget: (project: String, bucket: String)?,
        hints: AgyCloudSyncHints
    ) async throws -> AgyCloudSyncResult {
        let gcsSession = await session(for: apiBase)
        let knownKeys = Self.normalizedKnownKeys(hints.knownRemoteKeys, excluding: skipCanonicalKeys)
        let knownETags = Self.normalizedETagMap(hints.knownETags, excluding: skipCanonicalKeys)

        // Direct-GET Class B fast path (skips ListObjects when discovery is fresh, including 0-other-devices)
        var failedFastBucket: String?
        if hints.allowSkipListObjects,
           !hints.forceDiscovery,
           let fastTarget = preferredTarget ?? mode.defaultTarget {
            let allowForbFallback: Bool = switch mode {
            case .oauth: true
            case .localGcloud(_, let defaultBucket): preferredTarget != nil && fastTarget.bucket != defaultBucket
            }
            var skipCanon = skipCanonicalKeys
            if case .uploaded(let uploaded, _) = try await uploadLocalShards(
                localShards, skipCanon: &skipCanon, bucket: fastTarget.bucket, project: fastTarget.project,
                token: token, session: gcsSession, flushOnAuthError: mode.flushOnAuthError,
                allowBucketFallback: true, allowForbiddenFallback: allowForbFallback
            ) {
                let targets = knownKeys.filter { !skipCanon.contains($0) }.map {
                    RemoteFetchTarget(key: $0, objectName: "shards/\($0).json", isCanonical: true, listETag: nil)
                }
                if let batch = try await fetchRemoteShards(
                    targets: targets, bucket: fastTarget.bucket, project: fastTarget.project,
                    token: token, session: gcsSession, knownETags: knownETags,
                    flushOnAuthError: mode.flushOnAuthError, isDiscovery: false,
                    allowForbiddenFallback: allowForbFallback, initialBucketProvenLive: uploaded > 0
                ) {
                    return AgyCloudSyncResult(
                        shards: batch.shards, bucket: fastTarget.bucket, project: fastTarget.project,
                        relay: relayLabel, uploaded: uploaded, didDiscover: false,
                        knownRemoteKeys: batch.directKeys, remoteETags: batch.updatedETags,
                        unchangedKeys: batch.unchangedKeys, missingKeys: batch.missingKeys,
                        presentSkippedKeys: nil
                    )
                }
            }
            failedFastBucket = fastTarget.bucket
        }

        // Full discovery path (ListObjects with items(name,etag))
        let resolved = try await resolveBucketForSync(
            token: token, mode: mode, session: gcsSession,
            preferredTarget: preferredTarget, skipBucketProbe: failedFastBucket
        )
        var skipCanon = skipCanonicalKeys
        let uploaded: Int
        let uploadedKeys: Set<String>
        switch try await uploadLocalShards(
            localShards, skipCanon: &skipCanon, bucket: resolved.bucket, project: resolved.project,
            token: token, session: gcsSession, flushOnAuthError: mode.flushOnAuthError,
            allowBucketFallback: false, allowForbiddenFallback: false
        ) {
        case .uploaded(let count, let keys): (uploaded, uploadedKeys) = (count, keys)
        case .bucketNotFound: throw ProviderError.httpStatus(404, "GCS bucket not found (upload shard)")
        case .forbidden(let msg): throw ProviderError.expiredAuth(msg)
        }

        // Deduplicate per canonical key, preferring canonical `shards/<canon>.json` over legacy `shards/ssh-*.json`.
        var selected: [String: RemoteFetchTarget] = [:]
        var presentSkipped = uploadedKeys
        for item in resolved.items where Self.isSafeShardObjectName(item.name) {
            let stem = String(item.name.dropFirst("shards/".count).dropLast(".json".count))
            let canon = AgyUsageShard.canonicalHostKey(for: stem)
            if skipCanon.contains(canon) {
                presentSkipped.insert(canon)
                continue
            }
            let isCanonical = (stem == canon)
            if let existing = selected[canon], existing.isCanonical || !isCanonical { continue }
            selected[canon] = RemoteFetchTarget(key: canon, objectName: item.name, isCanonical: isCanonical, listETag: item.etag)
        }

        let activeETags = (preferredTarget == nil || preferredTarget?.bucket == resolved.bucket) ? knownETags : [:]
        let targets = selected.keys.sorted().compactMap { selected[$0] }
        guard let batch = try await fetchRemoteShards(
            targets: targets, bucket: resolved.bucket, project: resolved.project,
            token: token, session: gcsSession, knownETags: activeETags,
            flushOnAuthError: mode.flushOnAuthError, isDiscovery: true,
            allowForbiddenFallback: false, initialBucketProvenLive: true
        ) else {
            throw ProviderError.invalidResponse("unexpected discovery fallback")
        }

        var missingKeys = batch.missingKeys
        for prevKey in knownKeys where !skipCanon.contains(prevKey) && !batch.seenKeys.contains(prevKey) {
            missingKeys.insert(prevKey)
        }
        return AgyCloudSyncResult(
            shards: batch.shards, bucket: resolved.bucket, project: resolved.project,
            relay: relayLabel, uploaded: uploaded, didDiscover: true,
            knownRemoteKeys: batch.directKeys, remoteETags: batch.updatedETags,
            unchangedKeys: batch.unchangedKeys, missingKeys: missingKeys,
            presentSkippedKeys: presentSkipped
        )
    }

    /// Returns `nil` only in fast-path mode (`!isDiscovery`) when bucket-not-found or fallback-403 requires discovery.
    private func fetchRemoteShards(
        targets: [RemoteFetchTarget],
        bucket: String,
        project: String,
        token: String,
        session: URLSession,
        knownETags: [String: String],
        flushOnAuthError: Bool,
        isDiscovery: Bool,
        allowForbiddenFallback: Bool,
        initialBucketProvenLive: Bool
    ) async throws -> RemoteFetchBatch? {
        var remoteShards: [AgyUsageShard] = []
        var directKeys: [String] = []
        var updatedETags: [String: String] = [:]
        var unchangedKeys = Set<String>()
        var missingKeys = Set<String>()
        var seenKeys = Set<String>()
        var bucketProvenLive = initialBucketProvenLive

        func markSeen(_ target: RemoteFetchTarget, etag: String? = nil, unchanged: Bool = false) {
            seenKeys.insert(target.key)
            if target.isCanonical { directKeys.append(target.key) }
            if unchanged { unchangedKeys.insert(target.key) }
            if let etag { updatedETags[target.key] = etag }
        }

        for target in targets {
            try Task.checkCancellation()
            let prevETag = knownETags[target.key]
            let listETag = Self.normalizeETagForHeader(target.listETag)

            // Skip GET completely when ListObjects `items[].etag` already matches our cached ETag.
            if let listETag, let prevETag, Self.etagsMatch(listETag, prevETag) {
                markSeen(target, etag: listETag, unchanged: true)
                continue
            }

            switch try await downloadShard(
                objectName: target.objectName, bucket: bucket, project: project,
                token: token, ifNoneMatch: listETag == nil ? prevETag : nil, session: session
            ) {
            case .notModified(let respETag):
                bucketProvenLive = true
                markSeen(target, etag: respETag ?? prevETag, unchanged: true)

            case .downloaded(var remote, let respETag):
                bucketProvenLive = true
                remote.deviceId = target.key
                remote.sourceKind = .cloud
                remoteShards.append(remote)
                markSeen(target, etag: respETag ?? listETag)

            case .objectNotFound:
                missingKeys.insert(target.key)

            case .bucketNotFound:
                if !isDiscovery { return nil }
                missingKeys.insert(target.key)

            case .ambiguousNotFound:
                if !isDiscovery, !bucketProvenLive {
                    guard let probe = try await probeBucketExists(bucket: bucket, project: project, token: token, session: session) else {
                        markSeen(target, etag: prevETag)
                        continue
                    }
                    switch probe.status {
                    case 200..<300:
                        bucketProvenLive = true
                    case 404:
                        return nil
                    case 401:
                        if flushOnAuthError { await deps.flushTokens() }
                        throw ProviderError.expiredAuth("GCS get bucket HTTP 401: \(HTTPClientHelper.snippet(probe.data, limit: 180))")
                    case 403:
                        if allowForbiddenFallback { return nil }
                        if flushOnAuthError { await deps.flushTokens() }
                        throw ProviderError.expiredAuth("GCS get bucket HTTP 403: \(HTTPClientHelper.snippet(probe.data, limit: 180))")
                    default:
                        markSeen(target, etag: prevETag)
                        continue
                    }
                }
                missingKeys.insert(target.key)

            case .unauthorized(let msg):
                if flushOnAuthError { await deps.flushTokens() }
                throw ProviderError.expiredAuth(msg)

            case .forbidden(let msg):
                if !isDiscovery, !bucketProvenLive {
                    if allowForbiddenFallback { return nil }
                    if flushOnAuthError { await deps.flushTokens() }
                    throw ProviderError.expiredAuth(msg)
                }
                markSeen(target, etag: prevETag)

            case .transientError:
                markSeen(target, etag: prevETag)
            }
        }

        return RemoteFetchBatch(
            shards: remoteShards,
            directKeys: Array(Set(directKeys)).sorted(),
            updatedETags: updatedETags,
            unchangedKeys: unchangedKeys,
            missingKeys: missingKeys,
            seenKeys: seenKeys
        )
    }

    private func resolveExistingBucket(
        token: String,
        mode: DirectAuthMode,
        session: URLSession,
        preferredTarget: (project: String, bucket: String)?,
        skipBucketProbe: String? = nil,
        requireProjectsForOAuth: Bool
    ) async throws -> ExistingBucketLookup {
        func probeCandidate(_ target: (project: String, bucket: String), allowForbidden: Bool) async throws -> ExistingBucketLookup? {
            guard target.bucket != skipBucketProbe else { return nil }
            switch try await probeBucketObjects(bucket: target.bucket, project: target.project, token: token, session: session, prefix: "shards/") {
            case .found(let items):
                return ExistingBucketLookup(found: (target.project, target.bucket, items), projects: [], missingCandidates: [], forbiddenError: nil)
            case .notFound:
                return nil
            case .forbidden(let msg):
                if allowForbidden { return nil }
                throw ProviderError.expiredAuth(msg)
            case .unauthorized(let msg):
                if mode.flushOnAuthError { await deps.flushTokens() }
                throw ProviderError.expiredAuth(msg)
            }
        }

        switch mode {
        case .localGcloud(let defaultProject, let defaultBucket):
            // Probe defaultBucket first so `gcloud config set project` takes effect on discovery,
            // then preferredTarget on 404 (0 /v1/projects calls for cross-project reuse).
            if let hit = try await probeCandidate((defaultProject, defaultBucket), allowForbidden: false) { return hit }
            if let pref = preferredTarget, pref.bucket != defaultBucket,
               let hit = try await probeCandidate(pref, allowForbidden: true) { return hit }
            if let projects = try? await listActiveProjects(token: token, flushOnAuthError: false),
               let scan = try? await findExistingBucketAcrossProjects(token: token, projects: projects, excluding: defaultProject, session: session, flushOnUnauthorized: false),
               let reused = scan.found {
                return ExistingBucketLookup(found: reused, projects: projects, missingCandidates: scan.missingCandidates, forbiddenError: scan.forbiddenError)
            }
            return ExistingBucketLookup(found: nil, projects: [], missingCandidates: [], forbiddenError: nil)

        case .oauth:
            if let pref = preferredTarget, let hit = try await probeCandidate(pref, allowForbidden: true) { return hit }
            let projects = try await listActiveProjects(token: token, flushOnAuthError: true)
            if requireProjectsForOAuth, projects.isEmpty {
                throw ProviderError.notConfigured("No active Google Cloud project found for this account")
            }
            let scan = try await findExistingBucketAcrossProjects(token: token, projects: projects, session: session, flushOnUnauthorized: true)
            return ExistingBucketLookup(found: scan.found, projects: projects, missingCandidates: scan.missingCandidates, forbiddenError: scan.forbiddenError)
        }
    }

    private func resolveBucketForSync(
        token: String,
        mode: DirectAuthMode,
        session: URLSession,
        preferredTarget: (project: String, bucket: String)?,
        skipBucketProbe: String?
    ) async throws -> (project: String, bucket: String, items: [GCSObjectMeta]) {
        let lookup = try await resolveExistingBucket(
            token: token, mode: mode, session: session,
            preferredTarget: preferredTarget, skipBucketProbe: skipBucketProbe,
            requireProjectsForOAuth: true
        )
        if let found = lookup.found { return found }

        switch mode {
        case .localGcloud(let defaultProject, let defaultBucket):
            if let forbiddenMsg = try await createPrivateBucket(
                bucket: defaultBucket, project: defaultProject, location: Self.defaultLocation,
                token: token, session: session, flushOnUnauthorized: false
            ) {
                throw ProviderError.expiredAuth(forbiddenMsg)
            }
            return (defaultProject, defaultBucket, [])

        case .oauth:
            var candidates = lookup.missingCandidates
            let missingSet = Set(candidates.map(\.project))
            for project in lookup.projects where !missingSet.contains(project) {
                if let bucket = Self.defaultBucketName(project: project) { candidates.append((project, bucket)) }
            }
            var firstForbidden: String?
            var lastErr: Error?
            for cand in candidates {
                try Task.checkCancellation()
                do {
                    if let forbiddenMsg = try await createPrivateBucket(
                        bucket: cand.bucket, project: cand.project, location: Self.defaultLocation,
                        token: token, session: session, flushOnUnauthorized: true
                    ) {
                        if firstForbidden == nil { firstForbidden = forbiddenMsg }
                    } else {
                        return (cand.project, cand.bucket, [])
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch let err as ProviderError where err.isExpiredAuth {
                    throw err
                } catch {
                    if lastErr == nil { lastErr = error }
                }
            }
            if let lastErr { throw lastErr }
            throw ProviderError.httpStatus(403, firstForbidden ?? lookup.forbiddenError ?? "No GCP project with Cloud Storage access")
        }
    }

    private func uploadLocalShards(
        _ localShards: [AgyUsageShard],
        skipCanon: inout Set<String>,
        bucket: String,
        project: String,
        token: String,
        session: URLSession,
        flushOnAuthError: Bool,
        allowBucketFallback: Bool,
        allowForbiddenFallback: Bool
    ) async throws -> UploadBatchOutcome {
        var uploaded = 0
        var uploadedKeys = Set<String>()
        for shard in localShards {
            try Task.checkCancellation()
            let canon = AgyUsageShard.canonicalHostKey(for: shard.deviceId)
            skipCanon.insert(canon)
            var normalized = shard
            normalized.deviceId = canon

            let url = try buildURL(
                base: apiBase,
                path: "upload/storage/v1/b/\(bucket)/o",
                query: [URLQueryItem(name: "uploadType", value: "media"), URLQueryItem(name: "name", value: "shards/\(canon).json")]
            )
            let (data, http) = try await sendGCSRequest(
                method: "POST", url: url, token: token, project: project,
                body: try JSONCoding.encode(normalized), contentType: "application/json", timeout: 20, session: session
            )
            if http.statusCode == 404 && allowBucketFallback { return .bucketNotFound }
            if http.statusCode == 403 && allowForbiddenFallback {
                return .forbidden("GCS upload shard HTTP 403: \(HTTPClientHelper.snippet(data, limit: 180))")
            }
            if (http.statusCode == 401 || http.statusCode == 403) && flushOnAuthError { await deps.flushTokens() }
            try Self.validateStatus(http.statusCode, data: data, context: "upload shard")
            uploaded += 1
            uploadedKeys.insert(canon)
        }
        return .uploaded(uploaded, uploadedKeys)
    }

    private func directCleanup(
        token: String,
        mode: DirectAuthMode,
        canonicalKeys: Set<String>,
        preferredTarget: (project: String, bucket: String)?
    ) async throws -> (deletedObjects: Int, deletedBucket: Bool, bucket: String) {
        let gcsSession = await session(for: apiBase)
        let lookup = try await resolveExistingBucket(
            token: token, mode: mode, session: gcsSession,
            preferredTarget: preferredTarget, requireProjectsForOAuth: false
        )
        guard let target = lookup.found else {
            return (0, false, mode.defaultTarget?.bucket ?? "")
        }

        var deletedObjects = 0
        for item in target.items where Self.isSafeShardObjectName(item.name) {
            let stem = String(item.name.dropFirst("shards/".count).dropLast(".json".count))
            guard canonicalKeys.contains(AgyUsageShard.canonicalHostKey(for: stem)) else { continue }
            if let url = try? objectURL(bucket: target.bucket, objectName: item.name),
               try await deleteResource(url: url, project: target.project, token: token, session: gcsSession, ignoreConflict: false, context: "delete shard") {
                deletedObjects += 1
            }
        }
        let remainingProbe = try await probeBucketObjects(bucket: target.bucket, project: target.project, token: token, session: gcsSession, prefix: nil, maxResults: 5)
        var deletedBucket = false
        if case .found(let remaining) = remainingProbe, remaining.isEmpty {
            let bucketURL = apiBase.appendingPathComponent("storage/v1/b/\(target.bucket)")
            deletedBucket = try await deleteResource(url: bucketURL, project: target.project, token: token, session: gcsSession, ignoreConflict: true, context: "delete bucket")
        }
        return (deletedObjects, deletedBucket, target.bucket)
    }

    // MARK: - Low-Level GCS & Resource Manager HTTP Primitives

    private func buildURL(base: URL, path: String, query: [URLQueryItem]) throws -> URL {
        var comps = URLComponents(url: base.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty { comps.queryItems = query }
        guard let url = comps.url else { throw ProviderError.invalidResponse("invalid GCS/GCP URL for \(path)") }
        return url
    }

    private func listActiveProjects(token: String, flushOnAuthError: Bool) async throws -> [String] {
        struct ProjectsReply: Decodable {
            struct Project: Decodable { let projectId: String?; let lifecycleState: String? }
            let projects: [Project]?
            let nextPageToken: String?
        }

        let rmSession = await session(for: resourceManagerBase)
        var result: [String] = []
        var seen = Set<String>()
        var pageToken: String? = nil
        var pages = 0

        repeat {
            var query = [URLQueryItem(name: "filter", value: "lifecycleState:ACTIVE")]
            if let pageToken { query.append(URLQueryItem(name: "pageToken", value: pageToken)) }
            let url = try buildURL(base: resourceManagerBase, path: "v1/projects", query: query)

            // Intentionally omit x-goog-user-project header on Resource Manager project listing.
            let (data, http) = try await sendGCSRequest(method: "GET", url: url, token: token, project: "", timeout: 12, session: rmSession)
            if http.statusCode == 401 || http.statusCode == 403 {
                if flushOnAuthError { await deps.flushTokens() }
                throw ProviderError.expiredAuth("GCP projects HTTP \(http.statusCode): \(HTTPClientHelper.snippet(data, limit: 180))")
            }
            try Self.validateStatus(http.statusCode, data: data, context: "list projects")
            let reply = try JSONCoding.decode(ProjectsReply.self, from: data)
            for item in (reply.projects ?? []) {
                guard let pid = item.projectId?.trimmingCharacters(in: .whitespacesAndNewlines),
                      Self.isValidProjectID(pid) else { continue }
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
    ) async throws -> (found: (project: String, bucket: String, items: [GCSObjectMeta])?, missingCandidates: [(project: String, bucket: String)], forbiddenError: String?) {
        var missingCandidates: [(project: String, bucket: String)] = []
        var firstForbidden: String?

        for project in projects where project != excluding {
            try Task.checkCancellation()
            guard let bucket = Self.defaultBucketName(project: project) else { continue }
            switch try await probeBucketObjects(bucket: bucket, project: project, token: token, session: session, prefix: "shards/") {
            case .found(let items):
                return ((project, bucket, items), missingCandidates, firstForbidden)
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
        ifNoneMatch: String? = nil,
        timeout: TimeInterval = 15,
        session: URLSession
    ) async throws -> (Data, HTTPURLResponse) {
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = timeout
        req.httpBody = body
        if let contentType { req.setValue(contentType, forHTTPHeaderField: "Content-Type") }
        if let ifNoneMatch = Self.normalizeETagForHeader(ifNoneMatch) {
            req.setValue(ifNoneMatch, forHTTPHeaderField: "If-None-Match")
        }
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if !project.isEmpty { req.setValue(project, forHTTPHeaderField: "x-goog-user-project") }
        return try await HTTPClientHelper.doData(session: session, request: req, maxBytes: Self.maxHTTPBytes)
    }

    private struct CreateBucketPayload: Encodable {
        struct IAMConfiguration: Encodable {
            struct UniformBucketLevelAccess: Encodable { let enabled: Bool }
            let publicAccessPrevention: String
            let uniformBucketLevelAccess: UniformBucketLevelAccess
        }
        struct SoftDeletePolicy: Encodable { let retentionDurationSeconds: String }
        let name: String
        let location: String
        let storageClass: String
        let iamConfiguration: IAMConfiguration
        let softDeletePolicy: SoftDeletePolicy
    }

    /// Returns `nil` when created (200/201/409), or a forbidden message string on 403. Throws on 401/other errors.
    private func createPrivateBucket(
        bucket: String,
        project: String,
        location: String,
        token: String,
        session: URLSession,
        flushOnUnauthorized: Bool
    ) async throws -> String? {
        let url = try buildURL(base: apiBase, path: "storage/v1/b", query: [URLQueryItem(name: "project", value: project)])
        let payload = CreateBucketPayload(
            name: bucket,
            location: location,
            storageClass: "STANDARD",
            iamConfiguration: .init(publicAccessPrevention: "enforced", uniformBucketLevelAccess: .init(enabled: true)),
            softDeletePolicy: .init(retentionDurationSeconds: "0")
        )
        let (data, http) = try await sendGCSRequest(
            method: "POST", url: url, token: token, project: project,
            body: try JSONCoding.encode(payload), contentType: "application/json", timeout: 20, session: session
        )
        if http.statusCode == 200 || http.statusCode == 201 || http.statusCode == 409 { return nil }
        if http.statusCode == 401 {
            if flushOnUnauthorized { await deps.flushTokens() }
            throw ProviderError.expiredAuth("GCS create bucket HTTP 401: \(HTTPClientHelper.snippet(data, limit: 180))")
        }
        if http.statusCode == 403 {
            return "GCS create bucket HTTP 403: \(HTTPClientHelper.snippet(data, limit: 180))"
        }
        try Self.validateStatus(http.statusCode, data: data, context: "create bucket")
        return nil
    }

    /// Class B bucket metadata check (`storage.buckets.get`) used only on ambiguous direct-GET 404s.
    private func probeBucketExists(bucket: String, project: String, token: String, session: URLSession) async throws -> (status: Int, data: Data)? {
        let url = try buildURL(base: apiBase, path: "storage/v1/b/\(bucket)", query: [URLQueryItem(name: "fields", value: "name")])
        do {
            let (data, http) = try await sendGCSRequest(method: "GET", url: url, token: token, project: project, session: session)
            return (http.statusCode, data)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return nil
        }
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
            struct Item: Decodable { let name: String; let etag: String? }
            let items: [Item]?
            let nextPageToken: String?
        }

        var allItems: [GCSObjectMeta] = []
        var pageToken: String? = nil
        var pages = 0
        let fields = maxResults == nil ? "items(name,etag),nextPageToken" : "items(name)"

        repeat {
            var query = [URLQueryItem(name: "fields", value: fields)]
            if let prefix { query.append(URLQueryItem(name: "prefix", value: prefix)) }
            if let maxResults { query.append(URLQueryItem(name: "maxResults", value: String(maxResults))) }
            if let pageToken { query.append(URLQueryItem(name: "pageToken", value: pageToken)) }
            let url = try buildURL(base: apiBase, path: "storage/v1/b/\(bucket)/o", query: query)

            let (data, http) = try await sendGCSRequest(method: "GET", url: url, token: token, project: project, session: session)
            if http.statusCode == 404 { return .notFound }
            if http.statusCode == 401 { return .unauthorized("GCS list objects HTTP 401: \(HTTPClientHelper.snippet(data, limit: 180))") }
            if http.statusCode == 403 { return .forbidden("GCS list objects HTTP 403: \(HTTPClientHelper.snippet(data, limit: 180))") }
            try Self.validateStatus(http.statusCode, data: data, context: "list objects")
            let reply = try JSONCoding.decode(ListReply.self, from: data)
            allItems.append(contentsOf: (reply.items ?? []).map { GCSObjectMeta(name: $0.name, etag: $0.etag) })
            pageToken = maxResults == nil ? reply.nextPageToken : nil
            pages += 1
        } while pageToken != nil && pages < 10

        return .found(allItems)
    }

    private func downloadShard(
        objectName: String,
        bucket: String,
        project: String,
        token: String,
        ifNoneMatch: String?,
        session: URLSession
    ) async throws -> ShardDownloadOutcome {
        let url = try objectURL(bucket: bucket, objectName: objectName, query: "alt=media")
        func perform(etag: String?) async throws -> (Data, HTTPURLResponse)? {
            do {
                return try await sendGCSRequest(
                    method: "GET", url: url, token: token, project: project, ifNoneMatch: etag, session: session
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                return nil
            }
        }

        guard var (data, http) = try await perform(etag: ifNoneMatch) else { return .transientError }
        if http.statusCode == 400, ifNoneMatch != nil {
            guard let retry = try await perform(etag: nil) else { return .transientError }
            (data, http) = retry
        }

        let respETag = Self.normalizeETagForHeader(http.value(forHTTPHeaderField: "ETag"))
        switch http.statusCode {
        case 304:
            return .notModified(etag: respETag)
        case 200..<300:
            guard let decoded = try? JSONCoding.decode(AgyUsageShard.self, from: data) else { return .transientError }
            return .downloaded(decoded, etag: respETag)
        case 404:
            if Self.isBucketNotFound404(data) { return .bucketNotFound }
            if Self.isObjectNotFound404(data) { return .objectNotFound }
            return .ambiguousNotFound
        case 401:
            return .unauthorized("GCS download shard HTTP 401: \(HTTPClientHelper.snippet(data, limit: 180))")
        case 403:
            return .forbidden("GCS download shard HTTP 403: \(HTTPClientHelper.snippet(data, limit: 180))")
        default:
            return .transientError
        }
    }

    private func deleteResource(
        url: URL,
        project: String,
        token: String,
        session: URLSession,
        ignoreConflict: Bool,
        context: String
    ) async throws -> Bool {
        let (data, http) = try await sendGCSRequest(method: "DELETE", url: url, token: token, project: project, session: session)
        if http.statusCode == 200 || http.statusCode == 204 { return true }
        if http.statusCode == 404 || (ignoreConflict && http.statusCode == 409) { return false }
        try Self.validateStatus(http.statusCode, data: data, context: context)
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
        let preferredProject: String?
        let preferredBucket: String?
        let knownRemoteKeys: [String]?
        let knownETags: [String: String]?
        let forceDiscovery: Bool?
        let allowSkipListObjects: Bool?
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
        let didDiscover: Bool?
        let knownRemoteKeys: [String]?
        let remoteETags: [String: String]?
        let unchangedKeys: [String]?
        let missingKeys: [String]?
        let presentSkippedKeys: [String]?
        let deletedObjects: Int?
        let deletedBucket: Bool?
    }

    private static func shouldFallbackToRelay(_ error: Error) -> Bool {
        guard let prov = error as? ProviderError else { return true }
        switch prov {
        case .notConfigured, .expiredAuth: return true
        case .httpStatus, .rateLimited, .network, .invalidResponse: return false
        }
    }

    private func executeSSHRelay(request: RelayRequest, relayHosts: [String]) async throws -> (reply: RelayReply, host: String)? {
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
            if reply.ok { return (reply, host) }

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

        if let err = bestError ?? authError { throw err }
        return nil
    }
}
