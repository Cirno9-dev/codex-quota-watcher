import Foundation
import Testing
@testable import CodexQuotaWatcher

private func snapshot(_ fiveHours: Int?, _ week: Int?, account: String? = "account-a") -> Snapshot {
    let windows = zip(QuotaPeriod.allCases, [fiveHours, week]).compactMap { period, value in
        value.map { QuotaWindow(title: period.title, remaining: $0, reset: nil, period: period) }
    }
    return Snapshot(windows: windows, resetCredits: nil, date: Date(), accountKey: account)
}

@Test func thresholdsCrossRecoverAndRearmIndependently() throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let alerts = QuotaAlerts(defaults: defaults)
    alerts.setThreshold(20, for: .week)
    #expect(alerts.observe(snapshot(15, 25)).isEmpty)
    let first = alerts.observe(snapshot(10, 20))
    #expect(first.map(\.period) == [.fiveHours, .week])
    #expect(first.map(\.isLow) == [true, true])
    first.forEach(alerts.accepted)
    #expect(alerts.observe(snapshot(nil, 0)).isEmpty)
    let restarted = QuotaAlerts(defaults: defaults)
    #expect(restarted.threshold(for: .week) == 20)
    #expect(restarted.observe(snapshot(3, 5)).isEmpty)
    let recovery = try #require(restarted.observe(snapshot(11, 20)).first)
    #expect(recovery.period == .fiveHours && !recovery.isLow)
    restarted.accepted(recovery)
    #expect(restarted.observe(snapshot(80, 15)).isEmpty)
    #expect(restarted.observe(snapshot(8, 10)).map(\.period) == [.fiveHours])
    #expect(restarted.observe(snapshot(90, 90, account: "account-b")).isEmpty)
}

@Test func thresholdChangesAndMissingReadingsDoNotCreateRecoveryAlerts() throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let alerts = QuotaAlerts(defaults: defaults)
    let original = try #require(alerts.observe(snapshot(9, nil)).first)
    alerts.accepted(original)
    alerts.setThreshold(5, for: .fiveHours)
    #expect(alerts.observe(snapshot(9, nil)).isEmpty)
    #expect(alerts.observe(snapshot(4, nil)).count == 1)
    alerts.setThreshold(0, for: .fiveHours)
    #expect(alerts.observe(snapshot(0, nil)).isEmpty)
    #expect(alerts.observe(snapshot(100, nil)).isEmpty)
    let weekly = try #require(alerts.observe(snapshot(nil, 0)).first)
    let restarted = QuotaAlerts(defaults: defaults)
    #expect(restarted.observe(snapshot(nil, 0)).count == 1)
    alerts.accepted(weekly)
    #expect(QuotaAlerts(defaults: defaults).observe(snapshot(nil, 0)).isEmpty)
}
