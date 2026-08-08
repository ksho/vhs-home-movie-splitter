import Foundation

/// Builds output filenames.
///
/// Shape is `YYYY-MM-DD_Event-Name_NN.ext`. The date leads so a folder sorts
/// chronologically; the event name is kept because it is information you
/// already took the trouble to record; the index disambiguates several
/// recordings from one tape.
///
/// A date that came from the source file's own timestamp is not a real
/// recording date, so it is marked `_undated` rather than passed off as one.
public struct SegmentNamer {

    public var maximumEventNameLength: Int

    public init(maximumEventNameLength: Int = 60) {
        self.maximumEventNameLength = maximumEventNameLength
    }

    /// Names every segment, resolving collisions so nothing silently
    /// overwrites anything else.
    public func filenames(
        for segments: [Segment],
        fileExtension: String,
        fallbackDate: Date? = nil
    ) -> [String] {
        var used = Set<String>()
        var results: [String] = []
        let width = max(2, String(segments.count).count)

        for (offset, segment) in segments.enumerated() {
            let base = baseName(
                for: segment,
                index: offset + 1,
                indexWidth: width,
                fallbackDate: fallbackDate
            )
            var candidate = "\(base).\(fileExtension)"
            var suffix = 2
            while used.contains(candidate.lowercased()) {
                candidate = "\(base)-\(suffix).\(fileExtension)"
                suffix += 1
            }
            used.insert(candidate.lowercased())
            results.append(candidate)
        }

        return results
    }

    func baseName(
        for segment: Segment,
        index: Int,
        indexWidth: Int,
        fallbackDate: Date?
    ) -> String {
        let resolved = segment.date ?? Self.fallbackStamp(from: fallbackDate)

        var parts: [String] = []
        parts.append(resolved?.stamp.isoDate ?? "undated")

        if let event = segment.eventName.flatMap({ Self.slug($0, limit: maximumEventNameLength) }) {
            parts.append(event)
        }

        parts.append(String(format: "%0\(indexWidth)d", index))

        // Anything that is a guess says so: `est` for a date inferred from a
        // tape-spanning label, `undated` for the file's own timestamp.
        if let marker = resolved?.source.marker {
            parts.append(marker)
        }

        return parts.joined(separator: "_")
    }

    /// The source file's modification date, used only when nothing better
    /// exists. Always flagged.
    public static func fallbackStamp(from date: Date?) -> DatedStamp? {
        guard let date else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        guard let year = parts.year, let month = parts.month, let day = parts.day else { return nil }
        return DatedStamp(
            stamp: BurnInStamp(year: year, month: month, day: day),
            source: .fileCreation,
            confidence: 0
        )
    }

    /// Turns free text into a filename-safe fragment: `Marching Band` becomes
    /// `Marching-Band`.
    public static func slug(_ text: String, limit: Int = 60) -> String? {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: " -'&+"))
        let filtered = String(text.unicodeScalars.map { allowed.contains($0) ? Character($0) : " " })

        let words = filtered
            .components(separatedBy: .whitespaces)
            .filter { !$0.isEmpty }
        guard !words.isEmpty else { return nil }

        var slug = words.joined(separator: "-")
        while slug.contains("--") {
            slug = slug.replacingOccurrences(of: "--", with: "-")
        }
        slug = slug.trimmingCharacters(in: CharacterSet(charactersIn: "-'& "))

        if slug.count > limit {
            slug = String(slug.prefix(limit))
            // Do not end mid-word.
            if let lastDash = slug.lastIndex(of: "-"), slug.distance(from: slug.startIndex, to: lastDash) > limit / 2 {
                slug = String(slug[slug.startIndex..<lastDash])
            }
            slug = slug.trimmingCharacters(in: CharacterSet(charactersIn: "-'& "))
        }

        return slug.isEmpty ? nil : slug
    }
}
