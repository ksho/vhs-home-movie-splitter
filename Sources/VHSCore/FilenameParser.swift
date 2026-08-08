import Foundation

public struct ParsedFilename: Equatable, Sendable {
    /// Leading catalogue number — `07`, `20A`. Not part of the event name.
    public var tapeNumber: String?
    /// What the label says about when the tape was recorded. Usually a span
    /// covering the whole cassette rather than a date for any one recording.
    public var range: FilenameDateRange?
    /// Whatever is left once the number, date and boilerplate are removed.
    public var eventName: String?

    public init(
        tapeNumber: String? = nil,
        range: FilenameDateRange? = nil,
        eventName: String? = nil
    ) {
        self.tapeNumber = tapeNumber
        self.range = range
        self.eventName = eventName
    }

    /// The one case where a filename dates a recording rather than bounding
    /// it: a label naming a single exact day.
    public var stamp: BurnInStamp? { range?.singleExactDate }
}

/// Recovers catalogue number, date span and event name from a source filename.
///
/// Real labels look like:
///
///     07. Home Movies 2-24-90 -.mp4
///     08. Home Movies 7-6-90 - 12-12-90.mp4
///     12. Home Movies 8-17-91 and 9-6-91.mp4
///     19. Home Movies 8-93 - 12-25-93.mp4
///     20A. Home Movies 2-19-94 only Alice Shouler's 60th Bday.mp4
///     35. Home Movies St. Patrick's Christmas Show 12-2001.mp4
///
/// So: a leading number, a phrase repeated on every file, and a date that is
/// usually a *span* written at whatever precision the writer bothered with.
/// Taking the first date and calling it the recording date would mislabel
/// every recording on the tape but the first.
public enum FilenameParser {

    /// Phrases appearing on every file in a collection, carrying no
    /// information. Overridable because the phrase is whatever the person
    /// doing the transfer happened to type.
    public static let defaultIgnoredPhrases = [
        "Home Movies", "Home Movie", "Home Videos", "Home Video",
    ]

    private static let cameraPrefixes = [
        "MVI", "DSC", "IMG", "VID", "CLIP", "MOVIE", "MOV", "MVC", "GOPR", "DJI", "PICT",
    ]

    private static let cameraNamePattern =
        "^(\(cameraPrefixes.joined(separator: "|")))[-_]?[0-9]+$"

    /// Tokens describing the transfer rather than the content.
    private static let boilerplate: Set<String> = [
        "VHS", "TAPE", "MP4", "MOV", "AVI", "MPG", "MPEG", "DV",
        "CONVERTED", "CAPTURE", "CAPTURED", "SCAN", "SCANNED",
        "DIGITIZED", "DIGITISED", "TRANSFER", "COPY", "FINAL",
    ]

    /// Words that join a date to what follows it, and mean nothing once the
    /// date is gone. Only stripped from the front, so `Mom and Dad` survives.
    private static let leadingQualifiers: Set<String> = [
        "ONLY", "AND", "TO", "OR", "PLUS", "THRU", "THROUGH",
    ]

    private static let monthWord = "(JAN|FEB|MAR|APR|MAY|JUN|JUL|AUG|SEP|OCT|NOV|DEC)[A-Z]*"

    // MARK: - Entry points

    public static func parse(
        _ url: URL,
        numericOrder: NumericDateOrder = .monthDayYear,
        ignoredPhrases: [String] = defaultIgnoredPhrases
    ) -> ParsedFilename {
        parse(
            basename: url.deletingPathExtension().lastPathComponent,
            numericOrder: numericOrder,
            ignoredPhrases: ignoredPhrases
        )
    }

    public static func parse(
        basename: String,
        numericOrder: NumericDateOrder = .monthDayYear,
        ignoredPhrases: [String] = defaultIgnoredPhrases
    ) -> ParsedFilename {
        // The catalogue number goes first, before anything can mistake `07.`
        // for part of a date.
        var text = basename
        var tapeNumber: String?
        if let match = regexMatches("^\\s*([0-9]{1,3}[A-Za-z]?)\\s*[.)\\-]\\s+", in: text).first,
           let number = match.value(at: 1), let range = match.range(at: 0) {
            tapeNumber = number.uppercased()
            text = (text as NSString).replacingCharacters(in: range, with: "")
        }

        for phrase in ignoredPhrases {
            text = text.replacingOccurrences(of: phrase, with: " ", options: [.caseInsensitive])
        }

        let hits = findDates(in: text, numericOrder: numericOrder)
        let (range, remainder) = buildRange(from: hits, in: text)

        return ParsedFilename(
            tapeNumber: tapeNumber,
            range: range,
            eventName: cleanEventName(remainder)
        )
    }

    // MARK: - Range assembly

    private struct DateHit {
        var date: PartialDate
        var range: NSRange
    }

    private static func buildRange(
        from hits: [DateHit],
        in text: String
    ) -> (FilenameDateRange?, String) {
        let source = text as NSString

        guard let first = hits.first else { return (nil, text) }

        if hits.count >= 2 {
            let second = hits[1]
            // Excise everything from the first date through the second, which
            // takes the connector with it — `8-17-91 and 9-6-91` leaves nothing
            // behind, rather than a stray `and`.
            let span = NSRange(
                location: first.range.location,
                length: second.range.location + second.range.length - first.range.location
            )
            let remainder = source.replacingCharacters(in: span, with: " ")
            return (FilenameDateRange(start: first.date, end: second.date), remainder)
        }

        // One date. A dangling separator after it — `2-24-90 -` — means the
        // label ran out rather than that the tape holds a single day.
        let tailStart = first.range.location + first.range.length
        let tail = source
            .substring(from: min(tailStart, source.length))
            .trimmingCharacters(in: .whitespaces)
        let isOpenEnded = tail == "-" || tail == "–" || tail == "—"

        let remainderRange = isOpenEnded
            ? NSRange(location: first.range.location, length: source.length - first.range.location)
            : first.range
        let remainder = source.replacingCharacters(in: remainderRange, with: " ")

        return (
            FilenameDateRange(start: first.date, end: nil, isOpenEnded: isOpenEnded),
            remainder
        )
    }

    // MARK: - Date extraction

    /// Every date-like token in the text, in reading order, non-overlapping.
    private static func findDates(
        in text: String,
        numericOrder: NumericDateOrder
    ) -> [DateHit] {
        var accepted: [DateHit] = []

        // Most specific first. A later pattern is never allowed to claim
        // characters an earlier one already took.
        func consider(_ hit: DateHit) {
            let overlaps = accepted.contains { NSIntersectionRange($0.range, hit.range).length > 0 }
            if !overlaps { accepted.append(hit) }
        }

        // 1992-04-05, 19920405. Digit lookarounds rather than \b: underscores
        // are word characters, so \b never fires in `vhs_1992-06-14_x`.
        for match in regexMatches(
            "(?<![0-9])((?:19|20)[0-9]{2})[-._]?([0-9]{2})[-._]?([0-9]{2})(?![0-9])",
            in: text
        ) {
            guard let year = match.int(at: 1), let month = match.int(at: 2),
                  let day = match.int(at: 3), let range = match.range(at: 0),
                  isValidDate(year: year, month: month, day: day)
            else { continue }
            consider(DateHit(date: PartialDate(year: year, month: month, day: day), range: range))
        }

        // 12-25-91, 4-3-02, 7/6/90
        for match in regexMatches(
            "(?<![0-9])([0-9]{1,2})[-._/]([0-9]{1,2})[-._/]((?:19|20)?[0-9]{2})(?![0-9])",
            in: text
        ) {
            guard let a = match.int(at: 1), let b = match.int(at: 2),
                  let rawYear = match.int(at: 3), let range = match.range(at: 0),
                  let year = normaliseYear(rawYear)
            else { continue }

            let order: NumericDateOrder
            if a > 12 {
                order = .dayMonthYear
            } else if b > 12 {
                order = .monthDayYear
            } else {
                order = numericOrder
            }
            let month = order == .monthDayYear ? a : b
            let day = order == .monthDayYear ? b : a
            guard isValidDate(year: year, month: month, day: day) else { continue }
            consider(DateHit(date: PartialDate(year: year, month: month, day: day), range: range))
        }

        // Apr 5 1992
        for match in regexMatches(
            "(?<![A-Z0-9])\(monthWord)[-._ ]+([0-9]{1,2})(?:ST|ND|RD|TH)?[,._ -]+((?:19|20)[0-9]{2})(?![0-9])",
            in: text
        ) {
            guard let name = match.value(at: 1),
                  let month = BurnInDateParser.fuzzyMonthIndex(String(name.prefix(3))),
                  let day = match.int(at: 2), let year = match.int(at: 3),
                  let range = match.range(at: 0), isValidDate(year: year, month: month, day: day)
            else { continue }
            consider(DateHit(date: PartialDate(year: year, month: month, day: day), range: range))
        }

        // December 2001
        for match in regexMatches(
            "(?<![A-Z0-9])\(monthWord)[-._, ]+((?:19|20)[0-9]{2})(?![0-9])",
            in: text
        ) {
            guard let name = match.value(at: 1),
                  let month = BurnInDateParser.fuzzyMonthIndex(String(name.prefix(3))),
                  let year = match.int(at: 2), let range = match.range(at: 0)
            else { continue }
            consider(DateHit(date: PartialDate(year: year, month: month), range: range))
        }

        // 8-93, 5-97, 12-2001, 6-2000 — month and year, no day.
        //
        // A two-digit trailing value has to exceed 31 to be a year at all;
        // otherwise `12-25` would read as December 2025 instead of being left
        // alone for the day-bearing patterns above.
        for match in regexMatches(
            "(?<![0-9])([0-9]{1,2})[-._/]((?:19|20)[0-9]{2}|[0-9]{2})(?![0-9])",
            in: text
        ) {
            guard let month = match.int(at: 1), let rawYear = match.int(at: 2),
                  let yearText = match.value(at: 2), let range = match.range(at: 0),
                  (1...12).contains(month)
            else { continue }
            if yearText.count == 2 && rawYear <= 31 { continue }
            guard let year = normaliseYear(rawYear) else { continue }
            consider(DateHit(date: PartialDate(year: year, month: month), range: range))
        }

        return accepted.sorted { $0.range.location < $1.range.location }
    }

    // MARK: - Event name

    static func cleanEventName(_ raw: String) -> String? {
        // Tested whole first: `MVI_1234` only reads as a camera name before it
        // is split on the underscore.
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if !regexMatches(cameraNamePattern, in: trimmed).isEmpty { return nil }

        let separators = CharacterSet(charactersIn: "_-.()[]{}")
        var tokens = raw
            .components(separatedBy: separators)
            .flatMap { $0.components(separatedBy: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        // `2-19-94 only Alice Shouler's 60th Bday` leaves a leading `only`
        // once the date is gone.
        while let first = tokens.first, leadingQualifiers.contains(first.uppercased()) {
            tokens.removeFirst()
        }

        let kept = tokens.filter { token in
            let upper = token.uppercased()
            if boilerplate.contains(upper) { return false }
            if cameraPrefixes.contains(upper) { return false }
            if !regexMatches(cameraNamePattern, in: upper).isEmpty { return false }
            // Bare short numbers are date residue or sequence counters. Four
            // digits could be a year worth keeping.
            if upper.count <= 2, Int(upper) != nil { return false }
            return true
        }

        guard !kept.isEmpty else { return nil }

        let name = kept.joined(separator: " ")
        guard name.rangeOfCharacter(from: .alphanumerics) != nil else { return nil }
        return name
    }
}
