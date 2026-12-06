import Foundation

/// Builds subscription-oriented LayoutGroups from snapshots, accounts, and stored user layout.
/// Subscription-oriented layout builder for grouping, ordering, and hiding cards.
public enum LayoutBuilder {
    public static let layoutKey = "display_layout"
    public static let sessionGroupID = "flow-colab"

    private static let sessionProviders = ["google-flow", "colab"]
    private static let metricOrder = ["gemini_models", "claude_models", "other_models", "plan", "balance", "credits"]
    private static let defaultHidden: Set<String> = ["antigravity/other_models"]
    private static let itemLabels: [String: String] = [
        "antigravity/gemini_models": "Antigravity · Gemini",
        "antigravity/claude_models": "Antigravity · Claude & GPT",
        "antigravity/other_models": "Antigravity · other models",
        "google-flow/flow_credits": "Flow credits",
        "colab/compute_units": "Colab compute units",
    ]

    private struct GroupDef {
        var id: String
        var title: String
        var providers: [String]
        var slot: Int = 0
    }

    public static func build(
        snapshots: [QuotaSnapshot], accounts: [QuotaAccount],
        providers: [ProviderMeta], storeSnapshot: [String: String]
    ) -> [LayoutGroup] {
        let stored = storeSnapshot[layoutKey].flatMap { $0.isEmpty ? nil : (try? JSONCoding.decode(StoredLayout.self, from: $0)) }
        let haveStored = stored != nil

        // 1. Assemble known subscription groups
        var defs = googleGroupDefs(accounts: accounts, owners: sessionOwners(snapshots: snapshots, accounts: accounts))
        for (prov, title, key) in [("commandcode", "Command Code", "commandcode_api_key"), ("opendesign", "Open Design", "opendesign_control_key")] {
            defs.append(contentsOf: instanceGroupDefs(provider: prov, title: title, baseKey: key, snapshots: snapshots, storeSnapshot: storeSnapshot))
        }
        defs.append(GroupDef(id: "gcp", title: "Google Cloud", providers: ["gcp-monitoring", "gcp-billing"]))

        let owned = Set(defs.flatMap(\.providers))
        for p in providers where !owned.contains(p.name) {
            defs.append(GroupDef(id: p.name, title: p.title, providers: [p.name]))
        }

        // 2. Cards per group in default order
        let slottedProviders: Set<String> = ["antigravity", "commandcode", "opendesign"]
        var cardsByGroup: [String: [LayoutItem]] = [:]
        for d in defs {
            var list: [LayoutItem] = []
            for prov in d.providers {
                let mine = stableSort(snapshots.filter { q in
                    q.provider == prov && q.kind != "note" && (d.slot == 0 || !slottedProviders.contains(prov) || accountSlot(metric: q.metric) == d.slot)
                }) { rank(metricBase($0.metric)) < rank(metricBase($1.metric)) }
                for q in mine {
                    let key = "\(q.provider)/\(metricBase(q.metric))"
                    list.append(LayoutItem(
                        id: "\(q.provider)/\(q.metric)", label: itemLabels[key] ?? q.label,
                        provider: q.provider, metric: q.metric, hidden: !haveStored && defaultHidden.contains(key), account: q.account
                    ))
                }
            }
            cardsByGroup[d.id] = list
        }

        // 3. Group order: stored first, then remaining in default order
        let byID = Dictionary(uniqueKeysWithValues: defs.map { ($0.id, $0) })
        var order: [String] = []
        var storedGroup: [String: StoredGroup] = [:]
        for g in stored?.groups ?? [] where byID[g.id] != nil && storedGroup[g.id] == nil {
            order.append(g.id)
            storedGroup[g.id] = g
        }
        for (i, d) in defs.enumerated() where storedGroup[d.id] == nil {
            if d.slot > 1 || d.id == sessionGroupID {
                var at = order.count
                for j in stride(from: i - 1, through: 0, by: -1) {
                    guard defs[j].slot > 0 else { break }
                    if let pos = order.firstIndex(of: defs[j].id) {
                        at = pos + 1
                        break
                    }
                }
                order.insert(d.id, at: at)
            } else {
                order.append(d.id)
            }
        }

        // 4. Materialize final LayoutGroups (stripping large Base64 picture payloads)
        return order.compactMap { id -> LayoutGroup? in
            guard let d = byID[id] else { return nil }
            let sg = storedGroup[id]
            var group = LayoutGroup(
                id: d.id, title: d.title, providers: d.providers,
                hidden: sg?.hidden ?? false, items: orderedItems(cards: cardsByGroup[id] ?? [], stored: sg?.items ?? [])
            )
            if d.id == sessionGroupID {
                if let acc = d.providers.compactMap({ sessionAccount(provider: $0, in: storeSnapshot) }).first(where: { !$0.email.isEmpty }) {
                    group.email = acc.email
                    group.accountName = acc.name
                    group.hasPicture = !acc.picture.isEmpty
                    group.avatarSlotKey = acc.picture.isEmpty ? "" : AntigravityConstants.sessionAvatarSlot
                }
            } else if d.slot > 0 && d.id.hasPrefix("google") {
                if let acc = accounts.first(where: { $0.slot == d.slot }) {
                    group.slot = d.slot
                    group.email = acc.email
                    group.accountName = acc.name
                    group.hasPicture = !acc.picture.isEmpty
                    group.avatarSlotKey = acc.picture.isEmpty ? "" : String(d.slot)
                    (group.title, group.detail) = googleTitle(for: acc)
                }
            } else if d.slot > 0 {
                group.slot = d.slot
                group.accountName = group.items.first(where: { !$0.account.isEmpty })?.account ?? ""
                if group.accountName.isEmpty && d.slot > 1, let prov = d.providers.first {
                    group.accountName = storeSnapshot[InstanceRegistry.instanceNameKey(provider: prov, slot: d.slot)] ?? ""
                }
                group.detail = group.accountName
                if d.slot > 1 && !group.accountName.isEmpty { group.title = "\(d.title) · \(group.accountName)" }
            }
            return group
        }
    }

    // MARK: - Helpers

    private static func orderedItems(cards: [LayoutItem], stored: [StoredItem]) -> [LayoutItem] {
        let present = Dictionary(cards.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        var out: [LayoutItem] = []
        var used = Set<String>()
        for s in stored {
            guard var it = present[s.id], used.insert(s.id).inserted else { continue }
            it.hidden = s.hidden
            out.append(it)
        }
        for var it in cards where !used.contains(it.id) {
            it.hidden = defaultHidden.contains("\(it.provider)/\(metricBase(it.metric))")
            out.append(it)
        }
        return out
    }

    private static func instanceGroupDefs(
        provider: String, title: String, baseKey: String, snapshots: [QuotaSnapshot], storeSnapshot: [String: String]
    ) -> [GroupDef] {
        var slots: Set<Int> = [1]
        for q in snapshots where q.provider == provider { slots.insert(accountSlot(metric: q.metric)) }
        for slot in 2...InstanceRegistry.maxInstances {
            if !(storeSnapshot[InstanceRegistry.instanceKey(base: baseKey, slot: slot)] ?? "").isEmpty ||
               !(storeSnapshot[InstanceRegistry.instanceNameKey(provider: provider, slot: slot)] ?? "").isEmpty {
                slots.insert(slot)
            }
        }
        return (1...InstanceRegistry.maxInstances).filter { slots.contains($0) }.map { slot in
            GroupDef(id: slot == 1 ? provider : "\(provider)-\(slot)", title: title, providers: [provider], slot: slot)
        }
    }

    private static func sessionOwners(snapshots: [QuotaSnapshot], accounts: [QuotaAccount]) -> [String: Int] {
        Dictionary(uniqueKeysWithValues: sessionProviders.map { p in
            let email = snapshots.first(where: { $0.provider == p && !$0.account.isEmpty })?.account ?? ""
            guard !email.isEmpty else { return (p, 1) }
            let slot = accounts.first(where: { $0.duplicateOf == 0 && $0.email.caseInsensitiveCompare(email) == .orderedSame })?.slot ?? 0
            return (p, slot)
        })
    }

    private static func googleGroupDefs(accounts: [QuotaAccount], owners: [String: Int]) -> [GroupDef] {
        func providersFor(slot: Int) -> [String] { ["antigravity"] + sessionProviders.filter { owners[$0] == slot } }
        var defs = [GroupDef(id: "google", title: "Google AI", providers: providersFor(slot: 1), slot: 1)]
        var known: Set<Int> = [1]
        for a in accounts where a.slot > 1 {
            known.insert(a.slot)
            defs.append(GroupDef(id: "google-\(a.slot)", title: "Google AI", providers: providersFor(slot: a.slot), slot: a.slot))
        }
        defs = stableSort(defs) { $0.slot < $1.slot }
        let alone = sessionProviders.filter { !known.contains(owners[$0] ?? 1) }
        if !alone.isEmpty { defs.append(GroupDef(id: sessionGroupID, title: "Flow & Colab", providers: alone)) }
        return defs
    }

    private static func sessionAccount(provider: String, in storeSnapshot: [String: String]) -> QuotaAccount? {
        guard let raw = storeSnapshot[AntigravityConstants.sessionAccountKey(provider: provider)], !raw.isEmpty else { return nil }
        return (try? JSONCoding.decode(StoredIdentity.self, from: raw))?.account
    }

    public static func accountSlot(metric: String) -> Int {
        guard let idx = metric.lastIndex(of: "@"), let n = Int(metric[metric.index(after: idx)...]), n >= 2 else { return 1 }
        return n
    }

    public static func metricBase(_ metric: String) -> String {
        guard let idx = metric.lastIndex(of: "@"), Int(metric[metric.index(after: idx)...]) != nil else { return metric }
        return String(metric[..<idx])
    }

    private static func rank(_ metric: String) -> Int { metricOrder.firstIndex(of: metric) ?? metricOrder.count }

    public static func googleTitle(for account: QuotaAccount) -> (title: String, detail: String) {
        guard !account.tier.isEmpty else { return ("Google AI", "") }
        let lower = account.tier.lowercased()
        if lower.contains("ultra") { return ("Google AI Ultra", account.tier) }
        if lower.contains("pro") { return ("Google AI Pro", account.tier) }
        if lower.contains("free") { return ("Google AI Free", account.tier) }
        return ("Google AI", account.tier)
    }

    private static func stableSort<T>(_ input: [T], by less: (T, T) -> Bool) -> [T] {
        input.enumerated().sorted { a, b in
            if less(a.element, b.element) { return true }
            if less(b.element, a.element) { return false }
            return a.offset < b.offset
        }.map(\.element)
    }
}
