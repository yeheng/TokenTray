import Foundation

struct ModelPrice: Codable, Equatable {
    let standard: [UInt32?]
    let long: [UInt32?]?

    static let labels = ["未缓存输入", "缓存读取", "输出", "缓存写入", "缓存写入 · 1 小时"]
    var valid: Bool {
        [standard, long].compactMap { $0 }.allSatisfy {
            $0.count == Self.labels.count && $0.contains { $0 != nil }
        }
    }

    // One dollar per million tokens equals 10,000 ticks per token.
    static func display(_ ticks: UInt32?) -> String {
        guard let ticks else { return "" }
        return NSDecimalNumber(decimal: Decimal(Int(ticks)) / 10000).stringValue
    }

    static func parse(_ fields: [String]) -> [UInt32?]? {
        var rates = [UInt32?]()
        for field in fields {
            let text = field.trimmingCharacters(in: .whitespaces)
            if text.isEmpty { rates.append(nil); continue }
            guard text.utf8.count <= 16, text.range(of: #"^(?:[0-9]+(?:\.[0-9]{0,4})?|\.[0-9]{1,4})\z"#, options: .regularExpression) != nil,
                  let amount = Decimal(string: text, locale: Locale(identifier: "en_US_POSIX")),
                  amount >= 0, amount * 10000 <= Decimal(Int(UInt32.max)) else { return nil }
            rates.append(NSDecimalNumber(decimal: amount * 10000).uint32Value)
        }
        return rates
    }
}
