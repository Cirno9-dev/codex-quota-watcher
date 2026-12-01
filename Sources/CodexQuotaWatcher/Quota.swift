import Foundation

struct RateWindow: Decodable {
    let usedPercent: Int
    let windowDurationMins: Int?
    let resetsAt: TimeInterval?

    var remaining: Int { 100 - min(100, max(0, usedPercent)) }

    func title(fallback: String) -> String {
        guard let minutes = windowDurationMins, minutes > 0 else { return fallback }
        if minutes == 10_080 { return "每周额度" }
        if minutes.isMultiple(of: 1440) { return "\(minutes / 1440) 天额度" }
        if minutes.isMultiple(of: 60) { return "\(minutes / 60) 小时额度" }
        return "\(minutes) 分钟额度"
    }
}

struct Limits: Decodable {
    let primary: RateWindow?
    let secondary: RateWindow?
}

struct ResetCredits: Decodable {
    struct Card: Decodable {
        let title: String?
        let expiresAt: TimeInterval?
    }

    let availableCount: Int
    let credits: [Card]?
}

struct UsageResponse: Decodable {
    let rateLimits: Limits
    let rateLimitsByLimitId: [String: Limits]?
    let rateLimitResetCredits: ResetCredits?

    var windows: [QuotaWindow] {
        let limits = rateLimitsByLimitId?["codex"] ?? rateLimits
        return [(limits.primary, "主周期额度"), (limits.secondary, "次周期额度")].compactMap { value, fallback in
            guard let value else { return nil }
            return QuotaWindow(title: value.title(fallback: fallback), remaining: value.remaining,
                               reset: value.resetsAt.map { Date(timeIntervalSince1970: $0) },
                               period: value.windowDurationMins.flatMap(QuotaPeriod.init(rawValue:)))
        }
    }
}

struct QuotaWindow {
    let title: String
    let remaining: Int
    let reset: Date?
    var period: QuotaPeriod? = nil
}

struct Snapshot {
    let windows: [QuotaWindow]
    let resetCredits: ResetCredits?
    let date: Date
    var accountKey: String? = nil

    var limitingWindow: QuotaWindow? { windows.min { $0.remaining < $1.remaining } }
}

enum WatcherError: LocalizedError {
    case cliMissing, signedOut, unsupportedAccount, incompatible, unavailable, timedOut, disconnected

    var errorDescription: String? {
        switch self {
        case .cliMissing: return "未找到 Codex CLI"
        case .signedOut: return "请先登录 Codex"
        case .unsupportedAccount: return "请使用 ChatGPT 账号登录 Codex"
        case .incompatible: return "当前 Codex CLI 的额度接口不兼容"
        case .unavailable: return "暂时无法读取额度"
        case .timedOut: return "读取额度超时"
        case .disconnected: return "Codex 连接已中断"
        }
    }

    var clearsSnapshot: Bool {
        self == .signedOut || self == .unsupportedAccount
    }
}
