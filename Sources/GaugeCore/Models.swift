import Foundation

// MARK: - JSON Coding Utilities

public enum JSONCoding {
    private static func iso(_ opts: ISO8601DateFormatter.Options) -> ISO8601DateFormatter {
        let f = ISO8601DateFormatter()
        f.formatOptions = opts
        return f
    }

    public static func parseRFC3339(_ raw: String) -> Date? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        return iso([.withInternetDateTime, .withFractionalSeconds]).date(from: s)
            ?? iso([.withInternetDateTime]).date(from: s)
    }

    public static func formatRFC3339(_ date: Date) -> String { iso([.withInternetDateTime]).string(from: date) }

    public static func encode<T: Encodable>(_ value: T, pretty: Bool = false) throws -> Data {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .custom { date, e in
            var c = e.singleValueContainer()
            try c.encode(formatRFC3339(date))
        }
        if pretty { enc.outputFormatting = [.prettyPrinted, .sortedKeys] }
        return try enc.encode(value)
    }

    public static func encodeString<T: Encodable>(_ value: T, pretty: Bool = false) throws -> String {
        String(decoding: try encode(value, pretty: pretty), as: UTF8.self)
    }

    public static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .custom { d in
            let c = try d.singleValueContainer()
            let raw = try c.decode(String.self)
            if let date = parseRFC3339(raw) { return date }
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "Invalid RFC3339 date: \(raw)")
        }
        return try dec.decode(type, from: data)
    }

    public static func decode<T: Decodable>(_ type: T.Type, from string: String) throws -> T {
        try decode(type, from: Data(string.utf8))
    }
}

private extension KeyedDecodingContainer {
    func d<T: Decodable>(_ key: Key, _ fallback: T) throws -> T { try decodeIfPresent(T.self, forKey: key) ?? fallback }
}

/// Type-safe Sendable JSON representation for handoff state & untyped JSON replies.
public enum JSONValue: Codable, Equatable, Sendable {
    case string(String), number(Double), bool(Bool)
    case object([String: JSONValue]), array([JSONValue]), null

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let n = try? c.decode(Double.self) { self = .number(n) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([JSONValue].self) { self = .array(a) }
        else if let o = try? c.decode([String: JSONValue].self) { self = .object(o) }
        else { throw DecodingError.dataCorruptedError(in: c, debugDescription: "Unsupported JSON value") }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .string(let s): try c.encode(s)
        case .number(let n): try c.encode(n)
        case .bool(let b): try c.encode(b)
        case .object(let o): try c.encode(o)
        case .array(let a): try c.encode(a)
        case .null: try c.encodeNil()
        }
    }
}

// MARK: - Core Domain Models

public enum QuotaStatus: String, Codable, Hashable, Sendable {
    case ok, warning, error, unconfigured, running, idle
    case expiredAuth = "expired_auth"
}

public struct QuotaSeries: Codable, Equatable, Hashable, Sendable {
    public var label: String
    public var remaining, total: Double
    public var unit: String
    public var resetAt: Date?
    enum CodingKeys: String, CodingKey { case label, remaining, total, unit, resetAt = "reset_at" }

    public init(label: String, remaining: Double, total: Double, unit: String = "", resetAt: Date? = nil) {
        self.label = label
        self.remaining = remaining
        self.total = total
        self.unit = unit
        self.resetAt = resetAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        label = try c.d(.label, "")
        remaining = try c.d(.remaining, 0)
        total = try c.d(.total, 0)
        unit = try c.d(.unit, "")
        resetAt = try c.decodeIfPresent(Date.self, forKey: .resetAt)
    }
}

public struct QuotaAccount: Codable, Equatable, Hashable, Sendable {
    public var slot: Int
    public var email, name, tier, tierID, picture: String
    public var primary, oauth: Bool
    public var duplicateOf: Int
    public var ideEmail, signInEmail: String
    public var ideUp, authExpired: Bool
    /// Decoded avatar bytes kept in memory only (excluded from JSON coding).
    public var avatarData: Data?
    enum CodingKeys: String, CodingKey {
        case slot, email, name, tier, tierID = "tier_id", picture, primary, oauth
        case duplicateOf = "duplicate_of", ideEmail = "ide_email", signInEmail = "sign_in_email"
        case ideUp = "ide_up", authExpired = "auth_expired"
    }

    public init(
        slot: Int = 0, email: String = "", name: String = "", tier: String = "", tierID: String = "",
        picture: String = "", primary: Bool = false, oauth: Bool = false, duplicateOf: Int = 0,
        ideEmail: String = "", signInEmail: String = "", ideUp: Bool = false, authExpired: Bool = false,
        avatarData: Data? = nil
    ) {
        self.slot = slot
        self.email = email
        self.name = name
        self.tier = tier
        self.tierID = tierID
        self.picture = picture
        self.primary = primary
        self.oauth = oauth
        self.duplicateOf = duplicateOf
        self.ideEmail = ideEmail
        self.signInEmail = signInEmail
        self.ideUp = ideUp
        self.authExpired = authExpired
        self.avatarData = avatarData
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        slot = try c.d(.slot, 0)
        email = try c.d(.email, "")
        name = try c.d(.name, "")
        tier = try c.d(.tier, "")
        tierID = try c.d(.tierID, "")
        picture = try c.d(.picture, "")
        primary = try c.d(.primary, false)
        oauth = try c.d(.oauth, false)
        duplicateOf = try c.d(.duplicateOf, 0)
        ideEmail = try c.d(.ideEmail, "")
        signInEmail = try c.d(.signInEmail, "")
        ideUp = try c.d(.ideUp, false)
        authExpired = try c.d(.authExpired, false)
        avatarData = nil
    }
}

public struct QuotaSnapshot: Equatable, Hashable, Identifiable, Sendable {
    public var id: String { "\(provider)/\(metric)" }
    public var provider, metric, label: String
    public var remaining, total: Double
    public var unit, note, kind, account: String
    public var series: [QuotaSeries]
    public var resetAt: Date?
    public var status: QuotaStatus
    public var updatedAt: Date

    public init(
        provider: String, metric: String, label: String,
        remaining: Double = 0, total: Double = 0, unit: String = "",
        note: String = "", kind: String = "", account: String = "",
        series: [QuotaSeries] = [], resetAt: Date? = nil,
        status: QuotaStatus = .ok, updatedAt: Date = Date()
    ) {
        self.provider = provider
        self.metric = metric
        self.label = label
        self.remaining = remaining
        self.total = total
        self.unit = unit
        self.note = note
        self.kind = kind
        self.account = account
        self.series = series
        self.resetAt = resetAt
        self.status = status
        self.updatedAt = updatedAt
    }
}

public struct ProviderRunState: Equatable, Hashable, Identifiable, Sendable {
    public var id: String { provider }
    public var provider: String
    public var status: QuotaStatus
    public var error: String
    public var lastRun, nextRun: Date?
    public var durationMS: Int64

    public init(
        provider: String, status: QuotaStatus = .idle, error: String = "",
        lastRun: Date? = nil, nextRun: Date? = nil, durationMS: Int64 = 0
    ) {
        self.provider = provider
        self.status = status
        self.error = error
        self.lastRun = lastRun
        self.nextRun = nextRun
        self.durationMS = durationMS
    }
}

public struct ActivityEvent: Equatable, Hashable, Identifiable, Sendable {
    public var id: Int64
    public var time: Date
    public var provider, level, message: String
}

// MARK: - Layout, Overview, Update, Proxy & OAuth Models

public struct LayoutItem: Equatable, Hashable, Identifiable, Sendable {
    public var id, label, provider, metric: String
    public var hidden = false
    public var account = ""
}

public struct LayoutGroup: Equatable, Hashable, Identifiable, Sendable {
    public var id, title: String
    public var detail = ""
    public var providers: [String] = []
    public var hidden = false
    public var items: [LayoutItem] = []
    public var slot = 0
    public var email = "", accountName = "", avatarSlotKey = ""
    public var hasPicture = false
}

public struct StoredItem: Codable, Equatable, Hashable, Sendable {
    public var id: String
    public var hidden: Bool
    public init(id: String, hidden: Bool = false) {
        self.id = id
        self.hidden = hidden
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.d(.id, "")
        hidden = try c.d(.hidden, false)
    }
}

public struct StoredGroup: Codable, Equatable, Hashable, Sendable {
    public var id: String
    public var hidden: Bool
    public var items: [StoredItem]
    public init(id: String, hidden: Bool = false, items: [StoredItem] = []) {
        self.id = id
        self.hidden = hidden
        self.items = items
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.d(.id, "")
        hidden = try c.d(.hidden, false)
        items = try c.d(.items, [])
    }
}

public struct StoredLayout: Codable, Equatable, Hashable, Sendable {
    public var groups: [StoredGroup]
    public init(groups: [StoredGroup] = []) { self.groups = groups }
    public init(from decoder: Decoder) throws { groups = try decoder.container(keyedBy: CodingKeys.self).d(.groups, []) }

    /// Drops malformed entries and duplicates, enforcing 50 groups / 200 items caps.
    public func validated() -> StoredLayout {
        var outGroups: [StoredGroup] = [], seenGroup = Set<String>(), seenItem = Set<String>()
        for g in groups {
            guard !g.id.isEmpty, g.id.utf8.count <= 64, seenGroup.insert(g.id).inserted, outGroups.count < 50 else { continue }
            var validItems: [StoredItem] = []
            for item in g.items {
                guard let slash = item.id.firstIndex(of: "/"),
                      !item.id[..<slash].isEmpty, !item.id[item.id.index(after: slash)...].isEmpty,
                      item.id.utf8.count <= 200, validItems.count < 200,
                      seenItem.insert(item.id).inserted else { continue }
                validItems.append(item)
            }
            outGroups.append(StoredGroup(id: g.id, hidden: g.hidden, items: validItems))
        }
        return StoredLayout(groups: outGroups)
    }
}

public struct ProviderMeta: Equatable, Hashable, Identifiable, Sendable {
    public var id: String { name }
    public var name, title: String
    public var intervalSeconds: Int
}

public struct OverviewSnapshot: Equatable, Sendable {
    public var providers: [ProviderMeta] = []
    public var quotas: [QuotaSnapshot] = []
    public var runs: [ProviderRunState] = []
    public var accounts: [QuotaAccount] = []
    public var settings: [String: Bool] = [:]
    public var sources: [String: String] = [:]
    public var cooldown: [String: Date] = [:]
    public var refreshing: [String] = []
    public var layout: [LayoutGroup] = []
}

public enum AppTheme: String, Codable, CaseIterable, Sendable { case system, light, dark }

public enum AppIconChoice: String, Codable, CaseIterable, Sendable {
    public static let settingKey = "app_icon"
    case gauge, classic
    public static func normalized(_ raw: String?) -> AppIconChoice { raw.flatMap(AppIconChoice.init) ?? .gauge }
}

public enum UpdateState: String, Codable, Hashable, Sendable {
    case idle, checking, available, downloading, verifying, installing, error
    case readyToRestart = "ready_to_restart"
}

public struct UpdateStatus: Equatable, Sendable {
    public var current = "", latest = ""
    public var available = false
    public var state: UpdateState = .idle
    public var progress = 0
    public var canApply = false
    public var releaseURL = "", notes = "", error = ""
}

public struct HandoffPayload: Codable, Equatable, Sendable {
    public var schemaVersion = 1
    public var fromVersion, toVersion: String
    public var createdAtMS, ttlMS: Int64
    public var appState: [String: JSONValue] = [:]
    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version", fromVersion = "from_version", toVersion = "to_version"
        case createdAtMS = "created_at_ms", ttlMS = "ttl_ms", appState = "app_state"
    }
}

extension HandoffPayload {
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try c.d(.schemaVersion, 0)
        fromVersion = try c.d(.fromVersion, "")
        toVersion = try c.d(.toVersion, "")
        createdAtMS = try c.d(.createdAtMS, 0)
        ttlMS = try c.d(.ttlMS, 0)
        appState = try c.d(.appState, [:])
    }
}

public struct ProxyConfig: Equatable, Hashable, Sendable {
    public var setting = "", url = "", source = "none"
    public var direct = true
}

public struct ProxyCandidate: Equatable, Hashable, Identifiable, Sendable {
    public var id: String { url }
    public var url: String
    public var latencyMS: Int64
}

public struct ProxyTestReport: Equatable, Sendable {
    public var config: ProxyConfig
    public var ok = false
    public var latencyMS: Int64 = 0
    public var error = ""
    public var candidates: [ProxyCandidate] = []
}

public enum OAuthFlowState: Equatable, Sendable {
    case idle
    case waiting(url: URL, state: String, slot: Int)
    case succeeded(slot: Int, email: String, message: String)
    case failed(message: String)
}

// MARK: - Settings Schema & Validation

public enum SettingFieldKind: String, Sendable { case text, number, secret, `switch`, select, proxy }

public struct SettingFieldSpec: Equatable, Hashable, Identifiable, Sendable {
    public var id: String { key }
    public var key, label: String
    public var kind: SettingFieldKind
    public var placeholder = "", help = ""
    public var sensitive = false, multiline = false, optional = false
    public var defaultValue = ""
    public var options: [String] = []
    public var unit = ""
    public var minValue = 0
}

public struct SettingFieldState: Equatable, Identifiable, Sendable {
    public var id: String { spec.key }
    public var spec: SettingFieldSpec
    public var value: String
    public var configured: Bool
}

public struct SettingSectionState: Equatable, Identifiable, Sendable {
    public var id, title: String
    public var summary = ""
    public var providers: [String] = []
    public var fields: [SettingFieldState]
}

public struct SettingValidationError: Error, LocalizedError, Sendable {
    public let key, message: String
    public var errorDescription: String? { message }
}

public enum SettingsCatalog {
    private static func interval(_ p: String, _ label: String, def: Int, floor: Int) -> SettingFieldSpec {
        SettingFieldSpec(key: "refresh_\(p)_minutes", label: label, kind: .number, help: "Minimum \(floor) min.", defaultValue: "\(def)", unit: "min", minValue: floor)
    }

    private static func secret(_ key: String, _ label: String, _ ph: String = "", help: String = "", multi: Bool = false) -> SettingFieldSpec {
        SettingFieldSpec(key: key, label: label, kind: .secret, placeholder: ph, help: help, sensitive: true, multiline: multi, optional: true)
    }

    private static func field(_ key: String, _ label: String, _ kind: SettingFieldKind = .text, _ ph: String = "", help: String = "", def: String = "", opts: [String] = [], opt: Bool = false) -> SettingFieldSpec {
        SettingFieldSpec(key: key, label: label, kind: kind, placeholder: ph, help: help, optional: opt, defaultValue: def, options: opts)
    }

    private static let sections: [(id: String, title: String, summary: String, providers: [String], fields: [SettingFieldSpec])] = [
        ("google", "Google AI", "Antigravity model quota, Flow credits and Colab compute units of the Google account.", ["antigravity", "google-flow", "colab"], [
            field("browser_cookies", "Read cookies from Chrome", .switch, help: "Flow and Colab reuse the Chrome sign-in. One keychain prompt.", def: "chrome", opts: ["chrome", "off"]),
            secret("flow_cookie", "Flow cookie", "SID=…; SAPISID=…", multi: true),
            secret("colab_cookie", "Colab cookie", "SID=…; HSID=…", multi: true),
            interval("antigravity", "Antigravity", def: 5, floor: 5),
            interval("google-flow", "Flow", def: 30, floor: 30),
            interval("colab", "Colab", def: 30, floor: 30),
        ]),
        ("commandcode", "Command Code", "5-hour and weekly plan windows.", ["commandcode"], [
            secret("commandcode_api_key", "API key", "user_…", help: "Leave empty to use the Command Code CLI sign-in (~/.commandcode/auth.json)."),
            interval("commandcode", "Refresh", def: 5, floor: 2),
        ]),
        ("opendesign", "Open Design", "Design Plan windows and USD balance.", ["opendesign"], [
            secret("opendesign_control_key", "Control key", "ck_…", help: "Leave empty to use the Open Design CLI sign-in (~/.amr/config.json)."),
            interval("opendesign", "Refresh", def: 5, floor: 2),
        ]),
        ("gcp", "Google Cloud", "Billing-export credits and Gemini API call counts.", ["gcp-billing", "gcp-monitoring"], [
            field("gcp_project_id", "Project ID", .text, "my-project"),
            field("gcp_billing_table", "Billing export table", .text, "project.dataset.gcp_billing_export_v1_…", help: "Standard usage cost export in BigQuery."),
            field("gcp_initial_credits", "Initial credits", .number, "447.27", help: "Starting balance used to derive the remaining amount."),
            field("gcp_currency", "Currency", .text, "HKD", def: "HKD"),
            secret("google_refresh_token", "Refresh token", "1//0g…", help: "Used when no GCP refresh token is set, before the ADC file."),
            secret("gcp_sa_json", "Service account JSON", #"{"type":"service_account", …}"#, help: "Takes precedence over the refresh token.", multi: true),
            interval("gcp-billing", "Billing", def: 360, floor: 60),
            interval("gcp-monitoring", "Monitoring", def: 10, floor: 10),
        ]),
        ("general", "General", "", [], [
            field(ProxyResolver.proxySettingKey, "Proxy", .proxy, "http://127.0.0.1:7890", opt: true),
            secret("webhook_url", "Alert webhook", "https://hooks.slack.com/services/…"),
            field(AppIconChoice.settingKey, "Icon", .select, help: "Menu bar and window mark.", def: AppIconChoice.gauge.rawValue, opts: AppIconChoice.allCases.map(\.rawValue)),
            field(MenuBarStyle.settingKey, "Menu bar display", .select, help: "Show icon, live usage bars, or icon with remaining %.", def: MenuBarStyle.iconPercent.rawValue, opts: MenuBarStyle.allCases.map(\.rawValue)),
            field(QuotaAlertTracker.settingKey, "Usage notifications", .switch, help: "macOS notifications on low quota (<=20%), depletion, and reset.", def: "on", opts: ["on", "off"]),
        ]),
    ]

    private static let fieldByKey = Dictionary(uniqueKeysWithValues: sections.flatMap(\.fields).map { ($0.key, $0) })

    public static func instanceFieldSpec(for key: String) -> SettingFieldSpec? {
        for spec in InstanceRegistry.specs {
            for slot in 2...InstanceRegistry.maxInstances {
                if key == InstanceRegistry.instanceKey(base: spec.baseKey, slot: slot) {
                    return secret(key, spec.label, help: "Leave empty to keep this instance unconfigured.")
                }
                if key == InstanceRegistry.instanceNameKey(provider: spec.provider, slot: slot) {
                    return field(key, "Account name", help: "Shown in the menu bar to tell this account apart.")
                }
            }
        }
        return nil
    }

    public static func fieldSpec(for key: String) -> SettingFieldSpec? { fieldByKey[key] ?? instanceFieldSpec(for: key) }

    public static func validate(field: SettingFieldSpec, value: String) throws {
        switch field.kind {
        case .proxy:
            do { try ProxyResolver.validate(value) }
            catch { throw SettingValidationError(key: field.key, message: error.localizedDescription) }
        case .number:
            guard let n = Double(value), n.isFinite else { throw SettingValidationError(key: field.key, message: "\(field.label) must be a number") }
            if field.minValue > 0 && n < Double(field.minValue) {
                throw SettingValidationError(key: field.key, message: "\(field.label) must be at least \(field.minValue) \(field.unit)")
            }
        case .switch, .select:
            guard field.options.contains(value) else {
                throw SettingValidationError(key: field.key, message: "\(field.label) must be one of \(field.options.joined(separator: ", "))")
            }
        case .text, .secret: break
        }
    }

    public static func buildSections(storeSnapshot: [String: String]) -> [SettingSectionState] {
        sections.map { s in
            var specs = s.fields
            if let inst = InstanceRegistry.spec(for: s.id) {
                for slot in 2...InstanceRegistry.maxInstances {
                    let nameKey = InstanceRegistry.instanceNameKey(provider: inst.provider, slot: slot)
                    let credKey = InstanceRegistry.instanceKey(base: inst.baseKey, slot: slot)
                    guard !(storeSnapshot[nameKey] ?? "").isEmpty || !(storeSnapshot[credKey] ?? "").isEmpty else { continue }
                    specs.append(contentsOf: [instanceFieldSpec(for: nameKey), instanceFieldSpec(for: credKey)].compactMap { $0 })
                }
            }
            let fields = specs.map { spec -> SettingFieldState in
                let raw = storeSnapshot[spec.key] ?? ""
                let masked = raw.count <= 4 ? "••••" : "••••" + raw.suffix(4)
                return SettingFieldState(spec: spec, value: raw.isEmpty ? spec.defaultValue : (spec.sensitive ? masked : raw), configured: !raw.isEmpty)
            }
            return SettingSectionState(id: s.id, title: s.title, summary: s.summary, providers: s.providers, fields: fields)
        }
    }

    public static func providersToRefresh(changedKeys: [String]) -> (targets: [String], all: Bool) {
        let gcp = ["gcp-billing", "gcp-monitoring"]
        let exact: [String: [String]] = [
            "flow_cookie": ["google-flow"], "colab_cookie": ["colab"], "browser_cookies": ["google-flow", "colab"],
            "gcp_project_id": gcp, "gcp_billing_table": gcp, "gcp_initial_credits": gcp,
            "gcp_currency": gcp, "google_refresh_token": gcp, "gcp_sa_json": gcp,
        ]
        let prefixes = [("antigravity_refresh_token", "antigravity"), ("commandcode_api_key", "commandcode"), ("opendesign_control_key", "opendesign")]
        var targets: [String] = []
        for key in changedKeys {
            if key == ProxyResolver.proxySettingKey { return ([], true) }
            if let hit = exact[key] { targets.append(contentsOf: hit) }
            else if let p = prefixes.first(where: { key == $0.0 || key.hasPrefix($0.0 + "_") }) { targets.append(p.1) }
        }
        return (targets, false)
    }
}
