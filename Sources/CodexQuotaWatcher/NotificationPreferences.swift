import Foundation

enum NotificationKind: String, CaseIterable {
    case approval, answer, completed, failed, lowQuota, quotaRecovery

    var label: String {
        switch self {
        case .approval: return "等待审批"
        case .answer: return "需要回答"
        case .completed: return "任务完成"
        case .failed: return "任务失败"
        case .lowQuota: return "低额度"
        case .quotaRecovery: return "额度恢复"
        }
    }
}

struct NotificationPreferences {
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    func isEnabled(_ kind: NotificationKind) -> Bool {
        defaults.object(forKey: "notifications.enabled.\(kind.rawValue)") as? Bool ?? true
    }

    func setEnabled(_ enabled: Bool, for kind: NotificationKind) {
        defaults.set(enabled, forKey: "notifications.enabled.\(kind.rawValue)")
    }
}
