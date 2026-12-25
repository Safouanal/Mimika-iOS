import Foundation

enum LangCode: String, CaseIterable, Codable, Identifiable {
    case fr, en, de, es, it
    var id: String { rawValue }
    var nativeName: String {
        switch self {
        case .fr: "Français"
        case .en: "English"
        case .de: "Deutsch"
        case .es: "Español"
        case .it: "Italiano"
        }
    }

    func displayName(in ui: LangCode) -> String {
        switch (ui, self) {
        case (.fr, .fr): "Français"
        case (.fr, .en): "Anglais"
        case (.fr, .de): "Allemand"
        case (.fr, .es): "Espagnol"
        case (.fr, .it): "Italien"
        case (.en, .fr): "French"
        case (.en, .en): "English"
        case (.en, .de): "German"
        case (.en, .es): "Spanish"
        case (.en, .it): "Italian"
        case (.de, .fr): "Französisch"
        case (.de, .en): "Englisch"
        case (.de, .de): "Deutsch"
        case (.de, .es): "Spanisch"
        case (.de, .it): "Italienisch"
        case (.es, .fr): "Francés"
        case (.es, .en): "Inglés"
        case (.es, .de): "Alemán"
        case (.es, .es): "Español"
        case (.es, .it): "Italiano"
        case (.it, .fr): "Francese"
        case (.it, .en): "Inglese"
        case (.it, .de): "Tedesco"
        case (.it, .es): "Spagnolo"
        case (.it, .it): "Italiano"
        }
    }

    var name: String { displayName(in: L10n.language) }
    var localeIdentifier: String {
        switch self {
        case .fr: "fr-FR"
        case .en: "en-US"
        case .de: "de-DE"
        case .es: "es-ES"
        case .it: "it-IT"
        }
    }
}

enum Destination: Codable, Equatable, Hashable {
    case original
    case language(LangCode)
}

struct Segment: Identifiable, Codable, Equatable {
    var id: UUID
    var language: LangCode
    var share: Int
    var forceSource: Bool
    var destination: Destination
    var text: String

    func effectiveDestination() -> Destination {
        forceSource ? .language(language) : destination
    }
}

struct Draft: Codable, Equatable {
    var fileName: String
    var duration: Double
    var byteCount: Int64
    var width: Int
    var height: Int
    var segments: [Segment]
    var wantsAudioOnly: Bool
    var consent: Bool
    var profileLabel: String
}

enum Quota {
    static let freeDailySourceSeconds: Double = 10 * 60
    static let chargesWhileUnrendered = false
    static let paidProductID: String? = nil
    static var paidPlanConfigured: Bool { paidProductID != nil }
}

struct Usage: Codable, Equatable {
    var day: String
    var seconds: Double
}

enum PlanLogic {
    static func dayKey(_ date: Date, calendar: Calendar = .current) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    static func remaining(usage: Usage, now: Date, limit: Double = Quota.freeDailySourceSeconds) -> Double {
        let used = usage.day == dayKey(now) ? usage.seconds : 0
        return max(0, limit - used)
    }

    static func allows(duration: Double, usage: Usage, now: Date) -> Bool {
        duration <= remaining(usage: usage, now: now) + 0.01
    }

    static func charge(_ usage: Usage, seconds: Double, now: Date) -> Usage {
        let day = dayKey(now)
        let used = usage.day == day ? usage.seconds : 0
        return Usage(day: day, seconds: max(0, used + seconds))
    }

    static func rebalance(_ shares: [Int], index: Int, next: Int) -> [Int] {
        guard !shares.isEmpty else { return [] }
        if shares.count == 1 { return [100] }
        let clamped = min(100, max(0, next))
        let others = shares.indices.filter { $0 != index }
        let scaled = rescale(others.map { shares[$0] }, target: 100 - clamped)
        var out = shares
        out[index] = clamped
        for (offset, source) in others.enumerated() {
            out[source] = scaled[offset]
        }
        return out
    }

    static func rescale(_ shares: [Int], target: Int = 100) -> [Int] {
        guard !shares.isEmpty else { return [] }
        if target <= 0 { return shares.map { _ in 0 } }
        let sum = shares.reduce(0, +)
        if sum <= 0 {
            let base = target / shares.count
            var out = Array(repeating: base, count: shares.count)
            var left = target - base * shares.count
            var i = 0
            while left > 0 {
                out[i] += 1
                left -= 1
                i += 1
            }
            return out
        }
        let raw = shares.map { Double($0) / Double(sum) * Double(target) }
        var floored = raw.map { Int($0) }
        var left = target - floored.reduce(0, +)
        let order = raw.enumerated().sorted { lhs, rhs in
            (lhs.element - Double(Int(lhs.element))) > (rhs.element - Double(Int(rhs.element)))
        }
        var cursor = 0
        while left > 0 && !order.isEmpty {
            floored[order[cursor % order.count].offset] += 1
            left -= 1
            cursor += 1
        }
        return floored
    }

    static func neededLanguages(_ segments: [Segment]) -> Set<LangCode> {
        var needed = Set<LangCode>()
        for segment in segments {
            needed.insert(segment.language)
            if case .language(let code) = segment.effectiveDestination() {
                needed.insert(code)
            }
        }
        return needed
    }

    enum Issue: Equatable, Hashable {
        case consent
        case segments
        case shares
        case quota
        case pack(LangCode)
    }

    static func issues(draft: Draft, packs: Set<LangCode>, usage: Usage, now: Date) -> [Issue] {
        var issues: [Issue] = []
        if !draft.consent { issues.append(.consent) }
        if draft.segments.isEmpty { issues.append(.segments) }
        if !draft.segments.isEmpty && draft.segments.reduce(0, { $0 + $1.share }) != 100 {
            issues.append(.shares)
        }
        for code in neededLanguages(draft.segments) where !packs.contains(code) {
            issues.append(.pack(code))
        }
        if !allows(duration: draft.duration, usage: usage, now: now) {
            issues.append(.quota)
        }
        return issues
    }

    static func uncalibratedEstimate(_ duration: Double) -> String {
        return L10n.f("duration.estimate", L10n.language, [formatDuration(duration)])
    }

    static func formatDuration(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return L10n.t("duration.unknown") }
        let total = Int(seconds.rounded())
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 { return "\(h) h \(m) min" }
        if m > 0 { return "\(m) min \(String(format: "%02d", s)) s" }
        return "\(s) s"
    }

    static func formatBytes(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }
}
