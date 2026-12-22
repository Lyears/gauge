import GaugeCore

public enum ProviderRegistry {
    public static func allProviders() -> [any QuotaProvider] {
        [
            AntigravityProvider(),
            ColabProvider(),
            GCPBillingProvider(),
            GCPMonitoringProvider(),
        ]
    }
}
