import Foundation
import UserNotifications

enum QuotaPeriod: Int, CaseIterable {
    case fiveHours = 300
    case week = 10_080

    var title: String { self == .fiveHours ? "5 小时额度" : "每周额度" }
}

struct QuotaAlert {
    let id = UUID()
    let period: QuotaPeriod
    let remaining: Int
    let isLow: Bool

    var kind: NotificationKind { isLow ? .lowQuota : .quotaRecovery }

    var request: UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = isLow ? "\(period.title)偏低" : "\(period.title)已恢复"
        content.body = "当前剩余 \(remaining)%"
        content.sound = .default
        return UNNotificationRequest(identifier: "quota/\(id)", content: content, trigger: nil)
    }
}

/// Track observed crossings separately from alerts delivered or muted by preference.
final class QuotaAlerts {
    static let thresholdRange = 0...100
    private let defaults: UserDefaults
    private var account: String?
    private var low: Set<QuotaPeriod> = []
    private var outstanding: [QuotaPeriod: UUID] = [:]

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    func threshold(for period: QuotaPeriod) -> Int {
        guard let value = defaults.object(forKey: "quotaThreshold.\(period.rawValue)") as? Int,
              Self.thresholdRange.contains(value) else { return 10 }
        return value
    }

    func setThreshold(_ value: Int, for period: QuotaPeriod) {
        guard Self.thresholdRange.contains(value), value != threshold(for: period) else { return }
        defaults.set(value, forKey: "quotaThreshold.\(period.rawValue)")
        low.remove(period)
        outstanding[period] = nil
        if let key = stateKey(for: period) { defaults.removeObject(forKey: key) }
    }

    private func stateKey(for period: QuotaPeriod) -> String? {
        account.map { "quotaLow.\($0).\(period.rawValue)" }
    }

    func resetAccount() {
        account = nil
        low.removeAll()
        outstanding.removeAll()
    }

    func observe(_ snapshot: Snapshot) -> [QuotaAlert] {
        if account != snapshot.accountKey {
            resetAccount()
            account = snapshot.accountKey
            for period in QuotaPeriod.allCases {
                if let key = stateKey(for: period), let previous = defaults.object(forKey: key) as? Int,
                   previous > 0, previous == threshold(for: period) { low.insert(period) }
            }
        }
        var alerts: [QuotaAlert] = []
        for window in snapshot.windows {
            guard let period = window.period else { continue }
            let threshold = threshold(for: period)
            guard threshold > 0 else { continue }
            let isLow = window.remaining <= threshold
            guard low.contains(period) != isLow else { continue }
            if isLow { low.insert(period) } else { low.remove(period) }
            let alert = QuotaAlert(period: period, remaining: window.remaining, isLow: isLow)
            outstanding[period] = alert.id
            alerts.append(alert)
        }
        return alerts
    }

    func isCurrent(_ alert: QuotaAlert) -> Bool { outstanding[alert.period] == alert.id }

    func handled(_ alert: QuotaAlert) {
        guard isCurrent(alert) else { return }
        outstanding[alert.period] = nil
        guard let key = stateKey(for: alert.period) else { return }
        if alert.isLow { defaults.set(threshold(for: alert.period), forKey: key) }
        else { defaults.removeObject(forKey: key) }
    }
}
