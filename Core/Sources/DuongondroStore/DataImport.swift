import Foundation
import DuongondroCore

/// Parsed contents of a re-importable Duongöndro backup (design#40).
public struct BackupData: Sendable {
    public let practices: [TrackedPractice]
    public let sessions: [Session]
    public let seeds: [StreakSeed]
    public let preferences: Preferences?

    public init(practices: [TrackedPractice], sessions: [Session], seeds: [StreakSeed], preferences: Preferences?) {
        self.practices = practices
        self.sessions = sessions
        self.seeds = seeds
        self.preferences = preferences
    }
}

/// Counts of rows actually added by a backup import.
public struct ImportResult: Equatable, Sendable {
    public let practicesAdded: Int
    public let sessionsAdded: Int

    public init(practicesAdded: Int, sessionsAdded: Int) {
        self.practicesAdded = practicesAdded
        self.sessionsAdded = sessionsAdded
    }
}

/// Re-imports a Duongöndro backup exported as a JSON or CSV `.zip` archive (containing
/// `practice.json`), or a bare `practice.json` file (design#40). Works for both local-only
/// and synced accounts; merging is non-destructive and marks imported rows dirty for sync.
public enum DataImport {
    public static let supportedFormat = "duongondro/practice-export/v1"

    public enum Error: Swift.Error, LocalizedError {
        case emptyFile
        case notABackup
        case missingPracticeJSON
        case invalidJSON(String)
        case unsupportedFormat(String)

        public var errorDescription: String? {
            switch self {
            case .emptyFile: return "The selected file is empty."
            case .notABackup: return "Not a Duongöndro backup (.zip or practice.json)."
            case .missingPracticeJSON: return "No practice.json found inside this ZIP archive."
            case .invalidJSON(let detail): return "Could not read practice.json: \(detail)"
            case .unsupportedFormat(let fmt): return "Unsupported backup format: \(fmt.isEmpty ? "missing format" : fmt)"
            }
        }
    }

    public struct Preview: Sendable {
        public let data: BackupData
        public let newPractices: Int
        public let newSessions: Int

        public var hasNewData: Bool { newPractices > 0 || newSessions > 0 }
    }

    private struct PracticeFileIn: Decodable {
        let format: String?
        let preferences: PreferencesIn?
        let practices: [PracticeIn]?
        let sessions: [SessionIn]?
        let streakSeeds: [SeedIn]?
    }

    private struct PreferencesIn: Decodable {
        let malaSize: Int?
        let finishedShortRefuge: Bool?
        let finishedNgondro: Bool?
        let reminderMinutesAfterMidnight: Int?
        let discreetNotifications: Bool?
        let usualTimeNudge: Bool?
    }

    private struct PracticeIn: Decodable {
        let id: String
        let name: String
        let secondName: String?
        let group: String?
        let custom: Bool?
        let target: Int?
        let streakOnly: Bool?
        let malaSize: Int?
        let archived: Bool?
        let openingCount: Int?
        let sortOrder: Int?
    }

    private struct SessionIn: Decodable {
        let id: String
        let practiceId: String
        let amount: Int
        let startedAt: String
        let startExact: Bool?
        let timeZone: String?
        let day: String?
        let dayChosenByUser: Bool?
        let loggedAt: String
        let correction: Bool?
    }

    private struct SeedIn: Decodable {
        let practiceId: String
        let days: Int
        let longest: Int?
        let lastDay: String
        let timeZone: String?
    }

    public static func parse(_ bytes: Data) throws -> BackupData {
        let rawJSON = try extractPracticeJSON(from: bytes)
        let parsed: PracticeFileIn
        do {
            parsed = try JSONDecoder().decode(PracticeFileIn.self, from: rawJSON)
        } catch {
            throw Error.invalidJSON(error.localizedDescription)
        }
        let format = parsed.format ?? ""
        guard format == supportedFormat else {
            throw Error.unsupportedFormat(format)
        }

        let practices: [TrackedPractice] = (parsed.practices ?? []).enumerated().map { idx, p in
            let isCustom = p.custom ?? false
            let builtIn = Catalogue.builtIn.first { $0.id == p.id }
            let practice: Practice
            if let builtIn, !isCustom {
                var copy = builtIn
                copy.target = p.target
                copy.malaSize = p.malaSize
                practice = copy
            } else {
                practice = Practice(
                    id: p.id,
                    name: p.name.isEmpty ? p.id : p.name,
                    secondName: p.secondName,
                    group: parseGroup(p.group ?? "anyTime"),
                    target: p.target,
                    streakOnlyAllowed: true,
                    malaSize: p.malaSize,
                    isCustom: isCustom || builtIn == nil
                )
            }
            return TrackedPractice(
                practice: practice,
                streakOnly: p.streakOnly ?? false,
                openingCount: max(0, p.openingCount ?? 0),
                archived: p.archived ?? false,
                sortOrder: p.sortOrder ?? idx
            )
        }

        let sessions: [Session] = (parsed.sessions ?? []).compactMap { s -> Session? in
            guard let id = UUID(uuidString: s.id),
                  let startedAt = parseISO8601(s.startedAt) else { return nil }
            let loggedAt = parseISO8601(s.loggedAt) ?? startedAt
            let chosenDay: CivilDate? = (s.dayChosenByUser ?? false) ? s.day.flatMap(CivilDate.init) : nil
            let tz = (s.timeZone?.isEmpty == false) ? s.timeZone! : "UTC"
            return Session(
                id: id,
                practiceID: s.practiceId,
                amount: s.amount,
                startedAt: startedAt,
                startExact: s.startExact ?? false,
                timeZoneID: tz,
                chosenDay: chosenDay,
                loggedAt: loggedAt,
                correction: s.correction ?? false
            )
        }

        let seeds: [StreakSeed] = (parsed.streakSeeds ?? []).compactMap { s -> StreakSeed? in
            guard s.days > 0, let lastDay = CivilDate(s.lastDay) else { return nil }
            let tz = (s.timeZone?.isEmpty == false) ? s.timeZone! : "UTC"
            return StreakSeed(practiceID: s.practiceId, days: s.days, longest: s.longest, lastDay: lastDay, timeZoneID: tz)
        }

        let prefs: Preferences? = parsed.preferences.map { pr in
            var p = Preferences()
            p.onboarded = true
            p.finishedShortRefuge = pr.finishedShortRefuge ?? false
            p.finishedNgondro = pr.finishedNgondro ?? false
            p.malaSize = min(max(pr.malaSize ?? 108, 1), 10_000)
            p.reminderMinutes = pr.reminderMinutesAfterMidnight
            p.discreetNotifications = pr.discreetNotifications ?? false
            p.usualTimeNudge = pr.usualTimeNudge ?? false
            return p
        }

        return BackupData(practices: practices, sessions: sessions, seeds: seeds, preferences: prefs)
    }

    public static func preview(_ backup: BackupData, against snapshot: Snapshot, knownSessionIDs: Set<UUID> = []) -> Preview {
        let existingPractices = Set(snapshot.practices.map(\.id))
        let existingSessions = knownSessionIDs.union(snapshot.sessions.map(\.id))
        let allPractices = existingPractices.union(backup.practices.map(\.id))
        let newPractices = backup.practices.filter { !existingPractices.contains($0.id) }.count
        let newSessions = backup.sessions.filter { !existingSessions.contains($0.id) && allPractices.contains($0.practiceID) }.count
        return Preview(data: backup, newPractices: newPractices, newSessions: newSessions)
    }

    private static func extractPracticeJSON(from bytes: Data) throws -> Data {
        guard !bytes.isEmpty else { throw Error.emptyFile }
        let isZip = bytes.count >= 4
            && bytes[bytes.startIndex] == 0x50
            && bytes[bytes.startIndex + 1] == 0x4B
            && bytes[bytes.startIndex + 2] == 0x03
            && bytes[bytes.startIndex + 3] == 0x04
        if !isZip {
            let trimmed = String(decoding: bytes, as: UTF8.self)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\u{FEFF} \t\r\n"))
            guard trimmed.hasPrefix("{") else { throw Error.notABackup }
            return Data(trimmed.utf8)
        }
        guard let entry = try ZipReader.readEntry(named: "practice.json", from: bytes) else {
            throw Error.missingPracticeJSON
        }
        return entry
    }

    private static func parseGroup(_ raw: String) -> PracticeGroup {
        switch raw.lowercased() {
        case "beforengondro": return .beforeNgondro
        case "ngondro": return .ngondro
        case "afterngondro": return .afterNgondro
        default: return .anyTime
        }
    }

    private static func parseISO8601(_ s: String) -> Date? {
        let withFrac = ISO8601DateFormatter()
        withFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = withFrac.date(from: s) { return d }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: s)
    }
}
