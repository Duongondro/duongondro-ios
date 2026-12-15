import Foundation
import DuongondroCore

/// Imports a user-supplied `.zip` cover bundle into local-only cover storage.
/// Matches image files (`.jpg`, `.jpeg`, `.png`, `.webp`, `.heic`) by practice ID,
/// accepting optional `cover-` / `cover_` prefixes and `_` or `-` separators.
public enum CoverBundle {
    private static let imageExtensions: Set<String> = ["jpg", "jpeg", "png", "webp", "heic"]

    public struct Result: Equatable, Sendable {
        public let imported: Int
        public let matchedIDs: [String]
    }

    public static func matchPracticeID(entryName: String, validIDs: Set<String>) -> String? {
        guard !entryName.hasSuffix("/") else { return nil }
        let segments = entryName.split(separator: "/").map(String.init)
        guard !segments.contains(where: { $0 == "__MACOSX" || $0.hasPrefix(".") }) else { return nil }
        guard let fileName = segments.last, !fileName.isEmpty else { return nil }
        guard let dot = fileName.lastIndex(of: "."), dot > fileName.startIndex else { return nil }
        let ext = fileName[fileName.index(after: dot)...].lowercased()
        guard imageExtensions.contains(ext) else { return nil }
        let stem = fileName[..<dot].lowercased()
        if validIDs.contains(stem) { return stem }
        let stripped: String
        if stem.hasPrefix("cover-") { stripped = String(stem.dropFirst(6)) }
        else if stem.hasPrefix("cover_") { stripped = String(stem.dropFirst(6)) }
        else { stripped = stem }
        if validIDs.contains(stripped) { return stripped }
        let dashed = stripped.replacingOccurrences(of: "_", with: "-")
        if validIDs.contains(dashed) { return dashed }
        return nil
    }

    public static func importZip(
        _ data: Data,
        trackedIDs: Set<String> = [],
        save: (_ practiceID: String, _ imageData: Data) -> Bool
    ) throws -> Result {
        let validIDs = Set(Catalogue.builtIn.map(\.id)).union(trackedIDs)
        var matched: [String] = []
        for entry in try ZipReader.readAllEntries(from: data) {
            guard let id = matchPracticeID(entryName: entry.name, validIDs: validIDs),
                  !entry.data.isEmpty,
                  save(id, entry.data) else { continue }
            matched.append(id)
        }
        return Result(imported: matched.count, matchedIDs: matched)
    }
}
