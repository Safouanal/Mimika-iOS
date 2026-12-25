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
    var speaker: String
    var start: Double
    var end: Double

    init(
        id: UUID,
        language: LangCode,
        share: Int,
        forceSource: Bool,
        destination: Destination,
        text: String,
        speaker: String = "",
        start: Double = 0,
        end: Double = 0
    ) {
        self.id = id
        self.language = language
        self.share = share
        self.forceSource = forceSource
        self.destination = destination
        self.text = text
        self.speaker = speaker
        self.start = start
        self.end = end
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        language = try container.decode(LangCode.self, forKey: .language)
        share = try container.decode(Int.self, forKey: .share)
        forceSource = try container.decode(Bool.self, forKey: .forceSource)
        destination = try container.decode(Destination.self, forKey: .destination)
        text = try container.decode(String.self, forKey: .text)
        speaker = try container.decodeIfPresent(String.self, forKey: .speaker) ?? ""
        start = try container.decodeIfPresent(Double.self, forKey: .start) ?? 0
        end = try container.decodeIfPresent(Double.self, forKey: .end) ?? 0
    }

    func effectiveDestination() -> Destination {
        forceSource ? .language(language) : destination
    }

    private enum CodingKeys: String, CodingKey {
        case id, language, share, forceSource, destination, text, speaker, start, end
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(language, forKey: .language)
        try container.encode(share, forKey: .share)
        try container.encode(forceSource, forKey: .forceSource)
        try container.encode(destination, forKey: .destination)
        try container.encode(text, forKey: .text)
        try container.encode(speaker, forKey: .speaker)
        try container.encode(start, forKey: .start)
        try container.encode(end, forKey: .end)
    }
}

struct SpeechTurn: Codable, Equatable, Sendable {
    var speaker: String
    var start: Double
    var end: Double
}

struct Draft: Codable, Equatable {
    var fileName: String
    var duration: Double
    var byteCount: Int64
    var width: Int
    var height: Int
    var segments: [Segment]
    var turns: [SpeechTurn]
    var wantsAudioOnly: Bool
    var consent: Bool
    var profileLabel: String

    init(
        fileName: String,
        duration: Double,
        byteCount: Int64,
        width: Int,
        height: Int,
        segments: [Segment],
        turns: [SpeechTurn] = [],
        wantsAudioOnly: Bool,
        consent: Bool,
        profileLabel: String
    ) {
        self.fileName = fileName
        self.duration = duration
        self.byteCount = byteCount
        self.width = width
        self.height = height
        self.segments = segments
        self.turns = turns
        self.wantsAudioOnly = wantsAudioOnly
        self.consent = consent
        self.profileLabel = profileLabel
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        fileName = try container.decode(String.self, forKey: .fileName)
        duration = try container.decode(Double.self, forKey: .duration)
        byteCount = try container.decode(Int64.self, forKey: .byteCount)
        width = try container.decode(Int.self, forKey: .width)
        height = try container.decode(Int.self, forKey: .height)
        segments = try container.decode([Segment].self, forKey: .segments)
        turns = try container.decodeIfPresent([SpeechTurn].self, forKey: .turns) ?? []
        wantsAudioOnly = try container.decode(Bool.self, forKey: .wantsAudioOnly)
        consent = try container.decode(Bool.self, forKey: .consent)
        profileLabel = try container.decode(String.self, forKey: .profileLabel)
    }

    private enum CodingKeys: String, CodingKey {
        case fileName, duration, byteCount, width, height, segments, turns, wantsAudioOnly, consent, profileLabel
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(fileName, forKey: .fileName)
        try container.encode(duration, forKey: .duration)
        try container.encode(byteCount, forKey: .byteCount)
        try container.encode(width, forKey: .width)
        try container.encode(height, forKey: .height)
        try container.encode(segments, forKey: .segments)
        try container.encode(turns, forKey: .turns)
        try container.encode(wantsAudioOnly, forKey: .wantsAudioOnly)
        try container.encode(consent, forKey: .consent)
        try container.encode(profileLabel, forKey: .profileLabel)
    }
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
