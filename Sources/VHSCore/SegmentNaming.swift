import Foundation

/// Builds output filenames.
///
/// A segment is named by its date only when that date was actually read off
/// the picture (or typed in by a person):
///
///     1992-04-05 - 03.mp4
///
/// Otherwise it keeps the source file's own name, which is the only honest
/// label available, plus its position on the tape:
///
///     08. Home Movies 7-6-90 - 12-12-90 - 03.mp4
///
/// A segment a person has named keeps that name in place of the date or the
/// source name:
///
///     Grandma's birthday - 03.mp4
///
/// No guessed dates. The number is always the segment's position on the tape,
/// so files from one tape keep their order whichever form their name takes.
public struct SegmentNamer {

    public init() {}

    /// Names every segment. Results are unique among themselves and against
    /// `taken` (compared case-insensitively, as the file system does).
    public func filenames(
        for segments: [Segment],
        fileExtension: String,
        sourceName: String,
        avoiding taken: Set<String> = []
    ) -> [String] {
        var used = Set(taken.map { $0.lowercased() })
        var results: [String] = []
        let width = max(2, String(segments.count).count)
        let fallback = Self.sanitised(sourceName) ?? "Untitled"

        for (offset, segment) in segments.enumerated() {
            // A typed name wins, then a date that was read, then the source.
            var label = fallback
            if let dateLabel = Self.readDate(of: segment)?.isoDate {
                label = dateLabel
            }
            if let typed = Self.sanitisedName(segment.name) {
                label = typed
            }
            let base = "\(label) - " + String(format: "%0\(width)d", offset + 1)

            var candidate = "\(base).\(fileExtension)"
            var suffix = 2
            while used.contains(candidate.lowercased()) {
                candidate = "\(base) (\(suffix)).\(fileExtension)"
                suffix += 1
            }
            used.insert(candidate.lowercased())
            results.append(candidate)
        }

        return results
    }

    /// The names a tape's enabled segments will be written under in
    /// `directory`. Both the dry run and the real export call this, so the
    /// two cannot disagree. The folder is read once, so a file already there
    /// is never overwritten; a folder that does not exist yet is empty.
    public func outputFilenames(for analysis: TapeAnalysis, in directory: URL) -> [String] {
        let existing = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return filenames(
            for: analysis.segments.filter(\.isEnabled),
            fileExtension: analysis.info.passthroughFileExtension,
            sourceName: analysis.sourceURL.deletingPathExtension().lastPathComponent,
            avoiding: Set(existing)
        )
    }

    /// The segment's date, if it is one that was read rather than inferred.
    public static func readDate(of segment: Segment) -> BurnInStamp? {
        guard let date = segment.date else { return nil }
        switch date.source {
        case .burnIn, .manual: return date.stamp
        }
    }

    /// The longest a typed name may be, in characters, so the whole filename
    /// stays well inside what the file system allows.
    static let longestName = 100

    /// A name typed in during review, made safe to use as a filename. Nil when
    /// nothing usable is left, so the segment falls back to its date or the
    /// source name.
    static func sanitisedName(_ name: String?) -> String? {
        guard let name else { return nil }
        let printable = String(name.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
        guard let cleaned = sanitised(printable) else { return nil }
        if cleaned.count <= longestName { return cleaned }
        let cut = String(cleaned.prefix(longestName))
        return cut.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A source name made safe to reuse as a filename. Only the characters a
    /// Mac file system cannot hold are replaced; everything else is kept as
    /// the person wrote it.
    public static func sanitised(_ name: String) -> String? {
        let cleaned = name
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmed = cleaned.hasPrefix(".") ? String(cleaned.drop { $0 == "." }) : cleaned
        return trimmed.isEmpty ? nil : trimmed
    }
}
