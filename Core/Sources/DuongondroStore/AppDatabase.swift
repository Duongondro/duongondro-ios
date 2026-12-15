import Foundation
import GRDB
import DuongondroCore

/// The local SQLite database (GRDB), as in CodeShare: schema migrations and
/// every write. Works fully offline; local mode never needs anything else.
///
/// Holds no state besides the connection; the app observes `snapshotObservation`
/// and publishes what the UI shows.
public final class AppDatabase: @unchecked Sendable {  // the generation counter is lock-protected
    /// A DatabasePool on disk, a DatabaseQueue in tests and previews.
    public let writer: any DatabaseWriter
    /// True when opening made the file: a first launch, or the first after a
    /// reinstall. The Keychain outlives an uninstall and the database does not,
    /// so a session token in the Keychain then belongs to an earlier install.
    /// Never true for a file that was there, whatever its schema version.
    public let createdFile: Bool

    public init(_ writer: any DatabaseWriter, createdFile: Bool = false) throws {
        self.writer = writer
        self.createdFile = createdFile
        try Self.migrator.migrate(writer)
    }

    // MARK: - Opening

    /// The folder holding the database and its WAL files. Excluded from device
    /// backups: without Advanced Data Protection those are not end-to-end
    /// encrypted, and the file holds plaintext counts (design: Offline mode).
    ///
    /// The file's place is part of how a fresh install is recognised (`createdFile`):
    /// moving the folder or renaming the file would make every install look new
    /// and drop its session token. A future move must migrate the old file to the
    /// new place before opening it.
    public static func folderURL(fileManager: FileManager = .default) throws -> URL {
        var folder = try fileManager
            .url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("Database", isDirectory: true)
        try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        return folder
    }

    public static func openOnDisk() throws -> AppDatabase {
        try open(path: folderURL().appendingPathComponent("duongondro.sqlite").path)
    }

    /// A DatabasePool at `path`; tests use it to exercise the on-disk paths.
    public static func open(path: String) throws -> AppDatabase {
        var config = Configuration()
        config.foreignKeysEnabled = true
        config.busyMode = .timeout(2)
        let existed = FileManager.default.fileExists(atPath: path)
        return try AppDatabase(DatabasePool(path: path, configuration: config), createdFile: !existed)
    }

    public static func inMemory() throws -> AppDatabase {
        var config = Configuration()
        config.foreignKeysEnabled = true
        return try AppDatabase(DatabaseQueue(configuration: config))
    }

    // MARK: - Schema

    /// Plain SQL migrations, applied in order, each once. Never edit a migration
    /// that has shipped to a phone: add a new one.
    static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        #if targetEnvironment(simulator)
        // Only in the Simulator: a changed schema during development starts over.
        migrator.eraseDatabaseOnSchemaChange = true
        #endif
        migrator.registerMigration("v1") { db in
            // `dirty` marks rows changed here since the server last acknowledged them;
            // every row starts dirty, so a local-mode user who signs up later pushes
            // everything once (the CodeShare rule).
            try db.execute(sql: """
                CREATE TABLE practices (
                    id                  TEXT PRIMARY KEY NOT NULL,
                    name                TEXT NOT NULL,
                    second_name         TEXT,
                    grp                 TEXT NOT NULL,
                    target              INTEGER,
                    streak_only_allowed INTEGER NOT NULL,
                    streak_only         INTEGER NOT NULL DEFAULT 0,
                    mala_size           INTEGER,
                    is_custom           INTEGER NOT NULL DEFAULT 0,
                    opening_count       INTEGER NOT NULL DEFAULT 0,
                    archived            INTEGER NOT NULL DEFAULT 0,
                    sort_order          INTEGER NOT NULL DEFAULT 0,
                    dirty               INTEGER NOT NULL DEFAULT 1
                );
                CREATE TABLE sessions (
                    id          TEXT PRIMARY KEY NOT NULL,
                    practice_id TEXT NOT NULL REFERENCES practices (id) ON DELETE CASCADE,
                    amount      INTEGER NOT NULL CHECK (amount >= 0),
                    started_at  DATETIME NOT NULL,
                    start_exact INTEGER NOT NULL,
                    time_zone   TEXT NOT NULL,
                    chosen_day  TEXT,
                    logged_at   DATETIME NOT NULL,
                    dirty       INTEGER NOT NULL DEFAULT 1
                );
                CREATE INDEX sessions_practice ON sessions (practice_id, started_at);
                -- Private onboarding seeds: never published, never invented sessions.
                CREATE TABLE streak_seeds (
                    practice_id TEXT PRIMARY KEY NOT NULL REFERENCES practices (id) ON DELETE CASCADE,
                    days        INTEGER NOT NULL,
                    longest     INTEGER,
                    last_day    TEXT NOT NULL,
                    time_zone   TEXT NOT NULL,
                    dirty       INTEGER NOT NULL DEFAULT 1
                );
                -- One row: Preferences as JSON.
                CREATE TABLE preferences (
                    id   INTEGER PRIMARY KEY CHECK (id = 1),
                    json TEXT NOT NULL
                );
                """)
        }
        migrator.registerMigration("v2") { db in
            // Sync: last write wins on the client clock, so every session carries
            // when it last changed, and a deletion is a mark (a sealed tombstone on
            // the server), never a missing row. Rows from v1 changed when logged.
            try db.execute(sql: """
                ALTER TABLE sessions ADD COLUMN updated_at DATETIME;
                UPDATE sessions SET updated_at = logged_at;
                ALTER TABLE sessions ADD COLUMN deleted_at DATETIME;
                -- One row once an account exists: who, which practice-key version
                -- this device holds, and how far the last sync read.
                CREATE TABLE sync_state (
                    id          INTEGER PRIMARY KEY CHECK (id = 1),
                    user_id     TEXT NOT NULL,
                    key_version INTEGER NOT NULL,
                    cursor      TEXT
                );
                """)
        }
        migrator.registerMigration("v3") { db in
            // Phase 4. Friends as this phone pinned them: the identity key each
            // friend's streaks must verify against, kept from the first time it was
            // seen (an invite's checked key, or the server's word), so a later key
            // swap by the server shows instead of passing silently.
            try db.execute(sql: """
                CREATE TABLE friends (
                    user_id      TEXT PRIMARY KEY NOT NULL,
                    identity_pk  BLOB NOT NULL,
                    display_name TEXT NOT NULL,
                    pinned_at    DATETIME NOT NULL
                );
                -- Practices whose streak is published to friends, and the last
                -- statement's seq (the server takes only higher ones).
                CREATE TABLE public_streaks (
                    practice_id TEXT PRIMARY KEY NOT NULL REFERENCES practices (id) ON DELETE CASCADE,
                    seq         INTEGER NOT NULL DEFAULT 0
                );
                """)
        }
        migrator.registerMigration("v4") { db in
            // Review of phase 4: a pin outlives the server's list (`listed` 0 once
            // dropped; only the person's own unfriend or block forgets it), so a
            // friend dropped and listed again under another key shows as a changed
            // key; and the highest streak seq seen per friend and practice, so the
            // server cannot replay an older, validly signed statement.
            try db.execute(sql: """
                ALTER TABLE friends ADD COLUMN listed INTEGER NOT NULL DEFAULT 1;
                CREATE TABLE friend_seqs (
                    user_id  TEXT NOT NULL,
                    practice TEXT NOT NULL,
                    seq      INTEGER NOT NULL,
                    PRIMARY KEY (user_id, practice)
                );
                """)
        }
        migrator.registerMigration("v5") { db in
            // Duongondro/duongondro-android#5: a session in its undo window is written
            // at once, pending until the window closes; NULL is final, as every row
            // from before. Pending rows are never pushed, and Undo deletes them.
            try db.execute(sql: "ALTER TABLE sessions ADD COLUMN pending_until DATETIME")
        }
        migrator.registerMigration("v6") { db in
            // Design decision 34: a correction of a practice's count is a session
            // whose amount is the change, which may be negative. SQLite cannot
            // change v1's CHECK (amount >= 0), so the table is rebuilt with every
            // row and column kept; only a correction may go below zero.
            try db.execute(sql: """
                CREATE TABLE sessions_v6 (
                    id            TEXT PRIMARY KEY NOT NULL,
                    practice_id   TEXT NOT NULL REFERENCES practices (id) ON DELETE CASCADE,
                    amount        INTEGER NOT NULL,
                    started_at    DATETIME NOT NULL,
                    start_exact   INTEGER NOT NULL,
                    time_zone     TEXT NOT NULL,
                    chosen_day    TEXT,
                    logged_at     DATETIME NOT NULL,
                    dirty         INTEGER NOT NULL DEFAULT 1,
                    updated_at    DATETIME,
                    deleted_at    DATETIME,
                    pending_until DATETIME,
                    correction    INTEGER NOT NULL DEFAULT 0,
                    CHECK (amount >= 0 OR correction = 1)
                );
                INSERT INTO sessions_v6 (id, practice_id, amount, started_at, start_exact, time_zone, chosen_day,
                                         logged_at, dirty, updated_at, deleted_at, pending_until)
                SELECT id, practice_id, amount, started_at, start_exact, time_zone, chosen_day,
                       logged_at, dirty, updated_at, deleted_at, pending_until FROM sessions;
                DROP TABLE sessions;
                ALTER TABLE sessions_v6 RENAME TO sessions;
                CREATE INDEX sessions_practice ON sessions (practice_id, started_at);
                """)
        }
        migrator.registerMigration("v7") { db in
            // Practice records (docs/crypto.md in duongondro-api): when a setting was
            // last changed by hand (0: before records existed), when the practice last
            // changed here at all, and the time of the record last sent or applied,
            // all Unix milliseconds. Every practice is dirty, so each phone sends what
            // it holds once.
            try db.execute(sql: """
                ALTER TABLE practices ADD COLUMN settings_at INTEGER NOT NULL DEFAULT 0;
                ALTER TABLE practices ADD COLUMN changed_at INTEGER NOT NULL DEFAULT 0;
                ALTER TABLE practices ADD COLUMN record_at INTEGER;
                UPDATE practices SET dirty = 1;
                """)
        }
        return migrator
    }

    // MARK: - Reading

    public static func snapshotObservation() -> ValueObservation<ValueReducers.Fetch<Snapshot>> {
        ValueObservation.tracking { try fetchSnapshot($0) }
    }

    public static func fetchSnapshot(_ db: Database) throws -> Snapshot {
        let practices = try Row.fetchAll(db, sql: "SELECT * FROM practices ORDER BY sort_order, id").map(TrackedPractice.init(row:))
        let sessions = try Row.fetchAll(db, sql: "SELECT * FROM sessions WHERE deleted_at IS NULL ORDER BY started_at, id").map(Session.init(row:))
        let seeds = try Row.fetchAll(db, sql: "SELECT * FROM streak_seeds ORDER BY practice_id").map(StreakSeed.init(row:))
        var preferences = Preferences()
        if let json = try String.fetchOne(db, sql: "SELECT json FROM preferences WHERE id = 1"),
           let decoded = try? JSONDecoder().decode(Preferences.self, from: Data(json.utf8)) {
            preferences = decoded
        }
        // Someone with practices has been through onboarding, whatever the preferences
        // row says: an update must never send them back to Welcome, where finishing
        // again would overwrite their opening counts and streak seeds.
        if !practices.isEmpty { preferences.onboarded = true }
        let publicPractices = Set(try String.fetchAll(db, sql: "SELECT practice_id FROM public_streaks"))
        var pending: [UUID: Date] = [:]
        for row in try Row.fetchAll(db, sql: "SELECT id, pending_until FROM sessions WHERE pending_until IS NOT NULL AND deleted_at IS NULL") {
            if let id = UUID(uuidString: row["id"]) { pending[id] = row["pending_until"] }
        }
        return Snapshot(practices: practices, sessions: sessions, seeds: seeds, preferences: preferences,
                        publicPractices: publicPractices, pending: pending)
    }

    /// Calls `onChange` with a fresh snapshot now and after every write, on the
    /// main queue. Observation stops when the returned handle is released.
    public func observe(onError: @escaping @MainActor (Error) -> Void,
                        onChange: @escaping @MainActor (Snapshot) -> Void) -> SnapshotObservation {
        SnapshotObservation(Self.snapshotObservation().start(
            in: writer, scheduling: .immediate,
            onError: { error in MainActor.assumeIsolated { onError(error) } },
            onChange: { snapshot in MainActor.assumeIsolated { onChange(snapshot) } }))
    }

    public func snapshot() throws -> Snapshot {
        try writer.read { try Self.fetchSnapshot($0) }
    }

    // MARK: - Writing

    /// Inserts or updates a tracked practice.
    /// A change by hand: its settings time is stamped when a setting differs from what is stored.
    public func save(_ p: TrackedPractice) throws {
        try writer.write { db in try Self.upsert(p, db, edited: true) }
    }

    /// Moves practices into the given order (ids not listed keep theirs).
    public func reorder(_ ids: [String]) throws {
        try writer.write { db in
            let now = Self.millis(Date())
            for (i, id) in ids.enumerated() {
                // Only a practice that moved: its order is a setting (docs/crypto.md, Practice record).
                try db.execute(sql: "UPDATE practices SET sort_order = ?, dirty = 1, settings_at = ?, changed_at = ? WHERE id = ? AND sort_order != ?",
                               arguments: [i, now, try Self.nextPracticeStamp(id, db), id, i])
            }
        }
    }

    /// Writes a final session (or a correction), dirty, so the next push sends it.
    public func insert(_ s: Session) throws {
        try writer.write { db in
            try db.execute(sql: """
                INSERT INTO sessions (id, practice_id, amount, started_at, start_exact, time_zone, chosen_day, logged_at,
                                      updated_at, correction)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, arguments: [s.id.uuidString.lowercased(), s.practiceID, s.amount, s.startedAt, s.startExact,
                                 s.timeZoneID, s.chosenDay?.description, s.loggedAt, s.loggedAt, s.correction])
        }
    }

    /// A session in its undo window: written at once with `pending_until`, so the
    /// screen counts it and a crash keeps it; `dirtySessions` skips it until
    /// `finalise`. Extending the window updates the same row, while it is pending.
    public func savePending(_ s: Session, until deadline: Date, now: Date = Date()) throws {
        try writer.write { db in
            try db.execute(sql: """
                INSERT INTO sessions (id, practice_id, amount, started_at, start_exact, time_zone, chosen_day, logged_at,
                                      updated_at, pending_until)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT (id) DO UPDATE SET
                    amount = excluded.amount, started_at = excluded.started_at, time_zone = excluded.time_zone,
                    updated_at = excluded.updated_at, pending_until = excluded.pending_until
                WHERE sessions.pending_until IS NOT NULL
                """, arguments: [s.id.uuidString.lowercased(), s.practiceID, s.amount, s.startedAt, s.startExact,
                                 s.timeZoneID, s.chosenDay?.description, s.loggedAt, now, deadline])
        }
    }

    /// Undo: the pending row goes outright. It was never synced, so it needs no tombstone.
    public func discardPending(_ id: UUID) throws {
        try writer.write { db in
            try db.execute(sql: "DELETE FROM sessions WHERE id = ? AND pending_until IS NOT NULL",
                           arguments: [id.uuidString.lowercased()])
        }
    }

    /// The window closed: the session becomes final and dirty, stamped now, so the
    /// next push sends it. Nil if it is gone (undone, erased) or already final.
    @discardableResult
    public func finalise(_ id: UUID, now: Date = Date()) throws -> Session? {
        try writer.write { db in try Self.finalise(id.uuidString.lowercased(), db, now: now) }
    }

    /// On launch: pending sessions whose window is over (`PendingLog.isOver`)
    /// become final, so a crash never loses a tap nor syncs one early. Returns them.
    @discardableResult
    public func finaliseDue(at now: Date = Date()) throws -> [Session] {
        try writer.write { db in
            try Row.fetchAll(db, sql: "SELECT id, pending_until FROM sessions WHERE pending_until IS NOT NULL")
                .filter { PendingLog.isOver(deadline: $0["pending_until"], at: now) }
                .compactMap { try Self.finalise($0["id"], db, now: now) }
        }
    }

    static func finalise(_ id: String, _ db: Database, now: Date) throws -> Session? {
        let stamp = try nextStamp(for: UUID(uuidString: id) ?? UUID(), db, now: now)
        try db.execute(sql: "UPDATE sessions SET pending_until = NULL, dirty = 1, updated_at = ? WHERE id = ? AND pending_until IS NOT NULL",
                       arguments: [stamp, id])
        guard db.changesCount > 0 else { return nil }
        return try Row.fetchOne(db, sql: "SELECT * FROM sessions WHERE id = ?", arguments: [id]).map(Session.init(row:))
    }

    /// The after-midnight switch: count `id` for `day` instead (nil: its start's own date).
    public func choose(day: CivilDate?, forSession id: UUID) throws {
        try writer.write { db in
            try db.execute(sql: "UPDATE sessions SET chosen_day = ?, updated_at = ?, dirty = 1 WHERE id = ?",
                           arguments: [day?.description, try Self.nextStamp(for: id, db), id.uuidString.lowercased()])
        }
    }

    public func save(_ seed: StreakSeed) throws {
        try writer.write { db in
            try db.execute(sql: """
                INSERT INTO streak_seeds (practice_id, days, longest, last_day, time_zone) VALUES (?, ?, ?, ?, ?)
                ON CONFLICT (practice_id) DO UPDATE SET
                    days = excluded.days, longest = excluded.longest, last_day = excluded.last_day,
                    time_zone = excluded.time_zone, dirty = 1
                """, arguments: [seed.practiceID, seed.days, seed.longest, seed.lastDay.description, seed.timeZoneID])
            try db.execute(sql: "UPDATE practices SET dirty = 1, changed_at = ? WHERE id = ?",
                           arguments: [try Self.nextPracticeStamp(seed.practiceID, db), seed.practiceID])
        }
    }

    public func save(_ preferences: Preferences) throws {
        let json = String(decoding: try JSONEncoder().encode(preferences), as: UTF8.self)
        try writer.write { db in
            try db.execute(sql: "INSERT OR REPLACE INTO preferences (id, json) VALUES (1, ?)", arguments: [json])
        }
    }

    /// Onboarding's result in one transaction: practices, seeds and preferences.
    public func completeOnboarding(practices: [TrackedPractice], seeds: [StreakSeed], preferences: Preferences) throws {
        let json = String(decoding: try JSONEncoder().encode(preferences), as: UTF8.self)
        try writer.write { db in
            for p in practices { try Self.upsert(p, db, edited: true) }
            for s in seeds {
                try db.execute(sql: "INSERT OR REPLACE INTO streak_seeds (practice_id, days, longest, last_day, time_zone) VALUES (?, ?, ?, ?, ?)",
                               arguments: [s.practiceID, s.days, s.longest, s.lastDay.description, s.timeZoneID])
            }
            try db.execute(sql: "INSERT OR REPLACE INTO preferences (id, json) VALUES (1, ?)", arguments: [json])
        }
    }

    /// Merges a parsed backup into the local database in one transaction (design#40).
    /// Existing sessions (including tombstones) are never duplicated or overwritten;
    /// new practices, sessions and improved seeds/opening counts are marked dirty for sync.
    public func importBackup(_ backup: BackupData, now: Date = Date()) throws -> ImportResult {
        try writer.write { db in
            let current = try Self.fetchSnapshot(db)
            let hadNoPractices = current.practices.isEmpty
            let existingPractices = Dictionary(uniqueKeysWithValues: current.practices.map { ($0.id, $0) })
            var knownPractices = Set(existingPractices.keys)
            var practicesAdded = 0
            var sessionsAdded = 0

            for p in backup.practices {
                if let existing = existingPractices[p.id] {
                    if p.openingCount > existing.openingCount {
                        var updated = existing
                        updated.openingCount = p.openingCount
                        try Self.upsert(updated, db, edited: false)
                    }
                } else {
                    try Self.upsert(p, db, edited: true)
                    knownPractices.insert(p.id)
                    practicesAdded += 1
                }
            }

            let existingSessionIDs = Set(try String.fetchAll(db, sql: "SELECT id FROM sessions").compactMap(UUID.init(uuidString:)))
            var seenSessions = existingSessionIDs
            for s in backup.sessions {
                guard knownPractices.contains(s.practiceID), seenSessions.insert(s.id).inserted else { continue }
                try db.execute(sql: """
                    INSERT INTO sessions (id, practice_id, amount, started_at, start_exact, time_zone, chosen_day, logged_at,
                                          updated_at, correction, dirty)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 1)
                    """, arguments: [s.id.uuidString.lowercased(), s.practiceID, s.amount, s.startedAt, s.startExact,
                                     s.timeZoneID, s.chosenDay?.description, s.loggedAt, now, s.correction])
                sessionsAdded += 1
            }

            let existingSeeds = Dictionary(uniqueKeysWithValues: current.seeds.map { ($0.practiceID, $0) })
            for s in backup.seeds {
                guard knownPractices.contains(s.practiceID) else { continue }
                let beats: Bool
                if let prev = existingSeeds[s.practiceID] {
                    beats = s.lastDay > prev.lastDay
                        || (s.lastDay == prev.lastDay && s.days > prev.days)
                        || (s.lastDay == prev.lastDay && s.days == prev.days && (s.longest ?? 0) > (prev.longest ?? 0))
                } else {
                    beats = true
                }
                if beats {
                    try db.execute(sql: """
                        INSERT INTO streak_seeds (practice_id, days, longest, last_day, time_zone, dirty)
                        VALUES (?, ?, ?, ?, ?, 1)
                        ON CONFLICT (practice_id) DO UPDATE SET
                            days = excluded.days, longest = excluded.longest, last_day = excluded.last_day,
                            time_zone = excluded.time_zone, dirty = 1
                        """, arguments: [s.practiceID, s.days, s.longest, s.lastDay.description, s.timeZoneID])
                    try db.execute(sql: "UPDATE practices SET dirty = 1, changed_at = ? WHERE id = ?",
                                   arguments: [try Self.nextPracticeStamp(s.practiceID, db), s.practiceID])
                }
            }

            if hadNoPractices, var importedPrefs = backup.preferences {
                importedPrefs.onboarded = true
                let json = String(decoding: try JSONEncoder().encode(importedPrefs), as: UTF8.self)
                try db.execute(sql: "INSERT OR REPLACE INTO preferences (id, json) VALUES (1, ?)", arguments: [json])
            } else if backup.preferences?.finishedNgondro == true, !current.preferences.finishedNgondro {
                var prefs = current.preferences
                prefs.finishedNgondro = true
                let json = String(decoding: try JSONEncoder().encode(prefs), as: UTF8.self)
                try db.execute(sql: "INSERT OR REPLACE INTO preferences (id, json) VALUES (1, ?)", arguments: [json])
            }

            return ImportResult(practicesAdded: practicesAdded, sessionsAdded: sessionsAdded)
        }
    }

    /// Deletes every row: "Delete everything" and its local half. Then VACUUM
    /// rewrites the file and the WAL is truncated, so deleted rows do not linger
    /// in free pages.
    public func eraseAll() throws {
        generationLock.withLock { generationValue += 1 }
        try writer.write { db in
            try db.execute(sql: "DELETE FROM sessions; DELETE FROM streak_seeds; DELETE FROM practices; DELETE FROM preferences; DELETE FROM sync_state; DELETE FROM friends; DELETE FROM friend_seqs; DELETE FROM public_streaks;")
        }
        try writer.vacuum()
        if let pool = writer as? DatabasePool {
            // The busy timeout lets a reader (the snapshot observation) finish.
            // Should it still be busy, the rows are already deleted and SQLite's
            // automatic checkpoint folds the WAL in later, so the purge goes on.
            _ = try? pool.writeWithoutTransaction { try $0.checkpoint(.truncate) }
        }
    }

    // MARK: - Friends and public streaks

    /// Makes a practice's streak public or private here; publishing is the caller's.
    public func setPublic(_ practiceID: String, _ isPublic: Bool) throws {
        try writer.write { db in
            if isPublic {
                try db.execute(sql: "INSERT OR IGNORE INTO public_streaks (practice_id) VALUES (?)", arguments: [practiceID])
            } else {
                try db.execute(sql: "DELETE FROM public_streaks WHERE practice_id = ?", arguments: [practiceID])
            }
        }
    }

    /// Public practices and the seq of the last statement published for each.
    public func publicStreakSeqs() throws -> [String: Int64] {
        try writer.read { db in
            Dictionary(uniqueKeysWithValues: try Row.fetchAll(db, sql: "SELECT practice_id, seq FROM public_streaks").map {
                ($0["practice_id"] as String, $0["seq"] as Int64)
            })
        }
    }

    public func savePublishedSeq(_ practiceID: String, _ seq: Int64, generation: Int? = nil) throws {
        try write(generation) { db in
            try db.execute(sql: "UPDATE public_streaks SET seq = MAX(seq, ?) WHERE practice_id = ?", arguments: [seq, practiceID])
        }
    }

    public func friends() throws -> [PinnedFriend] {
        try writer.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM friends ORDER BY display_name, user_id").map {
                PinnedFriend(userID: UUID(uuidString: $0["user_id"]) ?? UUID(), identityPublicKey: $0["identity_pk"],
                             displayName: $0["display_name"], pinnedAt: $0["pinned_at"], listed: $0["listed"])
            }
        }
    }

    /// Pins a friend's key if none is pinned yet (the first key seen is the one
    /// kept), updates the name, and returns the pinned record.
    @discardableResult
    public func pin(_ userID: UUID, identityPublicKey: Data, displayName: String, at now: Date = Date(),
                    generation: Int? = nil) throws -> PinnedFriend {
        try write(generation) { db in
            let id = userID.uuidString.lowercased()
            try db.execute(sql: """
                INSERT INTO friends (user_id, identity_pk, display_name, pinned_at) VALUES (?, ?, ?, ?)
                ON CONFLICT (user_id) DO UPDATE SET display_name = excluded.display_name, listed = 1
                """, arguments: [id, identityPublicKey, displayName, now])
            let row = try Row.fetchOne(db, sql: "SELECT * FROM friends WHERE user_id = ?", arguments: [id])!
            return PinnedFriend(userID: userID, identityPublicKey: row["identity_pk"], displayName: row["display_name"],
                                pinnedAt: row["pinned_at"], listed: row["listed"])
        }
    }

    /// Pins a key that was verified (an invite's pin MAC checked it): it replaces
    /// whatever was pinned on the server's word, and clears a changed key.
    public func repin(_ userID: UUID, identityPublicKey: Data, displayName: String, at now: Date = Date(),
                      generation: Int? = nil) throws {
        try write(generation) { db in
            try db.execute(sql: """
                INSERT INTO friends (user_id, identity_pk, display_name, pinned_at) VALUES (?, ?, ?, ?)
                ON CONFLICT (user_id) DO UPDATE SET identity_pk = excluded.identity_pk,
                    display_name = CASE WHEN excluded.display_name = '' THEN friends.display_name ELSE excluded.display_name END,
                    pinned_at = excluded.pinned_at, listed = 1
                """, arguments: [userID.uuidString.lowercased(), identityPublicKey, displayName, now])
        }
    }

    /// Forgets a friend for good: only on the person's own unfriend or block.
    public func forgetFriend(_ userID: UUID) throws {
        try writer.write { db in
            let id = userID.uuidString.lowercased()
            try db.execute(sql: "DELETE FROM friends WHERE user_id = ?; DELETE FROM friend_seqs WHERE user_id = ?",
                           arguments: [id, id])
        }
    }

    /// The highest streak seq seen from a friend for a practice (0 if none).
    public func seenSeq(_ userID: UUID, practice: String) throws -> Int64 {
        try writer.read { db in
            try Int64.fetchOne(db, sql: "SELECT seq FROM friend_seqs WHERE user_id = ? AND practice = ?",
                               arguments: [userID.uuidString.lowercased(), practice]) ?? 0
        }
    }

    public func noteSeq(_ userID: UUID, practice: String, seq: Int64, generation: Int? = nil) throws {
        try write(generation) { db in
            try db.execute(sql: """
                INSERT INTO friend_seqs (user_id, practice, seq) VALUES (?, ?, ?)
                ON CONFLICT (user_id, practice) DO UPDATE SET seq = MAX(seq, excluded.seq)
                """, arguments: [userID.uuidString.lowercased(), practice, seq])
        }
    }

    /// Marks pinned friends the server no longer lists as unlisted, keeping the
    /// pin: a server that drops someone and lists them again under another key
    /// must not get that key pinned as a first sight.
    public func keepFriends(_ userIDs: Set<UUID>, generation: Int? = nil) throws {
        try write(generation) { db in
            for f in try String.fetchAll(db, sql: "SELECT user_id FROM friends") {
                let listed = userIDs.contains(UUID(uuidString: f) ?? UUID())
                try db.execute(sql: "UPDATE friends SET listed = ? WHERE user_id = ?", arguments: [listed, f])
            }
        }
    }

    /// Makes the public set follow the server's: practices it publishes for this
    /// account become public here (another phone, or a restore, made them public),
    /// with the server's seq; ones published before (seq above 0) that it no
    /// longer lists were made private elsewhere and become private here.
    public func mergePublished(_ seqs: [String: Int64], generation: Int? = nil) throws {
        try write(generation) { db in
            // Published before (seq above 0) but no longer listed: made private on
            // another phone, so private here too. Seq 0 was never published yet.
            for practice in try String.fetchAll(db, sql: "SELECT practice_id FROM public_streaks WHERE seq > 0")
            where seqs[practice] == nil {
                try db.execute(sql: "DELETE FROM public_streaks WHERE practice_id = ?", arguments: [practice])
            }
            for (practice, seq) in seqs where try Int.fetchOne(db, sql: "SELECT 1 FROM practices WHERE id = ?", arguments: [practice]) != nil {
                try db.execute(sql: """
                    INSERT INTO public_streaks (practice_id, seq) VALUES (?, ?)
                    ON CONFLICT (practice_id) DO UPDATE SET seq = MAX(seq, excluded.seq)
                    """, arguments: [practice, seq])
            }
        }
    }

    public func isPublic(_ practiceID: String) throws -> Bool {
        try writer.read { try Int.fetchOne($0, sql: "SELECT 1 FROM public_streaks WHERE practice_id = ?", arguments: [practiceID]) != nil }
    }

    // MARK: - Sync

    /// The account this phone syncs with, once there is one.
    public func syncState() throws -> SyncState? {
        try writer.read { db in
            try Row.fetchOne(db, sql: "SELECT * FROM sync_state WHERE id = 1").map {
                SyncState(userID: UUID(uuidString: $0["user_id"]) ?? UUID(), keyVersion: $0["key_version"], cursor: $0["cursor"])
            }
        }
    }

    public func saveSyncState(_ state: SyncState, generation: Int? = nil) throws {
        try write(generation) { db in
            try db.execute(sql: "INSERT OR REPLACE INTO sync_state (id, user_id, key_version, cursor) VALUES (1, ?, ?, ?)",
                           arguments: [state.userID.uuidString.lowercased(), state.keyVersion, state.cursor])
        }
    }

    /// Every session id this phone has, deleted ones included: a deletion not yet
    /// pushed must not come back from the server's older copy.
    public func allSessionIDs() throws -> Set<UUID> {
        try writer.read { db in
            Set(try String.fetchAll(db, sql: "SELECT id FROM sessions").compactMap(UUID.init(uuidString:)))
        }
    }

    /// Sessions changed here since the server last acknowledged them, deletions
    /// included; a session in its undo window never goes up.
    public func dirtySessions() throws -> [SyncRecord] {
        try writer.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM sessions WHERE dirty = 1 AND pending_until IS NULL ORDER BY updated_at, id")
                .map(SyncRecord.init(row:))
        }
    }

    /// Marks a session synced, unless it changed again after `updatedAt` was read.
    public func markSynced(_ id: UUID, updatedAt: Date, generation: Int? = nil) throws {
        try write(generation) { db in
            try db.execute(sql: "UPDATE sessions SET dirty = 0 WHERE id = ? AND updated_at = ?",
                           arguments: [id.uuidString.lowercased(), updatedAt])
        }
    }

    /// Gives every session whose id is not a UUIDv7 (logged by builds before sync,
    /// which used version 4) a new v7 id from its logging time. Safe because such a
    /// session never reached the server, which accepts only v7; nothing else refers
    /// to a session's id. Returns how many were re-keyed.
    @discardableResult
    public func rekeyLegacySessionIDs() throws -> Int {
        try writer.write { db in
            var n = 0
            for row in try Row.fetchAll(db, sql: "SELECT id, logged_at FROM sessions") {
                guard let id = UUID(uuidString: row["id"]), !id.isV7 else { continue }
                let loggedAt: Date = row["logged_at"]
                try db.execute(sql: "UPDATE sessions SET id = ?, dirty = 1 WHERE id = ?",
                               arguments: [UUID.v7(at: loggedAt).uuidString.lowercased(), id.uuidString.lowercased()])
                n += 1
            }
            return n
        }
    }

    /// Forgets the account this phone synced with (signing out, or switching to
    /// another account): its sync state and friends' pins go; the sessions stay,
    /// marked dirty, as in local mode, and so do the practices made public.
    public func clearSyncState() throws {
        generationLock.withLock { generationValue += 1 }
        try writer.write { db in
            try db.execute(sql: "DELETE FROM sync_state; DELETE FROM friends; DELETE FROM friend_seqs; UPDATE public_streaks SET seq = 0; UPDATE sessions SET dirty = 1; UPDATE practices SET dirty = 1, record_at = NULL;")
        }
    }

    /// Erases another account's practice before signing in to a new one: the
    /// practices, sessions and streaks, the sync state and friends. Preferences
    /// (language, reminders, onboarding) stay.
    public func erasePractice() throws {
        generationLock.withLock { generationValue += 1 }
        try writer.write { db in
            try db.execute(sql: "DELETE FROM sessions; DELETE FROM streak_seeds; DELETE FROM public_streaks; DELETE FROM practices; DELETE FROM sync_state; DELETE FROM friends; DELETE FROM friend_seqs;")
        }
    }

    /// Marks every session dirty: after a key rotation or a server restore, everything is pushed again.
    public func markAllDirty() throws {
        try writer.write { db in try db.execute(sql: "UPDATE sessions SET dirty = 1; UPDATE practices SET dirty = 1") }
    }

    /// Deletes a session as a mark, so the deletion syncs.
    public func delete(session id: UUID, at now: Date = Date()) throws {
        try writer.write { db in
            let stamp = try Self.nextStamp(for: id, db, now: now)
            // A pending row is Undo's to delete (discardPending), never as a mark that would sync.
            try db.execute(sql: "UPDATE sessions SET deleted_at = ?, updated_at = ?, dirty = 1 WHERE id = ? AND pending_until IS NULL",
                           arguments: [stamp, stamp, id.uuidString.lowercased()])
        }
    }

    /// A change's time: now, but always after the row's last change, so a local
    /// edit made after pulling a newer remote one (or after the clock moved back)
    /// still wins under last-write-wins.
    /// Sync compares times to the millisecond, the precision sealed and sent.
    static func millis(_ date: Date) -> Int64 { Int64((date.timeIntervalSince1970 * 1000).rounded()) }

    static func nextStamp(for id: UUID, _ db: Database, now: Date = Date()) throws -> Date {
        let last = try Date.fetchOne(db, sql: "SELECT updated_at FROM sessions WHERE id = ?", arguments: [id.uuidString.lowercased()])
        guard let last, last >= now else { return now }
        return last.addingTimeInterval(0.001)
    }

    /// Bumped by `eraseAll`: a sync that started before an erase (or a sign-out)
    /// checks it before every write, so it never writes the old account back.
    public var generation: Int { generationLock.withLock { generationValue } }
    private let generationLock = NSLock()
    private var generationValue = 0

    /// Thrown by a write that names a generation `eraseAll` has since ended.
    public struct Erased: Error { public init() {} }

    /// A write that runs only if no erase happened since `generation` was read.
    /// The check is inside the transaction, so an erase cannot slip in between.
    func write<T>(_ generation: Int?, _ body: (Database) throws -> T) throws -> T {
        try writer.write { db in
            if let generation, generation != self.generation { throw Erased() }
            return try body(db)
        }
    }

    /// Applies a deletion from the server that carries no content (a tombstone
    /// may omit everything but its times): marks the session deleted if the
    /// deletion is newer. Returns whether anything changed.
    @discardableResult
    public func applyRemoteDeletion(_ id: UUID, updatedAt: Date, deletedAt: Date, generation: Int? = nil) throws -> Bool {
        try write(generation) { db in
            let key = id.uuidString.lowercased()
            // A pending row is left alone, as in applyRemote.
            guard let local = try Date.fetchOne(db, sql: "SELECT updated_at FROM sessions WHERE id = ? AND pending_until IS NULL", arguments: [key]),
                  Self.millis(local) < Self.millis(updatedAt) else { return false }
            try db.execute(sql: "UPDATE sessions SET deleted_at = ?, updated_at = ?, dirty = 0 WHERE id = ?",
                           arguments: [deletedAt, updatedAt, key])
            return true
        }
    }

    /// Applies a session from the server: the newer write wins (a local change made
    /// later stays and is pushed); a practice this phone does not track yet is
    /// added, from the catalogue or as a custom practice with the session's name.
    /// Returns whether anything changed.
    @discardableResult
    public func applyRemote(_ r: SyncRecord, practiceName: String? = nil, generation: Int? = nil) throws -> Bool {
        try write(generation) { db in
            let id = r.session.id.uuidString.lowercased()
            // A session in its undo window is this phone's alone: nothing from the server touches it.
            if try Int.fetchOne(db, sql: "SELECT 1 FROM sessions WHERE id = ? AND pending_until IS NOT NULL", arguments: [id]) != nil {
                return false
            }
            let local = try Date.fetchOne(db, sql: "SELECT updated_at FROM sessions WHERE id = ?", arguments: [id])
            if let local, Self.millis(local) >= Self.millis(r.updatedAt) { return false }
            // A deletion of a session this phone never had changes nothing here.
            if local == nil, r.deletedAt != nil { return false }
            if try Int.fetchOne(db, sql: "SELECT 1 FROM practices WHERE id = ?", arguments: [r.session.practiceID]) == nil {
                let order = try Int.fetchOne(db, sql: "SELECT COALESCE(MAX(sort_order) + 1, 0) FROM practices") ?? 0
                let practice = Catalogue.builtIn.first { $0.id == r.session.practiceID }
                    ?? Practice(id: r.session.practiceID, name: practiceName ?? r.session.practiceID, group: .anyTime,
                                target: nil, streakOnlyAllowed: true, isCustom: true)
                try Self.upsert(TrackedPractice(practice: practice, streakOnly: practice.streakOnlyByDefault, sortOrder: order), db)
            }
            let s = r.session
            try db.execute(sql: """
                INSERT INTO sessions (id, practice_id, amount, started_at, start_exact, time_zone, chosen_day,
                                      logged_at, updated_at, deleted_at, correction, dirty)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0)
                ON CONFLICT (id) DO UPDATE SET
                    practice_id = excluded.practice_id, amount = excluded.amount, started_at = excluded.started_at,
                    start_exact = excluded.start_exact, time_zone = excluded.time_zone, chosen_day = excluded.chosen_day,
                    logged_at = excluded.logged_at, updated_at = excluded.updated_at, deleted_at = excluded.deleted_at,
                    correction = excluded.correction, dirty = 0
                """, arguments: [id, s.practiceID, s.amount, s.startedAt, s.startExact, s.timeZoneID,
                                 s.chosenDay?.description, s.loggedAt, r.updatedAt, r.deletedAt, s.correction])
            return true
        }
    }

    /// Inserts or updates a practice. A change by hand (`edited`) stamps the
    /// settings time when a setting differs from the stored row (docs/crypto.md,
    /// Practice record); a merged record brings its own (`settingsAt`).
    static func upsert(_ p: TrackedPractice, _ db: Database, edited: Bool = false, settingsAt: Int64? = nil) throws {
        let q = p.practice
        var stamp = settingsAt
        if stamp == nil, edited {
            let stored = try Row.fetchOne(db, sql: "SELECT * FROM practices WHERE id = ?", arguments: [q.id]).map(TrackedPractice.init(row:))
            if stored.map({ $0.settingsDiffer(from: p) }) ?? true { stamp = millis(Date()) }
        }
        try db.execute(sql: """
            INSERT INTO practices (id, name, second_name, grp, target, streak_only_allowed, streak_only,
                                   mala_size, is_custom, opening_count, archived, sort_order, settings_at, changed_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT (id) DO UPDATE SET
                name = excluded.name, second_name = excluded.second_name, grp = excluded.grp,
                target = excluded.target, streak_only_allowed = excluded.streak_only_allowed,
                streak_only = excluded.streak_only, mala_size = excluded.mala_size,
                is_custom = excluded.is_custom, opening_count = excluded.opening_count,
                archived = excluded.archived, sort_order = excluded.sort_order, dirty = 1,
                settings_at = CASE WHEN ? IS NULL THEN practices.settings_at ELSE excluded.settings_at END,
                changed_at = excluded.changed_at
            """, arguments: [q.id, q.name, q.secondName, q.group.rawValue, q.target, q.streakOnlyAllowed, p.streakOnly,
                             q.malaSize, q.isCustom, p.openingCount, p.archived, p.sortOrder, stamp ?? 0,
                             try nextPracticeStamp(q.id, db), stamp])
    }

    /// When a practice changes: now, but always after its last change, so a push
    /// marks it clean only if nothing changed since.
    static func nextPracticeStamp(_ id: String, _ db: Database) throws -> Int64 {
        let now = millis(Date())
        guard let last = try Int64.fetchOne(db, sql: "SELECT changed_at FROM practices WHERE id = ?", arguments: [id]),
              last >= now else { return now }
        return last + 1
    }

    // MARK: - Practice records

    struct RecordRow {
        let settingsAt: Int64
        let changedAt: Int64
        let recordAt: Int64?
    }

    /// This phone's state of a practice as a record, without its time; nil if it does not track it.
    static func localRecord(_ practice: String, _ db: Database) throws -> (PracticeRecord, RecordRow)? {
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM practices WHERE id = ?", arguments: [practice]) else { return nil }
        let p = TrackedPractice(row: row)
        let seed = try Row.fetchOne(db, sql: "SELECT * FROM streak_seeds WHERE practice_id = ?", arguments: [practice]).map(StreakSeed.init(row:))
        let r = RecordRow(settingsAt: row["settings_at"], changedAt: row["changed_at"], recordAt: row["record_at"])
        return (PracticeRecord(p, seed: seed, settingsAt: r.settingsAt), r)
    }

    /// Practices whose record changed here since the server last acknowledged it.
    public func dirtyPracticeRecords() throws -> [DirtyRecord] {
        try writer.read { db in
            try String.fetchAll(db, sql: "SELECT id FROM practices WHERE dirty = 1 ORDER BY sort_order, id").compactMap { id in
                try Self.localRecord(id, db).map { DirtyRecord(record: $0.0, changedAt: $0.1.changedAt, sentAt: $0.1.recordAt) }
            }
        }
    }

    /// Marks a practice's record sent at `updatedAt`, and clean unless it changed again after `changedAt`.
    public func markRecordSynced(_ practice: String, changedAt: Int64, updatedAt: Int64, generation: Int? = nil) throws {
        try write(generation) { db in
            try db.execute(sql: "UPDATE practices SET record_at = MAX(COALESCE(record_at, 0), ?) WHERE id = ?", arguments: [updatedAt, practice])
            try db.execute(sql: "UPDATE practices SET dirty = 0 WHERE id = ? AND changed_at = ?", arguments: [practice, changedAt])
        }
    }

    /// Merges a practice record from the server into this phone's state
    /// (`PracticeRecord.merge`), adding the practice if this phone does not track
    /// it. It stays dirty when the merge differs from what came, so the server
    /// gets the merge. Returns whether anything changed here.
    @discardableResult
    public func applyRemoteRecord(_ record: PracticeRecord, generation: Int? = nil) throws -> Bool {
        try write(generation) { db in
            let local = try Self.localRecord(record.practice, db)
            let merged = local.map { PracticeRecord.merge($0.0, record) } ?? record
            let changed = local == nil || merged.content != local?.0.content
            if changed { try Self.writeRecord(merged, db) }
            try db.execute(sql: "UPDATE practices SET record_at = MAX(COALESCE(record_at, 0), ?) WHERE id = ?",
                           arguments: [record.updatedAt, record.practice])
            if merged.content == record.content {
                // The server holds exactly this state now.
                try db.execute(sql: "UPDATE practices SET dirty = 0 WHERE id = ?", arguments: [record.practice])
            } else {
                // This phone knew more: the merge goes up on the next push.
                try db.execute(sql: "UPDATE practices SET dirty = 1, changed_at = ? WHERE id = ?",
                               arguments: [try Self.nextPracticeStamp(record.practice, db), record.practice])
            }
            return changed
        }
    }

    /// Writes a merged record into the practice and its seed.
    static func writeRecord(_ r: PracticeRecord, _ db: Database) throws {
        let known = try Row.fetchOne(db, sql: "SELECT * FROM practices WHERE id = ?", arguments: [r.practice]).map(TrackedPractice.init(row:))
        var practice = known?.practice ?? Catalogue.builtIn.first { $0.id == r.practice }
            ?? Practice(id: r.practice, name: r.practiceName ?? r.practice, group: .anyTime, target: nil,
                        streakOnlyAllowed: true, isCustom: true)
        if practice.isCustom, let name = r.practiceName { practice.name = name }
        practice.target = r.target.flatMap { $0 > 0 ? $0 : nil }
        practice.malaSize = r.malaSize.flatMap { $0 > 0 ? $0 : nil }
        try upsert(TrackedPractice(practice: practice, streakOnly: r.streakOnly, openingCount: r.openingCount,
                                   archived: r.archived, sortOrder: r.order), db, settingsAt: r.settingsAt)
        guard let seed = r.seed?.streakSeed(practice: r.practice) else { return }
        try db.execute(sql: "INSERT OR REPLACE INTO streak_seeds (practice_id, days, longest, last_day, time_zone) VALUES (?, ?, ?, ?, ?)",
                       arguments: [seed.practiceID, seed.days, seed.longest, seed.lastDay.description, seed.timeZoneID])
    }
}

/// Keeps a snapshot observation alive; the app needs no GRDB import to hold it.
public final class SnapshotObservation {
    private let cancellable: AnyDatabaseCancellable
    init(_ cancellable: AnyDatabaseCancellable) { self.cancellable = cancellable }
    public func cancel() { cancellable.cancel() }
}

/// Everything the UI shows, read in one transaction.
public struct Snapshot: Equatable, Sendable {
    public var practices: [TrackedPractice]
    public var sessions: [Session]
    public var seeds: [StreakSeed]
    public var preferences: Preferences
    /// Practices whose streak friends see.
    public var publicPractices: Set<String>
    /// Sessions still in their undo window, with when it closes. They are in
    /// `sessions`, so every number on screen includes them; nothing that leaves
    /// the phone (sync, public streaks, the export) does.
    public var pending: [UUID: Date]

    public init(practices: [TrackedPractice] = [], sessions: [Session] = [], seeds: [StreakSeed] = [],
                preferences: Preferences = Preferences(), publicPractices: Set<String> = [], pending: [UUID: Date] = [:]) {
        self.practices = practices
        self.sessions = sessions
        self.seeds = seeds
        self.preferences = preferences
        self.publicPractices = publicPractices
        self.pending = pending
    }

    /// Final sessions only: what may leave the phone.
    public var withoutPending: Snapshot {
        guard !pending.isEmpty else { return self }
        var s = self
        s.sessions = sessions.filter { pending[$0.id] == nil }
        s.pending = [:]
        return s
    }

    public var activePractices: [TrackedPractice] { practices.filter { !$0.archived } }

    public func sessions(of practiceID: String) -> [Session] { sessions.filter { $0.practiceID == practiceID } }

    public func seed(of practiceID: String) -> StreakSeed? { seeds.first { $0.practiceID == practiceID } }
}

/// Settings kept on the phone. Never synced as plaintext.
public struct Preferences: Codable, Equatable, Sendable {
    public var onboarded = false
    public var finishedShortRefuge = false
    public var finishedNgondro = false
    /// The number one mala counts as (1…10,000; 108 unless set); each practice can override it.
    public var malaSize = Preferences.standardMalaSize
    /// What a mala counts as until someone sets another number, and what Reset goes back to.
    public static let standardMalaSize = 108
    /// Minutes after local midnight for the streak-at-risk reminder; nil for none.
    public var reminderMinutes: Int?
    /// Lock screens show "A friend practised" instead of practice names.
    public var discreetNotifications = false
    /// "Shouldn't you be meditating?" an hour before the usual time of each practice.
    public var usualTimeNudge = false

    public init() {}

    // Every key is optional when reading, so a preferences row written by an older
    // or newer version still decodes: a missing key keeps its default, an unknown
    // one is ignored. Synthesised decoding would fail on any added field instead.
    enum CodingKeys: String, CodingKey {
        case onboarded, finishedShortRefuge, finishedNgondro, malaSize, reminderMinutes, discreetNotifications
        case usualTimeNudge
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Preferences()
        onboarded = try c.decodeIfPresent(Bool.self, forKey: .onboarded) ?? d.onboarded
        finishedShortRefuge = try c.decodeIfPresent(Bool.self, forKey: .finishedShortRefuge) ?? d.finishedShortRefuge
        finishedNgondro = try c.decodeIfPresent(Bool.self, forKey: .finishedNgondro) ?? d.finishedNgondro
        malaSize = try c.decodeIfPresent(Int.self, forKey: .malaSize) ?? d.malaSize
        reminderMinutes = try c.decodeIfPresent(Int.self, forKey: .reminderMinutes) ?? d.reminderMinutes
        discreetNotifications = try c.decodeIfPresent(Bool.self, forKey: .discreetNotifications) ?? d.discreetNotifications
        usualTimeNudge = try c.decodeIfPresent(Bool.self, forKey: .usualTimeNudge) ?? d.usualTimeNudge
    }
}

// MARK: - Rows

extension TrackedPractice {
    init(row: Row) {
        var practice = Practice(id: row["id"], name: row["name"], secondName: row["second_name"],
                                group: PracticeGroup(rawValue: row["grp"]) ?? .anyTime, target: row["target"],
                                streakOnlyAllowed: row["streak_only_allowed"], malaSize: row["mala_size"],
                                isCustom: row["is_custom"])
        // A built-in practice shows the catalogue's current name, second line, group
        // and whether it may be streak-only, so a change in an update reaches everyone
        // who already tracks it. The target, mala size and streak-only choice stay the
        // user's (a choice the practice no longer allows simply stops applying).
        if !practice.isCustom, let current = Catalogue.builtIn.first(where: { $0.id == practice.id }) {
            practice.name = current.name
            practice.secondName = current.secondName
            practice.group = current.group
            practice.streakOnlyAllowed = current.streakOnlyAllowed
        }
        self.init(practice: practice, streakOnly: row["streak_only"], openingCount: row["opening_count"],
                  archived: row["archived"], sortOrder: row["sort_order"])
    }
}

extension Session {
    init(row: Row) {
        let chosen: String? = row["chosen_day"]
        self.init(id: UUID(uuidString: row["id"]) ?? UUID(), practiceID: row["practice_id"], amount: row["amount"],
                  startedAt: row["started_at"], startExact: row["start_exact"], timeZoneID: row["time_zone"],
                  chosenDay: chosen.flatMap(CivilDate.init), loggedAt: row["logged_at"],
                  correction: row["correction"] ?? false)
    }
}

extension StreakSeed {
    init(row: Row) {
        let lastDay: String = row["last_day"]
        self.init(practiceID: row["practice_id"], days: row["days"], longest: row["longest"],
                  lastDay: CivilDate(lastDay) ?? CivilDate(year: 1970, month: 1, day: 1), timeZoneID: row["time_zone"])
    }
}

// MARK: - Sync records

/// The account a phone syncs with: the user, the practice-key version it holds,
/// and the cursor of its last read (`<generation>:<xid8>`).
public struct SyncState: Equatable, Sendable {
    public var userID: UUID
    public var keyVersion: Int
    public var cursor: String?

    public init(userID: UUID, keyVersion: Int, cursor: String? = nil) {
        self.userID = userID
        self.keyVersion = keyVersion
        self.cursor = cursor
    }
}

/// A friend as this phone pinned them.
public struct PinnedFriend: Equatable, Sendable {
    public var userID: UUID
    public var identityPublicKey: Data
    public var displayName: String
    public var pinnedAt: Date
    public var listed = true
}

/// A session as sync sees it: its content, when it last changed, and whether it is deleted.
public struct SyncRecord: Equatable, Sendable {
    public var session: Session
    public var updatedAt: Date
    public var deletedAt: Date?

    public init(session: Session, updatedAt: Date, deletedAt: Date? = nil) {
        self.session = session
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
    }

    init(row: Row) {
        let session = Session(row: row)
        self.init(session: session, updatedAt: row["updated_at"] ?? session.loggedAt, deletedAt: row["deleted_at"])
    }
}

/// A practice's record as this phone holds it, waiting to go up.
public struct DirtyRecord: Equatable, Sendable {
    public var record: PracticeRecord
    /// When the practice last changed here, to mark it clean only if it did not change again.
    public var changedAt: Int64
    /// The `updatedAt` of the record last sent or applied, which the next one must pass.
    public var sentAt: Int64?
}

extension TrackedPractice {
    /// Whether a practice's settings (what a practice record's settingsAt covers) differ.
    func settingsDiffer(from other: TrackedPractice) -> Bool {
        (practice.isCustom && practice.name != other.practice.name) || practice.target != other.practice.target
            || practice.malaSize != other.practice.malaSize || streakOnly != other.streakOnly
            || archived != other.archived || sortOrder != other.sortOrder
    }
}
