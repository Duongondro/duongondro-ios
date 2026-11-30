import XCTest
import DuongondroCore
@testable import DuongondroStore

/// Practice records (docs/crypto.md in duongondro-api): the merge, the JSON, and a
/// restored phone taking the onboarding count and streak from the server.
final class PracticeRecordTests: XCTestCase {
    let seed = PracticeRecord.Seed(days: 44, lastDay: "2026-10-04", longest: 61, tz: "Europe/Warsaw")

    /// The original phone: onboarding count and streak, settings from before 0.6.
    var original: PracticeRecord {
        PracticeRecord(practice: "short-refuge", target: 11_111, order: 0, openingCount: 80_000, seed: seed, updatedAt: 10)
    }

    /// A phone restored later: defaults, nothing from onboarding.
    var restored: PracticeRecord { PracticeRecord(practice: "short-refuge", target: 11_111, order: 3, updatedAt: 20) }

    func mergedBothWays(_ a: PracticeRecord, _ b: PracticeRecord, file: StaticString = #filePath, line: UInt = #line) -> PracticeRecord {
        let ab = PracticeRecord.merge(a, b).content
        XCTAssertEqual(ab, PracticeRecord.merge(b, a).content, "the merge must not depend on which side is local", file: file, line: line)
        return ab
    }

    func testRestoredPhoneTakesTheOnboardingCountAndStreak() {
        let m = mergedBothWays(original, restored)
        XCTAssertEqual(m.openingCount, 80_000)
        XCTAssertEqual(m.seed, seed)
        XCTAssertEqual(m.order, 0, "between carried-over states, the phone that onboarded with counts wins the settings")
    }

    func testAChangeByHandWinsTheSettingsButNeverDropsTheCount() {
        var edited = restored
        edited.target = 10_000
        edited.settingsAt = 1_791_000_000_000
        let m = mergedBothWays(original, edited)
        XCTAssertEqual(m.target, 10_000)
        XCTAssertEqual(m.order, 3)
        XCTAssertEqual(m.openingCount, 80_000)
        XCTAssertEqual(m.seed, seed)
    }

    func testTheLaterSeedWins() {
        var older = seed
        older.lastDay = "2026-09-01"
        older.days = 100
        XCTAssertEqual(PracticeRecord.laterSeed(older, seed), seed)
        XCTAssertEqual(PracticeRecord.laterSeed(seed, older), seed)
        XCTAssertEqual(PracticeRecord.laterSeed(nil, seed), seed)
        XCTAssertNil(PracticeRecord.laterSeed(nil, nil))
    }

    /// The same bytes Android writes (its PracticeRecordTest has this string too).
    func testJSONHasSortedKeysAndOmitsAbsentFields() throws {
        let json = try PracticeRecord(practice: "16th-karmapa", streakOnly: true, updatedAt: 5).encoded()
        XCTAssertEqual(String(decoding: json, as: UTF8.self),
                       #"{"archived":false,"kind":"practice","openingCount":0,"order":0,"practice":"16th-karmapa","settingsAt":0,"streakOnly":true,"updatedAt":5}"#)
        XCTAssertTrue(PracticeRecord.isRecord(json))
        XCTAssertEqual(try PracticeRecord.decode(json), PracticeRecord(practice: "16th-karmapa", streakOnly: true, updatedAt: 5))
    }

    func testARestoredPhoneGetsTheCountTheStreakAndTheSettings() throws {
        let db = try AppDatabase.inMemory()
        XCTAssertTrue(try db.applyRemoteRecord(original))
        let snap = try db.snapshot()
        let p = try XCTUnwrap(snap.practices.first { $0.id == "short-refuge" })
        XCTAssertEqual(p.openingCount, 80_000)
        XCTAssertEqual(p.practice.target, 11_111)
        XCTAssertEqual(snap.seed(of: "short-refuge")?.days, 44)
        // It holds exactly what the server has: nothing to send back.
        XCTAssertTrue(try db.dirtyPracticeRecords().isEmpty)
    }

    func testAPhoneThatKnowsMoreSendsTheMerge() throws {
        let db = try AppDatabase.inMemory()
        try db.applyRemoteRecord(original)
        var poorer = restored
        poorer.updatedAt = 30
        XCTAssertFalse(try db.applyRemoteRecord(poorer), "the richer local state stays")
        let dirty = try db.dirtyPracticeRecords()
        XCTAssertEqual(dirty.map(\.record.openingCount), [80_000])
        XCTAssertEqual(dirty.first?.sentAt, 30, "the next record must pass the one just applied")
    }

    func testAChangeByHandStampsTheSettingsAndMarksThePracticeDirty() throws {
        let db = try AppDatabase.inMemory()
        try db.applyRemoteRecord(original)
        var p = try XCTUnwrap(try db.snapshot().practices.first)
        p.archived = true
        try db.save(p)
        let dirty = try XCTUnwrap(try db.dirtyPracticeRecords().first)
        XCTAssertTrue(dirty.record.archived)
        XCTAssertGreaterThan(dirty.record.settingsAt, 0)
        try db.markRecordSynced("short-refuge", changedAt: dirty.changedAt, updatedAt: 40)
        XCTAssertTrue(try db.dirtyPracticeRecords().isEmpty)
    }
}
