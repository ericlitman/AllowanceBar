import Foundation

struct SubscriptionRenewal: Codable, Equatable, Sendable {
    enum Platform: String, Codable, CaseIterable, Sendable {
        case chatgpt, apple, google, other

        var displayName: String {
            switch self {
            case .chatgpt: return L("ChatGPT")
            case .apple: return L("Apple")
            case .google: return L("Google Play")
            case .other: return L("Other")
            }
        }
    }

    var anchorDate: Date
    var platform: Platform
    var confirmedAt: Date?
    var remindDaysBefore: Int
}

extension SubscriptionRenewal {
    nonisolated func nextRenewal(after now: Date, calendar: Calendar = .current) -> Date {
        let anchorDay = calendar.startOfDay(for: anchorDate)
        let nowDay = calendar.startOfDay(for: now)

        if anchorDay >= nowDay {
            return anchorDate
        }

        var monthsToAdd = 1
        while let candidate = calendar.date(byAdding: .month, value: monthsToAdd, to: anchorDate) {
            if calendar.startOfDay(for: candidate) >= nowDay {
                return candidate
            }
            monthsToAdd += 1
        }
        return anchorDate
    }

    nonisolated func daysUntilRenewal(from now: Date, calendar: Calendar = .current) -> Int {
        let renewal = nextRenewal(after: now, calendar: calendar)
        let startNow = calendar.startOfDay(for: now)
        let startRenewal = calendar.startOfDay(for: renewal)
        return calendar.dateComponents([.day], from: startNow, to: startRenewal).day ?? 0
    }

    func overridesAutomaticRenewal(at now: Date) -> Bool {
        platform != .chatgpt && !needsReconfirmation(at: now)
    }

    nonisolated var needsReconfirmation: Bool {
        needsReconfirmation(at: .now)
    }

    nonisolated private func needsReconfirmation(at now: Date) -> Bool {
        guard let confirmedAt else { return true }
        let cutoff = now.addingTimeInterval(-90 * 24 * 3600)
        return confirmedAt < cutoff
    }

    nonisolated func reminderDate(for renewal: Date, calendar: Calendar = .current) -> Date? {
        guard remindDaysBefore > 0 else { return nil }
        guard let reminderDay = calendar.date(byAdding: .day, value: -remindDaysBefore, to: renewal) else {
            return nil
        }
        var components = calendar.dateComponents([.year, .month, .day], from: reminderDay)
        components.hour = 9
        components.minute = 0
        components.second = 0
        return calendar.date(from: components)
    }
}

extension SubscriptionRenewalInfo: Decodable {
    private enum Keys: String, CodingKey {
        case entitlement, has_active_subscription, renews_at, expires_at, cancels_at, billing_period
        case active_until, will_renew
    }

    init(from decoder: Decoder) throws {
        let top = try decoder.container(keyedBy: Keys.self)
        func date(_ fields: KeyedDecodingContainer<Keys>, _ key: Keys) -> Date? {
            if let raw = try? fields.decode(String.self, forKey: key) {
                return ISO8601DateFormatter.flexible.date(from: raw) ?? ISO8601DateFormatter.plain.date(from: raw)
            }
            return (try? fields.decode(Double.self, forKey: key)).map(Date.init(timeIntervalSince1970:))
        }
        if let details = try? top.nestedContainer(keyedBy: Keys.self, forKey: .entitlement) {
            if (try? details.decode(Bool.self, forKey: .has_active_subscription)) == false { return }
            renewsAt = date(details, .renews_at)
            expiresAt = date(details, .expires_at)
            cancelsAt = date(details, .cancels_at)
            billingPeriod = try? details.decode(String.self, forKey: .billing_period)
        }
        if renewsAt == nil && expiresAt == nil && cancelsAt == nil {
            guard let until = date(top, .active_until),
                  let willRenew = try? top.decode(Bool.self, forKey: .will_renew) else {
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                        debugDescription: "Missing subscription date or renewal status"))
            }
            expiresAt = until
            if willRenew { renewsAt = until }
        }
    }
}

extension SubscriptionRenewalInfo {
    private enum BillingEvent {
        case cancellation(Date)
        case renewal(Date)
        case expiry(Date)
    }

    private func upcomingBillingEvent(after now: Date) -> BillingEvent? {
        if let cancelsAt, cancelsAt > now { return .cancellation(cancelsAt) }
        if let renewsAt, renewsAt > now { return .renewal(renewsAt) }
        if renewsAt == nil, let expiresAt, expiresAt > now { return .expiry(expiresAt) }
        return nil
    }

    static func effectiveRenewalDate(
        auto: Self?,
        manual: SubscriptionRenewal,
        now: Date = .now,
        calendar: Calendar = .current
    ) -> Date? {
        if !manual.overridesAutomaticRenewal(at: now), let event = auto?.upcomingBillingEvent(after: now) {
            if case .renewal(let date) = event { return date }
            return nil
        }
        return manual.nextRenewal(after: now, calendar: calendar)
    }

    static func hoverText(auto: Self?, manual: SubscriptionRenewal?, now: Date = .now) -> String? {
        func label(_ format: String, _ date: Date) -> String {
            String(format: format, date.formatted(date: .abbreviated, time: .omitted))
        }
        if let manual, manual.overridesAutomaticRenewal(at: now) {
            return label(L("Renews %@"), manual.nextRenewal(after: now))
        }
        switch auto?.upcomingBillingEvent(after: now) {
        case .cancellation(let date):
            return label(L("Cancels %@"), date)
        case .renewal(let date):
            let period: String?
            switch auto?.billingPeriod?.lowercased() {
            case "monthly": period = L("Monthly")
            case "annual", "annually", "yearly": period = L("Yearly")
            default: period = auto?.billingPeriod
            }
            return [label(L("Renews %@"), date), period].compactMap { $0 }.joined(separator: " · ")
        case .expiry(let date):
            return label(L("Expires %@"), date)
        case nil:
            return manual.map { label(L("Renews %@"), $0.nextRenewal(after: now)) }
        }
    }
}
