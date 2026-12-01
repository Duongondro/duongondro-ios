import Foundation

/// A practice's own settings as the practice logs carry them (docs/crypto.md in
/// duongondro-api, Practice record): encrypted as a session is, one per practice,
/// under an id every phone of the account computes alike
/// (`E2EE.practiceRecordID`). Written with sorted keys and absent fields left
/// out, as Android writes it.
public struct PracticeRecord: Codable, Equatable, Sendable {
    public static let kindValue = "practice"

    /// The streak brought in at onboarding.
    public struct Seed: Codable, Equatable, Sendable {
        public var days: Int
        public var lastDay: String
        public var longest: Int?
        public var tz: String

        public init(days: Int, lastDay: String, longest: Int? = nil, tz: String) {
            self.days = days
            self.lastDay = lastDay
            self.longest = longest
            self.tz = tz
        }

        public init(_ s: StreakSeed) {
            self.init(days: s.days, lastDay: s.lastDay.description, longest: s.longest, tz: s.timeZoneID)
        }

        public func streakSeed(practice: String) -> StreakSeed? {
            CivilDate(lastDay).map { StreakSeed(practiceID: practice, days: days, longest: longest, lastDay: $0, timeZoneID: tz) }
        }
    }

    public var archived = false
    public var kind = PracticeRecord.kindValue
    public var malaSize: Int?
    public var openingCount = 0
    public var order = 0
    public var practice: String
    public var practiceName: String?
    public var seed: Seed?
    /// When a person last changed a setting, Unix milliseconds; 0 for state from before practice records.
    public var settingsAt: Int64 = 0
    public var streakOnly = false
    public var target: Int?
    public var updatedAt: Int64 = 0

    public init(practice: String, practiceName: String? = nil, target: Int? = nil, malaSize: Int? = nil,
                streakOnly: Bool = false, archived: Bool = false, order: Int = 0, settingsAt: Int64 = 0,
                openingCount: Int = 0, seed: Seed? = nil, updatedAt: Int64 = 0) {
        self.practice = practice
        self.practiceName = practiceName
        self.target = target
        self.malaSize = malaSize
        self.streakOnly = streakOnly
        self.archived = archived
        self.order = order
        self.settingsAt = settingsAt
        self.openingCount = openingCount
        self.seed = seed
        self.updatedAt = updatedAt
    }

    /// The record a phone's state makes, without its time.
    public init(_ p: TrackedPractice, seed: StreakSeed?, settingsAt: Int64) {
        self.init(practice: p.id, practiceName: p.practice.isCustom ? p.practice.name : nil,
                  target: p.practice.target, malaSize: p.practice.malaSize, streakOnly: p.streakOnly,
                  archived: p.archived, order: p.sortOrder, settingsAt: settingsAt, openingCount: p.openingCount,
                  seed: seed.flatMap { $0.practiceID == p.id ? Seed($0) : nil })
    }

    enum CodingKeys: String, CodingKey {
        case archived, kind, malaSize, openingCount, order, practice, practiceName, seed, settingsAt, streakOnly, target, updatedAt
    }

    // Every key but the practice is optional when reading, so a record from a
    // newer version still decodes; unknown keys are ignored.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        practice = try c.decode(String.self, forKey: .practice)
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? ""
        archived = try c.decodeIfPresent(Bool.self, forKey: .archived) ?? false
        malaSize = try c.decodeIfPresent(Int.self, forKey: .malaSize)
        openingCount = try c.decodeIfPresent(Int.self, forKey: .openingCount) ?? 0
        order = try c.decodeIfPresent(Int.self, forKey: .order) ?? 0
        practiceName = try c.decodeIfPresent(String.self, forKey: .practiceName)
        seed = try c.decodeIfPresent(Seed.self, forKey: .seed)
        settingsAt = try c.decodeIfPresent(Int64.self, forKey: .settingsAt) ?? 0
        streakOnly = try c.decodeIfPresent(Bool.self, forKey: .streakOnly) ?? false
        target = try c.decodeIfPresent(Int.self, forKey: .target)
        updatedAt = try c.decodeIfPresent(Int64.self, forKey: .updatedAt) ?? 0
    }

    static func encoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return e
    }

    public func encoded() throws -> Data { try Self.encoder().encode(self) }

    public static func decode(_ json: Data) throws -> PracticeRecord { try JSONDecoder().decode(PracticeRecord.self, from: json) }

    private struct Kind: Decodable { let kind: String? }

    /// Whether opened json is a practice record rather than a session.
    public static func isRecord(_ json: Data) -> Bool {
        (try? JSONDecoder().decode(Kind.self, from: json))?.kind == kindValue
    }

    /// Everything but the time, for "did the merge change anything".
    public var content: PracticeRecord {
        var c = self
        c.updatedAt = 0
        return c
    }

    /// Whether this side went through onboarding with counts: it wins ties between carried-over settings.
    var onboarding: Bool { openingCount > 0 || seed != nil }

    private struct Settings: Encodable {
        let archived: Bool
        let malaSize: Int?
        let order: Int
        let practiceName: String?
        let streakOnly: Bool
        let target: Int?
    }

    /// The settings fields alone, as the canonical JSON the merge compares.
    var canonicalSettings: [UInt8] {
        let s = Settings(archived: archived, malaSize: malaSize, order: order, practiceName: practiceName,
                         streakOnly: streakOnly, target: target)
        return [UInt8]((try? Self.encoder().encode(s)) ?? Data())
    }

    /// Merges two records of one practice, field by field (docs/crypto.md,
    /// Merging): the settings from the side with the higher (settingsAt,
    /// onboarding, canonical settings), the higher opening count, and the later
    /// seed. The result does not depend on which side is which; its time is `local`'s.
    public static func merge(_ local: PracticeRecord, _ remote: PracticeRecord) -> PracticeRecord {
        var merged = outranks(remote, local) ? remote : local
        merged.openingCount = max(local.openingCount, remote.openingCount)
        merged.seed = laterSeed(local.seed, remote.seed)
        merged.updatedAt = local.updatedAt
        return merged
    }

    static func outranks(_ a: PracticeRecord, _ b: PracticeRecord) -> Bool {
        if a.settingsAt != b.settingsAt { return a.settingsAt > b.settingsAt }
        if a.onboarding != b.onboarding { return a.onboarding }
        return b.canonicalSettings.lexicographicallyPrecedes(a.canonicalSettings)
    }

    /// The later `lastDay`, then more days, then the longer longest; any seed wins over none.
    public static func laterSeed(_ a: Seed?, _ b: Seed?) -> Seed? {
        guard let a else { return b }
        guard let b else { return a }
        if a.lastDay != b.lastDay { return a.lastDay > b.lastDay ? a : b }
        if a.days != b.days { return a.days > b.days ? a : b }
        if a.longest != b.longest { return (a.longest ?? -1) > (b.longest ?? -1) ? a : b }
        return a.tz >= b.tz ? a : b
    }
}
