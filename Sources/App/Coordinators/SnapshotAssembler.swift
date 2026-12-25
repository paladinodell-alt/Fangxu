import Foundation
import IslandKit

/// 将四个领域 Coordinator 的只读状态统一拼装为投递给 IslandKit 的快照。
final class SnapshotAssembler {
    private let telemetry: TelemetryCoordinator
    private let usage: UsageCoordinator
    private let personal: PersonalCoordinator

    private let isoFormatter = ISO8601DateFormatter()
    private let dayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()
    private let targetFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy/MM/dd EEEE"
        return formatter
    }()

    init(
        telemetry: TelemetryCoordinator,
        usage: UsageCoordinator,
        personal: PersonalCoordinator
    ) {
        self.telemetry = telemetry
        self.usage = usage
        self.personal = personal
    }

    @MainActor func assembleHostSnapshot(now: Date = Date()) -> HostSnapshot {
        let raw = assemble(now: now)
        let codex = usage.latestCodexTokenSnapshot
        let collection = AgentCollectionPolicy.shared
        let codexEnabled = collection.isEnabled(.codex)
        let antigravityEnabled = collection.isEnabled(.antigravity)
        let codexUsage = codexEnabled ? usage.codexProfiles.currentUsage : nil
        var codexWindows: [HostQuotaWindow] = []
        if let codexUsage {
            codexWindows.append(HostQuotaWindow(kind: .weekly, remainingPercent: codexUsage.remainingPercent, resetsAt: codexUsage.resetsAt))
            if let remaining = codexUsage.fiveHourRemainingPercent {
                codexWindows.append(HostQuotaWindow(kind: .session, remainingPercent: remaining, resetsAt: codexUsage.fiveHourResetsAt))
            }
        }
        let codexStale = codexUsage?.isCurrent(at: now, refreshFailed: usage.codexProfiles.usageErrorText != nil) != true
        let resetCards: [HostResetCard] = (codexUsage?.availableResets ?? []).map {
            HostResetCard(type: $0.resetType, expiresAt: $0.expiresAt)
        }
        let reading = usage.antigravityQuota.weeklyReading
        var geminiWindows: [HostQuotaWindow] = []
        if antigravityEnabled, let fiveHour = usage.antigravityQuota.fiveHourReading, fiveHour.isUsable(at: now) {
            geminiWindows.append(HostQuotaWindow(kind: .session, remainingPercent: fiveHour.percent, resetsAt: fiveHour.resetsAt))
        }
        if antigravityEnabled, let reading, reading.isUsable(at: now) {
            geminiWindows.append(HostQuotaWindow(kind: .weekly, remainingPercent: reading.percent, resetsAt: reading.resetsAt))
        }
        let geminiStale = !antigravityEnabled || (reading.map {
            now.timeIntervalSince($0.readAt) > 600 || !$0.isUsable(at: now)
        } ?? usage.antigravityQuota.refreshFailed)
        let quota = usage.antigravityQuota
        let reminderInputs: [(AntigravityReminderWindow.Group, HostQuotaWindow.Kind, AntigravityOfficialQuota.WindowReading?)] = [
            (.claudeGPT, .session, quota.claudeFiveHourReading),
            (.claudeGPT, .weekly, quota.claudeWeeklyReading),
            (.gemini, .session, quota.fiveHourReading),
            (.gemini, .weekly, quota.weeklyReading),
        ]
        let reminderWindows = reminderInputs.compactMap { group, kind, reading -> AntigravityReminderWindow? in
            guard antigravityEnabled, let reading, !quota.refreshFailed,
                  quota.lastCompactOfficialRead == reading.readAt else { return nil }
            let row = AntigravityReminderWindow(group: group, kind: kind,
                remainingPercent: reading.percent, readAt: reading.readAt, resetsAt: reading.resetsAt)
            return row.isCurrent(at: now) ? row : nil
        }
        let cloud = raw["deepseek"] as? [String:Any]
        let digest = HostStoreDigest(
            codexStale: codexStale,
            codexCredentialGeneration: usage.codexProfiles.credentialGeneration,
            codexWindows: codexWindows,
            codexCreditsBalance: codexUsage?.creditsBalance.flatMap(Double.init),
            codexResetCount: codexUsage?.resetAvailableCount,
            codexResetCards: resetCards,
            geminiStale: geminiStale,
            geminiWindows: geminiWindows,
            antigravityReminderWindows: reminderWindows,
            deepSeekToday: cloud?["today"] as? Int64
        )
        _ = codex
        return HostSnapshot(storeDigest: digest, rawPayload: raw)
    }

    @MainActor func assemble(now: Date = Date()) -> [String: Any] {
        let codex = usage.latestCodexTokenSnapshot
        let geminiService = AntigravityTokenUsageService.shared
        let gemini = geminiService.snapshot
        let collection = AgentCollectionPolicy.shared
        let codexEnabled = collection.isEnabled(.codex)
        let antigravityEnabled = collection.isEnabled(.antigravity)
        let deepSeekEnabled = collection.isEnabled(.deepSeek)
        let codexLimited = !codexEnabled || collection.permit(.codex)?.earliestNewFile != nil
        let agLimited = !antigravityEnabled || collection.permit(.antigravity)?.earliestNewFile != nil
        let dshLimited = !deepSeekEnabled || collection.permit(.deepSeek)?.earliestNewFile != nil
        let currentDay = dayFormatter.string(from:now)
        let recordedCodex = usage.codexRecordedDays(now:now)
        let codexUsage = codexEnabled ? usage.codexProfiles.currentUsage : nil
        let date = isoFormatter
        func encoded(_ value: Any?) -> Any { value ?? NSNull() }
        func window(_ kind: String, _ remaining: Double, _ reset: Date?) -> [String: Any] {
            [
                "kind": kind,
                "label": kind == "weekly" ? "Weekly" : "5-hour",
                "remainingPercent": remaining,
                "usedPercent": 100 - remaining,
                "resetsAt": encoded(reset.map(date.string(from:)))
            ]
        }
        var windows: [[String: Any]] = []
        if let codexUsage {
            windows.append(window("weekly", codexUsage.remainingPercent, codexUsage.resetsAt))
            if let remaining = codexUsage.fiveHourRemainingPercent {
                windows.append(window("session", remaining, codexUsage.fiveHourResetsAt))
            }
        }
        let rateCutoff = now.timeIntervalSince1970 - 60
        let harness = usage.harnessUsage.flatMap { $0.count > 0 ? $0 : nil }
        let deepSeekToday = usage.harnessDayKey == currentDay && (!dshLimited || usage.harnessTodayRecorded) ? harness?.today : nil
        let deepSeekTotal = harness?.total
        var deepSeekModels: [String: Int64] = [:]
        if let deepSeekToday { deepSeekModels["DeepSeek Harness"] = deepSeekToday }
        let balance = deepSeekEnabled ? DeepSeekBalanceService.shared.cachedSnapshot : nil
        let quotaStore = usage.antigravityQuota
        var geminiWindows: [[String: Any]] = []
        // Claude/GPT 在前：贴边栏内外环取第一个同类窗口，默认显示用户常用的 Claude/GPT 额度。
        let groups: [(name: String, fiveHour: AntigravityOfficialQuota.WindowReading?, weekly: AntigravityOfficialQuota.WindowReading?)] = [
            ("Claude/GPT", quotaStore.claudeFiveHourReading, quotaStore.claudeWeeklyReading),
            ("Gemini", quotaStore.fiveHourReading, quotaStore.weeklyReading),
        ]
        for group in groups where antigravityEnabled {
            if let fiveHour = group.fiveHour, fiveHour.isUsable(at: now) {
                var row = window("session", fiveHour.percent, fiveHour.resetsAt)
                row["group"] = group.name
                row["readAt"] = date.string(from: fiveHour.readAt)
                row["compactVerified"] = quotaStore.lastCompactOfficialRead == fiveHour.readAt && !quotaStore.refreshFailed
                geminiWindows.append(row)
            }
            if let weekly = group.weekly, weekly.isUsable(at: now) {
                var row = window("weekly", weekly.percent, weekly.resetsAt)
                row["group"] = group.name
                row["readAt"] = date.string(from: weekly.readAt)
                row["compactVerified"] = quotaStore.lastCompactOfficialRead == weekly.readAt && !quotaStore.refreshFailed
                // A successfully parsed group has no five-hour reading only when
                // the provider explicitly disabled it after weekly exhaustion.
                // Keep this evidence on the weekly reading; never fabricate an
                // official five-hour sample or feed a synthetic 0 into alerts.
                row["sessionDisabled"] = group.fiveHour == nil && weekly.percent == 0 &&
                    weekly.sessionDisabled == true
                geminiWindows.append(row)
            }
        }
        let weeklyReadings = groups.compactMap(\.weekly)
        let geminiStale = !antigravityEnabled || quotaStore.refreshFailed || !weeklyReadings.contains {
            quotaStore.lastCompactOfficialRead == $0.readAt &&
            now.timeIntervalSince($0.readAt) <= 600 && $0.isUsable(at: now)
        }
        let rate = (codexEnabled ? codex?.recentTokensPerMinute : nil).flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        let outputRate = (codexEnabled ? codex?.recentOutputTokensPerMinute : nil).flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        let countdownDays = personal.remainingCountdownDays(now: now)
        let target = X100CountdownSettings.targetDate(now: now)
        let dateLabel = targetFormatter
        let countdown: [String: Any] = [
            "days": max(0, countdownDays),
            "elapsed": X100CountdownSettings.elapsedDays(now: now),
            "target": dateLabel.string(from: target),
            "cycleDays": X100CountdownSettings.cycleDays(now: now)
        ]
        let month = String(currentDay.prefix(7))
        let oldest = dayFormatter.string(from: Calendar.current.date(byAdding: .day, value: -6, to: now) ?? now)
        func usageDetails<Value>(days: [String: Value], metrics: [[String: Any]],
                                 tokens: (Value) -> Int64) -> [String: Any] {
            var recent: [String: Int64] = [:]
            var monthTotal: Int64?
            var invalidMonth = false
            for (day, value) in days where day <= currentDay {
                let inMonth = day.hasPrefix(month)
                let inTrend = day >= oldest
                guard inMonth || inTrend else { continue }
                let count = tokens(value)
                if inTrend && count >= 0 { recent[day] = count }
                if inMonth && !invalidMonth {
                    if let next = TokenCountMath.sum([monthTotal ?? 0, count]) { monthTotal = next }
                    else { monthTotal = nil; invalidMonth = true }
                }
            }
            return ["days": recent, "month": encoded(monthTotal), "today": currentDay, "metrics": metrics]
        }
        func metric(_ title: String, _ tokens: Int64?) -> [String: Any] {
            ["label": title, "tokens": encoded(tokens)]
        }
        var codexDetails = usageDetails(days: recordedCodex, metrics: [
            metric("累计 Token", codex?.historicalTotalTokens)], tokens: { $0 })
        var geminiDetails = usageDetails(days: gemini.dailyTotals, metrics: [
            metric("累计 Token", gemini.hasLocalData ? gemini.cumulativeTokens : nil)], tokens: \.totalTokens)
        codexDetails["model"] = codex?.latestModel
        geminiDetails["model"] = gemini.latestModelDisplayName
        let trackedDeepSeek = usage.deepSeekUsage
        let dshPermit = collection.permit(.deepSeek)
        let agLive = antigravityEnabled && (!agLimited || usage.antigravityLivePermit == collection.permit(.antigravity))
        let activeAt = trackedDeepSeek.flatMap { reading -> Date? in
            guard let dshPermit, reading.activeHarnessTask,
                  dshPermit.allowsEvent(at:reading.updatedAt) else { return nil }
            return reading.updatedAt
        }
        return [
            "weekEnd": currentDay,
            "codex": [
                "today": encoded(!codexLimited && codex?.todayMeasured != false
                    ? codex?.todayTotalTokens : recordedCodex[currentDay]),
                "collectionLimited": codexLimited,
                "active": codexEnabled ? codex?.activeTaskCount ?? 0 : 0,
                "stale": codexUsage?.isCurrent(at: now, refreshFailed: usage.codexProfiles.usageErrorText != nil) != true,
                "compactQuotaVerified": codexUsage?.isFiveHourCurrent(at: now, refreshFailed: usage.codexProfiles.usageErrorText != nil) == true,
                "updatedAt": encoded(codexUsage.map { date.string(from: $0.updatedAt) }),
                "plan": encoded(codexUsage?.planType),
                "windows": windows,
                "extras": [
                    "resetCount": encoded(codexUsage?.resetAvailableCount),
                    "resets": encoded(codexUsage?.availableResets?.map { reset in
                        ["type": reset.resetType, "expiresAt": encoded(reset.expiresAt.map(date.string(from:)))]
                    }),
                    "balance": encoded(codexUsage?.creditsBalance),
                    "unlimited": codexUsage?.creditsUnlimited == true
                ] as [String: Any],
                "tasks": codexEnabled ? codex?.activeTaskUsage ?? [] : [],
                "models": codexEnabled ? codex?.todayModels ?? [:] : [:],
                "analytics": codexDetails
            ] as [String: Any],
            "gemini": [
                "today": encoded(!agLimited && gemini.hasLocalData ? gemini.dailyTotals[currentDay]?.totalTokens ?? (gemini.todayTokens == 0 ? 0 : nil) : gemini.dailyTotals[currentDay]?.totalTokens),
                "collectionLimited": agLimited,
                "active": agLive ? gemini.activeTaskCount : 0,
                "windows": geminiWindows,
                "stale": geminiStale,
                "refreshFailed": antigravityEnabled && quotaStore.refreshFailed,
                "refreshing": antigravityEnabled && quotaStore.readInProgress,
                "compactQuotaVerified": antigravityEnabled && quotaStore.lastCompactOfficialRead != nil && !quotaStore.refreshFailed,
                "updatedAt": encoded(weeklyReadings.map(\.readAt).max().map { date.string(from: $0) }),
                "recentRateSamples": agLive ? gemini.recentRateSamples.filter { $0[0] > rateCutoff } : [],
                "recentOutputRateSamples": agLive ? gemini.recentOutputRateSamples.filter { $0[0] > rateCutoff } : [],
                "models": antigravityEnabled && gemini.dailyTotals[currentDay] != nil ? gemini.todayModels : [:],
                "analytics": geminiDetails
            ] as [String: Any],
            "deepseek": [
                "today": encoded(deepSeekToday),
                "collectionLimited": dshLimited,
                "total": encoded(deepSeekTotal),
                "models": deepSeekModels,
                "recentRateSamples": deepSeekEnabled ? usage.harnessRecent.filter { $0[0] > rateCutoff && dshPermit?.allowsEvent(at:Date(timeIntervalSince1970:$0[0])) == true } : [],
                "recentOutputRateSamples": deepSeekEnabled ? usage.harnessOutputRecent.filter { $0[0] > rateCutoff && dshPermit?.allowsEvent(at:Date(timeIntervalSince1970:$0[0])) == true } : [],
                "activeAt": encoded(activeAt.map(date.string(from:))),
                "balance": encoded(balance.flatMap { Double($0.totalBalance) }.flatMap { $0.isFinite ? $0 : nil }),
                "currency": encoded(balance?.currency),
                "updatedAt": encoded(balance.map { date.string(from: $0.fetchedAt) }),
                "stale": usage.deepSeekBalanceRefreshFailed
                    || (balance.map { now.timeIntervalSince($0.fetchedAt) >= 600 } ?? false),
            ] as [String: Any],
            "work": personal.workStatus(
                now: now,
                harnessActivity: usage.harnessActivity
            ),
            "notes": personal.notesStatus(now: now),
            "system": telemetry.systemStatusDictionary(),
            "rate": encoded(rate),
            "outputRate": encoded(outputRate),
            "outputRateSampledAt": encoded(codex?.outputRateSampledAt.map(date.string(from:))),
            "dayAppearance": AppTheme.isDay,
            "capsule": [
                "countdown": countdown,
            ] as [String: Any]
        ]
    }
}
