/// Typed in-process actions.
public enum DockCommand: Equatable, Sendable {
    case editCountdown, refreshOfficial
    case toggleTheme, openUsage
    case quotaRepair(QuotaRepairMode), prepareAntigravityQuotaSetup, prepareCodexQuotaSetup
}
