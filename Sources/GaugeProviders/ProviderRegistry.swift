import GaugeCore

public enum ProviderRegistry {
    public static func allProviders() -> [any QuotaProvider] {
        [
            AntigravityProvider(),
            GCPBillingProvider(),
            GCPMonitoringProvider(),
            ColabProvider(),
            GoogleFlowProvider(),
            CommandCodeProvider(),
            OpenDesignProvider(),
        ]
    }
}
