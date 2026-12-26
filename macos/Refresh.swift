import Foundation

struct RefreshHistory {
    private var last: Date?
    private var failures = 0
    private(set) var retry: Date?
    private var limited = false

    mutating func record(_ status: String, at date: Date, cadence: TimeInterval, retryAt: Int64? = nil) {
        guard date != last else { return }
        last = date
        limited = status == "rate_limited"
        guard ["rate_limited", "network_error", "timeout"].contains(status) else {
            failures = 0
            retry = nil
            return
        }
        failures = min(8, failures + 1)
        if let retryAt {
            retry = Date(timeIntervalSince1970: Double(retryAt) / 1000)
        } else {
            let delay = cadence * Double(1 << failures) * Double.random(in: 0.9...1.1)
            retry = date.addingTimeInterval(min(1800, delay))
        }
    }

    func due(at now: Date, cadence: TimeInterval, force: Bool) -> Bool {
        if force { return !limited || now >= (retry ?? .distantPast) }
        return now >= next(cadence: cadence)
    }

    func next(cadence: TimeInterval) -> Date {
        max(last?.addingTimeInterval(cadence) ?? .distantPast, retry ?? .distantPast)
    }
}
