import Foundation

/// Where a practice sits on the path. Only the 8th Karmapa is gated, by finishing
/// ngöndro; the path never judges combinations within ngöndro.
public enum PracticeGroup: String, Codable, Sendable {
    case beforeNgondro
    case ngondro
    case afterNgondro
    case anyTime
}

/// A practice in the catalogue. The catalogue is data, so new practices ship
/// without migrations and users can add their own.
public struct Practice: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    /// Shown first: the Tibetan or Sanskrit name where practitioners use one.
    public var name: String
    /// The second line, usually the English name.
    public var secondName: String?
    public var group: PracticeGroup
    /// Count target per round; nil for open-ended practices.
    public var target: Int?
    /// Whether the practice may be tracked by streak alone (never for ngöndro).
    public var streakOnlyAllowed: Bool
    /// Per-practice mala size; nil means the global default.
    public var malaSize: Int?
    public var isCustom: Bool

    public init(id: String, name: String, secondName: String? = nil, group: PracticeGroup,
                target: Int?, streakOnlyAllowed: Bool, malaSize: Int? = nil, isCustom: Bool = false) {
        self.id = id
        self.name = name
        self.secondName = secondName
        self.group = group
        self.target = target
        self.streakOnlyAllowed = group == .ngondro ? false : streakOnlyAllowed
        self.malaSize = malaSize
        self.isCustom = isCustom
    }

    public func effectiveMalaSize(default globalDefault: Int) -> Int { malaSize ?? globalDefault }

    /// Practices without a target (the Karmapa meditations) start as streak-only.
    public var streakOnlyByDefault: Bool { streakOnlyAllowed && target == nil }
}

public enum Catalogue {
    public static let builtIn: [Practice] = [
        Practice(id: "short-refuge", name: "Short refuge", group: .beforeNgondro, target: 11_111, streakOnlyAllowed: false),
        Practice(id: "refuge", name: "Refuge and the Enlightened Attitude", secondName: "Prostrations", group: .ngondro, target: 111_111, streakOnlyAllowed: false),
        Practice(id: "dorje-sempa", name: "Dorje Sempa", secondName: "Diamond Mind", group: .ngondro, target: 111_111, streakOnlyAllowed: false),
        Practice(id: "mandala", name: "Mandala offering", group: .ngondro, target: 111_111, streakOnlyAllowed: false),
        Practice(id: "guru-yoga", name: "Meditation on the Lama", secondName: "Guru Yoga", group: .ngondro, target: 111_111, streakOnlyAllowed: false),
        Practice(id: "8th-karmapa", name: "8th Karmapa Meditation", group: .afterNgondro, target: nil, streakOnlyAllowed: true),
        Practice(id: "16th-karmapa", name: "16th Karmapa Meditation", group: .anyTime, target: nil, streakOnlyAllowed: true),
        Practice(id: "chenrezig", name: "Chenrezig", secondName: "Loving Eyes", group: .anyTime, target: 1_000_000, streakOnlyAllowed: true),
        Practice(id: "amitabha", name: "Amitabha", secondName: "Meditation on the Buddha of Limitless Light", group: .anyTime, target: 500_000, streakOnlyAllowed: true),
    ]

    /// Practices that can be added. Only the 8th Karmapa waits, for ngöndro to be
    /// finished (the owner, 1 December 2026); everything else, the four ngöndro
    /// parts included, is open to everyone. Tracking the 8th Karmapa already counts
    /// as finished, since a phone signed in to an existing account skips the
    /// onboarding question and gets its practices by sync (duongondro-android#25).
    public static func available(finishedNgondro: Bool, tracked: [String] = []) -> [Practice] {
        let pastNgondro = finishedNgondro || builtIn.contains { $0.group == .afterNgondro && tracked.contains($0.id) }
        return builtIn.filter { $0.group != .afterNgondro || pastNgondro }
    }

    /// Order of practice IDs after adding `added` to `existing` (sorted by sortOrder).
    /// Ngöndro practices default to their natural order (refuge → dorje-sempa → mandala → guru-yoga)
    /// relative to any Ngöndro practices already tracked; other practices append at the end.
    public static func orderedIDsAfterAdding(existing: [Practice], added: Practice) -> [String] {
        let filtered = existing.filter { $0.id != added.id }
        var ids = filtered.map(\.id)
        guard added.group == .ngondro,
              let addedRank = builtIn.firstIndex(where: { $0.id == added.id }) else {
            ids.append(added.id)
            return ids
        }
        if let beforeIdx = filtered.firstIndex(where: { p in
            p.group == .ngondro && (builtIn.firstIndex(where: { $0.id == p.id }) ?? -1) > addedRank
        }) {
            ids.insert(added.id, at: beforeIdx)
            return ids
        }
        if let lastNgondro = filtered.lastIndex(where: { $0.group == .ngondro }) {
            ids.insert(added.id, at: lastNgondro + 1)
            return ids
        }
        ids.append(added.id)
        return ids
    }
}

/// Rounds of a counted practice: personal, never published.
public struct RoundProgress: Equatable, Sendable {
    public let round: Int          // 1-based
    public let inRound: Int        // count within the current round
    public let lifetime: Int

    public init(lifetime: Int, target: Int) {
        precondition(target > 0)
        self.lifetime = lifetime
        self.round = lifetime / target + 1
        self.inRound = lifetime % target
    }
}
