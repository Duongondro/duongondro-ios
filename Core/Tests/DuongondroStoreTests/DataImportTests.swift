import XCTest
import DuongondroCore
@testable import DuongondroStore

final class DataImportTests: XCTestCase {
    private let now = ISO8601DateFormatter().date(from: "2026-12-15T10:00:00Z")!

    private func sampleSnapshot() -> Snapshot {
        let dorje = TrackedPractice(practice: Catalogue.builtIn.first { $0.id == "dorje-sempa" }!, openingCount: 10_000, sortOrder: 0)
        let custom = TrackedPractice(
            practice: Practice(id: "custom-1", name: "Evening Sitting", group: .anyTime, target: nil, streakOnlyAllowed: true, isCustom: true),
            streakOnly: true,
            sortOrder: 1
        )
        let s1 = Session(
            id: UUID(uuidString: "0193a1b2-c3d4-7000-8000-000000000001")!,
            practiceID: "dorje-sempa",
            amount: 108,
            startedAt: ISO8601DateFormatter().date(from: "2026-12-14T23:30:00Z")!,
            startExact: false,
            timeZoneID: "Europe/Warsaw",
            chosenDay: CivilDate(year: 2026, month: 12, day: 14),
            loggedAt: ISO8601DateFormatter().date(from: "2026-12-15T00:30:00Z")!,
            correction: false
        )
        let s2 = Session(
            id: UUID(uuidString: "0193a1b2-c3d4-7000-8000-000000000002")!,
            practiceID: "dorje-sempa",
            amount: -50,
            startedAt: ISO8601DateFormatter().date(from: "2026-12-15T08:00:00Z")!,
            startExact: true,
            timeZoneID: "Europe/Warsaw",
            chosenDay: nil,
            loggedAt: ISO8601DateFormatter().date(from: "2026-12-15T08:00:00Z")!,
            correction: true
        )
        let seed = StreakSeed(practiceID: "dorje-sempa", days: 27, longest: 54,
                              lastDay: CivilDate(year: 2026, month: 12, day: 13), timeZoneID: "Europe/Warsaw")
        var prefs = Preferences()
        prefs.onboarded = true
        prefs.finishedShortRefuge = true
        prefs.finishedNgondro = true
        return Snapshot(practices: [dorje, custom], sessions: [s1, s2], seeds: [seed], preferences: prefs)
    }

    func testRoundTripsJSONZipIntoEmptyDatabase() throws {
        let original = sampleSnapshot()
        let zip = try DataExport.zip(snapshot: original, server: nil, appVersion: "0.7", now: now)
        let parsed = try DataImport.parse(zip)

        let db = try AppDatabase.inMemory()
        let preview = DataImport.preview(parsed, against: try db.snapshot())
        XCTAssertEqual(preview.newPractices, 2)
        XCTAssertEqual(preview.newSessions, 2)
        XCTAssertTrue(preview.hasNewData)

        let result = try db.importBackup(parsed, now: now)
        XCTAssertEqual(result, ImportResult(practicesAdded: 2, sessionsAdded: 2))

        let restored = try db.snapshot()
        XCTAssertEqual(restored.practices.count, 2)
        XCTAssertEqual(restored.practices.first { $0.id == "dorje-sempa" }?.openingCount, 10_000)
        XCTAssertEqual(restored.practices.first { $0.id == "custom-1" }?.practice.isCustom, true)
        XCTAssertEqual(restored.sessions.count, 2)
        XCTAssertEqual(restored.sessions[0].chosenDay, CivilDate(year: 2026, month: 12, day: 14))
        XCTAssertTrue(restored.sessions[1].correction)
        XCTAssertEqual(restored.sessions[1].amount, -50)
        XCTAssertEqual(restored.seeds.count, 1)
        XCTAssertEqual(restored.seeds[0].days, 27)
        XCTAssertTrue(restored.preferences.finishedNgondro)
    }

    func testCSVZipWithEmbeddedManifestIsReimportable() throws {
        let original = sampleSnapshot()
        let content = ExportContent.build(snapshot: original, server: nil, local: nil, now: now)
        let manifest = try DataExport.practiceJSON(original, appVersion: "0.7", now: now)
        let csvZip = CSVExport.zip(content, practiceJSON: manifest)

        let parsed = try DataImport.parse(csvZip)
        XCTAssertEqual(parsed.practices.count, 2)
        XCTAssertEqual(parsed.sessions.count, 2)
    }

    func testMergeDeduplicatesExistingSessionsAndKeepsHigherOpeningCount() throws {
        let original = sampleSnapshot()
        let zip = try DataExport.zip(snapshot: original, server: nil, appVersion: "0.7", now: now)
        let parsed = try DataImport.parse(zip)

        let db = try AppDatabase.inMemory()
        let existingDorje = TrackedPractice(practice: Catalogue.builtIn.first { $0.id == "dorje-sempa" }!, openingCount: 2_000, sortOrder: 0)
        try db.save(existingDorje)
        try db.insert(original.sessions[0])

        let result = try db.importBackup(parsed, now: now)
        XCTAssertEqual(result, ImportResult(practicesAdded: 1, sessionsAdded: 1))

        let after = try db.snapshot()
        XCTAssertEqual(after.practices.first { $0.id == "dorje-sempa" }?.openingCount, 10_000)
        XCTAssertEqual(after.sessions.count, 2)

        let secondPreview = DataImport.preview(parsed, against: after, knownSessionIDs: try db.allSessionIDs())
        XCTAssertFalse(secondPreview.hasNewData)
    }

    func testRejectsZipWithoutPracticeJSON() {
        var zip = ZipWriter()
        zip.add("README.txt", Data("hello".utf8), modified: now)
        XCTAssertThrowsError(try DataImport.parse(zip.finish()))
    }
}
