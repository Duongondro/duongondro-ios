import XCTest
@testable import DuongondroStore

final class CoverBundleTests: XCTestCase {
    private let validIDs: Set<String> = ["refuge", "dorje-sempa", "mandala", "guru-yoga", "8th-karmapa", "custom-1"]

    func testMatchesPracticeIDsWithPrefixesAndFolders() {
        XCTAssertEqual(CoverBundle.matchPracticeID(entryName: "dorje-sempa.jpg", validIDs: validIDs), "dorje-sempa")
        XCTAssertEqual(CoverBundle.matchPracticeID(entryName: "covers/cover_dorje_sempa.png", validIDs: validIDs), "dorje-sempa")
        XCTAssertEqual(CoverBundle.matchPracticeID(entryName: "cover-8th-karmapa.WEBP", validIDs: validIDs), "8th-karmapa")
        XCTAssertEqual(CoverBundle.matchPracticeID(entryName: "custom-1.jpeg", validIDs: validIDs), "custom-1")
        XCTAssertNil(CoverBundle.matchPracticeID(entryName: "__MACOSX/._refuge.jpg", validIDs: validIDs))
        XCTAssertNil(CoverBundle.matchPracticeID(entryName: ".DS_Store", validIDs: validIDs))
        XCTAssertNil(CoverBundle.matchPracticeID(entryName: "README.txt", validIDs: validIDs))
        XCTAssertNil(CoverBundle.matchPracticeID(entryName: "unknown.jpg", validIDs: validIDs))
    }

    func testImportsMatchingImagesFromZip() throws {
        var zip = ZipWriter()
        zip.add("covers/refuge.jpg", Data([1, 2, 3]))
        zip.add("covers/cover_dorje_sempa.png", Data([4, 5, 6]))
        zip.add("README.txt", Data("notes".utf8))
        zip.add("__MACOSX/._refuge.jpg", Data([9, 9]))

        var saved: [String: Int] = [:]
        let result = try CoverBundle.importZip(zip.finish()) { id, bytes in
            saved[id] = bytes.count
            return true
        }
        XCTAssertEqual(result, CoverBundle.Result(imported: 2, matchedIDs: ["refuge", "dorje-sempa"]))
        XCTAssertEqual(saved, ["refuge": 3, "dorje-sempa": 3])
    }
}
