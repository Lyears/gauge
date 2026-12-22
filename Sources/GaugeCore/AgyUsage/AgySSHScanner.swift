import Darwin
import Foundation

// MARK: - Zero-Config Antigravity SSH Auto-Discovery & Read-Only Collector

public enum AgySSHScanner {
    /// Strict whitelist: must start with alphanumeric, max 128 chars, rejects leading '-' and shell metacharacters.
    public static func isValidSSHHost(_ raw: String) -> Bool {
        let host = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty, host.utf8.count <= 128 else { return false }
        let bytes = Array(host.utf8)
        guard isAlphaNum(bytes[0]) else { return false }
        for b in bytes {
            let ok = isAlphaNum(b) || b == 0x2E || b == 0x5F || b == 0x3A || b == 0x40 || b == 0x2D // . _ : @ -
            if !ok { return false }
        }
        return true
    }

    private static func isAlphaNum(_ b: UInt8) -> Bool {
        (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A)
    }

    /// Trims, validates against `isValidSSHHost`, and deduplicates hosts while preserving first-seen order.
    public static func dedupeValidHosts(_ hosts: [String]) -> [String] {
        var seen = Set<String>()
        var valid: [String] = []
        for candidate in hosts {
            let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            guard isValidSSHHost(trimmed), seen.insert(trimmed).inserted else { continue }
            valid.append(trimmed)
        }
        return valid
    }

    public static func discoverHosts(antigravitySupportDir: URL? = nil) -> [String] {
        let baseDir = antigravitySupportDir ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Antigravity", isDirectory: true)
        var rawCandidates: [String] = []

        // 1. ssh_windows.json -> windows[].host
        let sshWindowsURL = baseDir.appendingPathComponent("ssh_windows.json")
        if let data = try? Data(contentsOf: sshWindowsURL),
           let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let windows = root["windows"] as? [[String: Any]] {
            for win in windows {
                if let host = win["host"] as? String { rawCandidates.append(host) }
            }
        }

        // 2. app_storage.json -> ssh.recentHosts & ssh.recentConnections[].host
        let appStorageURL = baseDir.appendingPathComponent("app_storage.json")
        if let data = try? Data(contentsOf: appStorageURL),
           let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let hosts = decodeJSONArrayField(root["ssh.recentHosts"]) {
                for item in hosts {
                    if let host = item as? String { rawCandidates.append(host) }
                }
            }
            if let conns = decodeJSONArrayField(root["ssh.recentConnections"]) {
                for item in conns {
                    if let dict = item as? [String: Any], let host = dict["host"] as? String {
                        rawCandidates.append(host)
                    }
                }
            }
        }

        return dedupeValidHosts(rawCandidates)
    }

    private static func decodeJSONArrayField(_ value: Any?) -> [Any]? {
        if let arr = value as? [Any] { return arr }
        if let str = value as? String,
           let parsed = try? JSONSerialization.jsonObject(with: Data(str.utf8)) as? [Any] {
            return parsed
        }
        return nil
    }

    /// Splits single-colon `host:port` (or `user@host:port`) into `(host, port)` while preserving multi-colon IPv6 literals.
    public static func parseSSHHostPort(_ raw: String) -> (host: String, port: Int?) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return (trimmed, nil) }
        let colonCount = trimmed.filter { $0 == ":" }.count
        guard colonCount == 1, let colonIdx = trimmed.firstIndex(of: ":") else {
            return (trimmed, nil)
        }
        let hostPart = String(trimmed[..<colonIdx])
        let portPart = String(trimmed[trimmed.index(after: colonIdx)...])
        guard !hostPart.isEmpty,
              !portPart.isEmpty,
              portPart.allSatisfy(\.isNumber),
              let port = Int(portPart),
              (1...65535).contains(port) else {
            return (trimmed, nil)
        }
        return (hostPart, port)
    }

    static func buildSSHArguments(for rawHost: String, remoteCommand: [String] = ["python3", "-"]) throws -> [String] {
        let trimmed = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isValidSSHHost(trimmed) else {
            throw ProviderError.invalidResponse("invalid SSH host: \(trimmed)")
        }
        let (targetHost, port) = parseSSHHostPort(trimmed)
        guard isValidSSHHost(targetHost) else {
            throw ProviderError.invalidResponse("invalid SSH host: \(trimmed)")
        }
        var args = [
            "-o", "BatchMode=yes",
            "-o", "ConnectTimeout=5",
            "-o", "ServerAliveInterval=5",
            "-o", "StrictHostKeyChecking=accept-new",
            "-T",
        ]
        if let port {
            args.append(contentsOf: ["-p", String(port)])
        }
        args.append(contentsOf: ["--", targetHost])
        args.append(contentsOf: remoteCommand)
        return args
    }

    /// Reusable hardened SSH runner (strict host whitelist, `host:port` split, `F_SETNOSIGPIPE`, cancellation, 8 MiB pipe cap).
    public static func runSSH(
        host: String,
        remoteCommand: String,
        stdinData: Data = Data(),
        timeout: TimeInterval = 25,
        maxBytes: Int = 8 * 1024 * 1024
    ) async throws -> Data {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let args = try buildSSHArguments(for: trimmed, remoteCommand: [remoteCommand])
        let (stdout, stderr, exitCode) = try await runProcess(
            executable: "/usr/bin/ssh",
            arguments: args,
            stdinData: stdinData,
            timeout: timeout,
            maxBytes: maxBytes
        )
        guard exitCode == 0 else {
            let errText = HTTPClientHelper.snippet(stderr, limit: 160)
            let msg = errText.isEmpty ? "ssh exited with status \(exitCode)" : errText
            throw ProviderError.network(msg)
        }
        return stdout
    }

    /// Read-only Python 3 script streamed via stdin to `ssh ... python3 -`. Never writes remote disk or reads content.
    static let remoteCollectorScript: String = """
    import datetime, glob, json, os, re, socket, sys

    brain_dirs = [
        os.path.expanduser("~/.gemini/antigravity/brain"),
        os.path.expanduser("~/.gemini/antigravity-cli/brain"),
    ]
    now_utc = datetime.datetime.now(datetime.timezone.utc)
    hour_cutoff = now_utc - datetime.timedelta(hours=48)
    hour_upper = now_utc + datetime.timedelta(hours=1)
    local_tz = now_utc.astimezone().tzinfo
    days = {}
    hours = {}

    def to_nonneg_int(val):
        if val is None or isinstance(val, bool):
            return 0
        return max(0, int(val))

    def parse_timestamps(raw, fallback_ts):
        dt_utc = None
        if isinstance(raw, str) and raw.strip():
            s = raw.strip()
            if s.endswith("Z"):
                s = s[:-1] + "+00:00"
            s = re.sub(r"(\\.\\d{6})\\d+", r"\\1", s)
            try:
                dt = datetime.datetime.fromisoformat(s)
                if dt.tzinfo is None:
                    dt = dt.replace(tzinfo=local_tz)
                dt_utc = dt.astimezone(datetime.timezone.utc)
            except Exception:
                dt_utc = None
        if dt_utc is None:
            dt_utc = datetime.datetime.fromtimestamp(fallback_ts, tz=datetime.timezone.utc)
        local_day = dt_utc.astimezone(local_tz).strftime("%Y-%m-%d")
        utc_hour = dt_utc.strftime("%Y-%m-%dT%H") if (hour_cutoff <= dt_utc <= hour_upper) else None
        return local_day, utc_hour

    seen_paths = set()
    transcript_paths = []
    for brain in brain_dirs:
        pattern = os.path.join(brain, "*", ".system_generated", "logs", "transcript.jsonl")
        for path in glob.glob(pattern):
            real_path = os.path.realpath(path)
            if real_path not in seen_paths:
                seen_paths.add(real_path)
                transcript_paths.append(path)

    for path in transcript_paths:
        try:
            mtime = os.path.getmtime(path)
        except OSError:
            continue
        by_step = {}
        unindexed = []
        try:
            with open(path, "r", encoding="utf-8", errors="ignore") as fp:
                for line in fp:
                    if '"input_tokens"' not in line:
                        continue
                    try:
                        obj = json.loads(line)
                    except Exception:
                        continue
                    if not isinstance(obj, dict):
                        continue
                    try:
                        if obj.get("type") == "CHECKPOINT":
                            continue
                        inp = to_nonneg_int(obj.get("input_tokens"))
                        cr = to_nonneg_int(obj.get("cache_read_tokens"))
                        out = to_nonneg_int(obj.get("output_tokens"))
                        if inp == 0 and cr == 0 and out == 0:
                            continue
                        day, utc_hour = parse_timestamps(obj.get("created_at"), mtime)
                        raw_model = obj.get("model")
                        model = raw_model.strip() if isinstance(raw_model, str) and raw_model.strip() else "unknown"
                        rec = (day, utc_hour, model, inp, cr, out)
                        si = obj.get("step_index")
                        if isinstance(si, int) and not isinstance(si, bool):
                            by_step[si] = rec
                        else:
                            unindexed.append(rec)
                    except (TypeError, ValueError, AttributeError):
                        continue
        except OSError:
            continue
        for day, utc_hour, model, inp, cr, out in list(by_step.values()) + unindexed:
            m = days.setdefault(day, {})
            c = m.setdefault(model, {"input": 0, "cache_read": 0, "output": 0, "calls": 0})
            c["input"] += inp
            c["cache_read"] += cr
            c["output"] += out
            c["calls"] += 1
            if utc_hour is not None:
                hm = hours.setdefault(utc_hour, {})
                hc = hm.setdefault(model, {"input": 0, "cache_read": 0, "output": 0, "calls": 0})
                hc["input"] += inp
                hc["cache_read"] += cr
                hc["output"] += out
                hc["calls"] += 1

    now_iso = now_utc.strftime("%Y-%m-%dT%H:%M:%SZ")
    host = socket.gethostname() or "ssh-host"
    shard = {
        "schema": 1,
        "device_id": host,
        "device_name": host,
        "source_kind": "ssh",
        "updated_at": now_iso,
        "days": days,
        "hours": hours,
    }
    sys.stdout.write(json.dumps(shard, separators=(",", ":")))
    """

    public static func collect(host: String, timeout: TimeInterval = 15) async throws -> AgyUsageShard {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let scriptData = Data(remoteCollectorScript.utf8)
        let stdout = try await runSSH(
            host: trimmed,
            remoteCommand: "python3 -",
            stdinData: scriptData,
            timeout: timeout
        )
        guard !stdout.isEmpty else {
            throw ProviderError.invalidResponse("empty output from \(trimmed)")
        }

        var shard = try JSONCoding.decode(AgyUsageShard.self, from: stdout)
        shard.deviceId = AgyUsageShard.sanitizeDeviceId("ssh-\(trimmed)")
        shard.deviceName = trimmed
        shard.sourceKind = .ssh
        shard.deviceIcon = "terminal"
        if shard.updatedAt.timeIntervalSince1970 <= 0 { shard.updatedAt = Date() }
        return shard
    }

    private final class ProcessBox: @unchecked Sendable {
        static let maxPipeBytes = 8 * 1024 * 1024

        private let lock = NSLock()
        private let process = Process()
        private var started = false
        private var cancelled = false
        private var finished = false
        private var timedOut = false
        private var stdoutData = Data()
        private var stderrData = Data()
        private var timeoutTask: Task<Void, Never>?
        private var drainGuardTask: Task<Void, Never>?
        private var completion: (@Sendable (Result<(Data, Data, Int32), Error>) -> Void)?
        private var stdinHandle: FileHandle?
        private var stdoutHandle: FileHandle?
        private var stderrHandle: FileHandle?

        private func closeHandles(_ handles: [FileHandle?]) {
            for h in handles {
                try? h?.close()
            }
        }

        private func finishOnce(_ result: Result<(Data, Data, Int32), Error>) {
            let (cb, timer, guardTimer, handles) = lock.withLock {
                () -> ((@Sendable (Result<(Data, Data, Int32), Error>) -> Void)?, Task<Void, Never>?, Task<Void, Never>?, [FileHandle?]) in
                if finished { return (nil, nil, nil, []) }
                finished = true
                let c = completion
                completion = nil
                let t = timeoutTask
                timeoutTask = nil
                let g = drainGuardTask
                drainGuardTask = nil
                let hs = [stdinHandle, stdoutHandle, stderrHandle]
                stdinHandle = nil
                stdoutHandle = nil
                stderrHandle = nil
                return (c, t, g, hs)
            }
            timer?.cancel()
            guardTimer?.cancel()
            closeHandles(handles)
            cb?(result)
        }

        private static func readLimited(_ handle: FileHandle, maxBytes: Int) -> Data {
            var acc = Data()
            while acc.count < maxBytes {
                let chunkSize = min(65_536, maxBytes - acc.count)
                do {
                    guard let chunk = try handle.read(upToCount: chunkSize), !chunk.isEmpty else { break }
                    acc.append(chunk)
                } catch {
                    break
                }
            }
            try? handle.close()
            return acc
        }

        func run(
            executable: String,
            arguments: [String],
            stdinData: Data,
            timeout: TimeInterval,
            maxBytes: Int = ProcessBox.maxPipeBytes,
            completion: @escaping @Sendable (Result<(Data, Data, Int32), Error>) -> Void
        ) {
            let alreadyCancelled = lock.withLock { () -> Bool in
                if cancelled || finished { return true }
                self.completion = completion
                return false
            }
            if alreadyCancelled {
                completion(.failure(CancellationError()))
                return
            }

            let stdinPipe = Pipe()
            let stdoutPipe = Pipe()
            let stderrPipe = Pipe()

            // Prevent SIGPIPE from terminating the host process if the child exits before stdin completes.
            _ = fcntl(stdinPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)

            lock.withLock {
                stdinHandle = stdinPipe.fileHandleForWriting
                stdoutHandle = stdoutPipe.fileHandleForReading
                stderrHandle = stderrPipe.fileHandleForReading
            }

            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            process.standardInput = stdinPipe
            process.standardOutput = stdoutPipe
            process.standardError = stderrPipe

            let ioGroup = DispatchGroup()
            let readQueue = DispatchQueue(label: "com.gauge.agy.ssh.io", attributes: .concurrent)

            // Enter before launching process so fast-exiting children cannot race terminationHandler vs ioGroup.notify.
            ioGroup.enter()
            ioGroup.enter()

            let timer = Task.detached(priority: .utility) { [weak self] in
                try? await Task.sleep(for: .seconds(max(0.2, timeout)))
                guard !Task.isCancelled, let self else { return }
                let shouldTerminate = self.lock.withLock { () -> Bool in
                    if self.finished { return false }
                    self.timedOut = true
                    return self.started
                }
                if shouldTerminate && self.process.isRunning {
                    self.process.terminate()
                }
                self.finishOnce(.failure(ProviderError.network("ssh timed out after \(Int(timeout.rounded()))s")))
            }
            lock.withLock { timeoutTask = timer }

            process.terminationHandler = { [weak self] proc in
                guard let self else { return }
                let status = proc.terminationStatus
                // Safety net in case an orphaned grandchild inherited stdout/stderr and keeps pipes open.
                let drainGuard = Task.detached(priority: .utility) { [weak self] in
                    try? await Task.sleep(for: .seconds(1))
                    guard !Task.isCancelled, let self else { return }
                    let (out, err, wasTimeout, wasCancelled) = self.lock.withLock {
                        (self.stdoutData, self.stderrData, self.timedOut, self.cancelled)
                    }
                    if wasCancelled {
                        self.finishOnce(.failure(CancellationError()))
                    } else if wasTimeout {
                        self.finishOnce(.failure(ProviderError.network("ssh timed out after \(Int(timeout.rounded()))s")))
                    } else {
                        self.finishOnce(.success((out, err, status)))
                    }
                }
                self.lock.withLock {
                    self.timeoutTask?.cancel()
                    self.timeoutTask = nil
                    self.drainGuardTask = drainGuard
                }
                ioGroup.notify(queue: DispatchQueue.global(qos: .utility)) { [weak self] in
                    guard let self else { return }
                    let (wasTimeout, wasCancelled, out, err) = self.lock.withLock {
                        (self.timedOut, self.cancelled, self.stdoutData, self.stderrData)
                    }
                    if wasCancelled {
                        self.finishOnce(.failure(CancellationError()))
                    } else if wasTimeout {
                        self.finishOnce(.failure(ProviderError.network("ssh timed out after \(Int(timeout.rounded()))s")))
                    } else {
                        self.finishOnce(.success((out, err, status)))
                    }
                }
            }

            do {
                try process.run()
            } catch {
                ioGroup.leave()
                ioGroup.leave()
                finishOnce(.failure(ProviderError.network(error.localizedDescription)))
                return
            }

            let cancelledDuringLaunch = lock.withLock { () -> Bool in
                started = true
                return cancelled
            }
            if cancelledDuringLaunch {
                if process.isRunning { process.terminate() }
                ioGroup.leave()
                ioGroup.leave()
                finishOnce(.failure(CancellationError()))
                return
            }

            let cappedBytes = max(4096, maxBytes)
            readQueue.async { [weak self] in
                defer { ioGroup.leave() }
                let data = Self.readLimited(stdoutPipe.fileHandleForReading, maxBytes: cappedBytes)
                self?.lock.withLock { self?.stdoutData = data }
            }

            readQueue.async { [weak self] in
                defer { ioGroup.leave() }
                let data = Self.readLimited(stderrPipe.fileHandleForReading, maxBytes: cappedBytes)
                self?.lock.withLock { self?.stderrData = data }
            }

            readQueue.async {
                if !stdinData.isEmpty {
                    try? stdinPipe.fileHandleForWriting.write(contentsOf: stdinData)
                }
                try? stdinPipe.fileHandleForWriting.close()
            }
        }

        func cancel() {
            let shouldKill = lock.withLock { () -> Bool in
                cancelled = true
                return started && !finished
            }
            if shouldKill && process.isRunning {
                process.terminate()
            }
            finishOnce(.failure(CancellationError()))
        }
    }

    static func runProcess(
        executable: String,
        arguments: [String],
        stdinData: Data,
        timeout: TimeInterval,
        maxBytes: Int = ProcessBox.maxPipeBytes
    ) async throws -> (Data, Data, Int32) {
        let box = ProcessBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                box.run(executable: executable, arguments: arguments, stdinData: stdinData, timeout: timeout, maxBytes: maxBytes) { result in
                    cont.resume(with: result)
                }
            }
        } onCancel: {
            box.cancel()
        }
    }
}
