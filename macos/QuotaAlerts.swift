import Foundation
import UserNotifications

struct QuotaAlerts: Codable, Equatable {
    enum Threshold: Int, Codable, CaseIterable {
        case off = 0, warning = 70, critical = 90
        var label: String { self == .off ? "关闭" : "已用 \(rawValue)%" }
    }

    private struct Mark: Codable, Equatable {
        let observed: Date
        let reset: Date?
        let reached: Bool
    }

    let threshold: Threshold
    private var marks: [Tray.MenuPin: Mark] = [:]

    init(_ threshold: Threshold = .off) { self.threshold = threshold }

    mutating func forget(_ item: String) {
        marks = marks.filter { $0.key.item != item }
    }

    mutating func crossed(_ key: Tray.MenuPin, used: Double, observed: Date,
                          reset: Date?, now: Date) -> Bool {
        guard threshold != .off, used.isFinite, used >= 0, observed <= now else { return false }
        if let reset, reset <= now { return false }
        var previous = marks[key]
        if let last = previous, last.observed >= observed { return false }
        if let deadline = previous?.reset, observed >= deadline { previous = nil }

        let above = used >= Double(threshold.rawValue)
        // Keep the latch through corrections. Without a reset time, rearm on a lower reading.
        let deadline = reset ?? previous?.reset
        let reached = above || (deadline != nil && previous?.reached == true)
        marks[key] = Mark(observed: observed, reset: deadline, reached: reached)
        return above && previous?.reached == false
    }
}

extension Tray: UNUserNotificationCenterDelegate {
    func setAlertThreshold(_ threshold: QuotaAlerts.Threshold) {
        guard !requestingAlerts else { return }
        alertProblem = nil
        if threshold == .off {
            alerts = QuotaAlerts()
            return
        }
        guard threshold != alerts.threshold else { return }
        requestingAlerts = true
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { granted, error in
            DispatchQueue.main.async {
                self.finishAlertAuthorization(threshold, granted: granted, error: error)
            }
        }
    }

    func finishAlertAuthorization(_ threshold: QuotaAlerts.Threshold, granted: Bool, error: Error?) {
        requestingAlerts = false
        guard error == nil else {
            alertProblem = "无法申请通知权限，请重试"
            return
        }
        guard granted else { alertsDenied(); return }
        alerts = QuotaAlerts(threshold)
        checkAlerts()
    }

    private func alertsDenied() {
        alerts = QuotaAlerts()
        alertProblem = "额度提醒已关闭。请在「系统设置 → 通知」中允许 TokenTray 发送通知后重新开启。"
    }

    func verifyAlertPermission() {
        guard alerts.threshold != .off else { return }
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            guard [.denied, .notDetermined].contains(settings.authorizationStatus) else { return }
            DispatchQueue.main.async {
                if self.alerts.threshold != .off && !self.requestingAlerts { self.alertsDenied() }
            }
        }
    }

    func forgetAlerts(for item: String) {
        guard alerts.threshold != .off else { return }
        alerts.forget(item)
    }

    func alertRequests(at now: Date) -> [UNNotificationRequest] {
        guard alerts.threshold != .off else { return [] }
        var next = alerts
        var requests = [UNNotificationRequest]()
        for item in overviewItems {
            func record(_ id: String, _ title: String, _ used: Double, _ observed: Date, _ reset: Date?) {
                let key = MenuPin(item: item.id, window: id)
                guard next.crossed(key, used: used, observed: observed, reset: reset, now: now) else { return }
                let content = UNMutableNotificationContent()
                content.title = title
                content.body = "已用 " + used.formatted(.number.precision(.fractionLength(0...1))) + "%"
                if let reset { content.body += "，" + QuotaMeter.resetText(reset) }
                content.userInfo = ["item": item.id]
                requests.append(.init(identifier: UUID().uuidString, content: content, trigger: nil))
            }
            switch item {
            case .profile(let profile):
                guard !profile.expired, let reply = subscriptions[profile.id], reply.status == "ok",
                      !reply.isStale(at: now), let observed = reply.observed else { continue }
                for window in reply.windows ?? [] {
                    record(window.id, profile.provider.name + " · " + window.title, window.used,
                           observed, window.reset.map(Date.init(timeIntervalSince1970:)))
                }
            case .source(let source):
                guard source.health == "ok", !source.fetching, let snapshot else { continue }
                for row in snapshot.dashboard.widgets where row.source == source.id && row.state == "ok" {
                    guard let balance = source.balances.first(where: { $0.id == row.balance }),
                          let used = balance.measure?.pct, let stamp = balance.observedAt,
                          let age = source.staleAfterMs, now.timeIntervalSince1970 * 1000 - Double(stamp) <= Double(age)
                    else { continue }
                    record(row.balance, source.label + " · " + row.title, used,
                           Date(timeIntervalSince1970: Double(stamp) / 1000),
                           balance.resetsAt.map { Date(timeIntervalSince1970: Double($0) / 1000) })
                }
            }
        }
        if next != alerts { alerts = next }
        return requests
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list])
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping () -> Void) {
        if response.actionIdentifier == UNNotificationDefaultActionIdentifier,
           let item = response.notification.request.content.userInfo["item"] as? String {
            DispatchQueue.main.async { self.showAlertTarget(item) }
        }
        completionHandler()
    }
}

enum QuotaMeter {
    static func remaining(_ used: Double) -> Double { min(100, max(0, 100 - used)) }

    static func remainingText(_ used: Double) -> String {
        let value = remaining(used)
        if value > 0 && value < 0.1 { return "<0.1%" }
        return value.formatted(.number.precision(.fractionLength(0...1))) + "%"
    }

    static func resetText(_ date: Date) -> String {
        let calendar = Calendar.current
        let day = calendar.isDateInToday(date) ? "今天" : calendar.isDateInTomorrow(date) ? "明天" :
            date.formatted(.dateTime.month(.twoDigits).day(.twoDigits))
        return day + " " + date.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits)) + " 重置"
    }
}
