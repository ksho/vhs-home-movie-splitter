import Foundation

public struct ParsedFilename: Equatable, Sendable {
    /// Date recovered from the name, if it carried one. Never has a clock.
    public var stamp: BurnInStamp?
    /// Whatever is left once the date and boilerplate are removed, tidied into
    /// something readable. Nil when nothing meaningful survives.
    public var eventName: String?

    public init(stamp: BurnInStamp? = nil, eventName: String? = nil) {
        self.stamp = stamp
        self.eventName = eventName
    }
}

/// Recovers a date and an event name from a source filename.
///
/// This matters more than it might sound: plenty of tapes have no burned-in
/// stamp at all, so for those files the name is the only date that exists.
public enum FilenameParser {

    private static let cameraPrefixes = [
        "MVI", "DSC", "IMG", "VID", "CLIP", "MOVIE", "MOV", "MVC", "GOPR", "DJI", "PICT",
    ]

    /// Camera-generated names carry no meaning and should not become event names.
    private static let cameraNamePattern =
        "^(\(cameraPrefixes.joined(separator: "|")))[-_]?[0-9]+$"

    /// Tokens describing the transfer rather than the content.
    private static let boilerplate: Set<String> = [
        "VHS", "TAPE", "MP4", "MOV", "AVI", "MPG", "MPEG", "DV",
        "CONVERTED", "CAPTURE", "CAPTURED", "SCAN", "SCANNED",
        "DIGITIZED", "DIGITISED", "TRANSFER", "COPY", "FINAL",
    ]

    public static func parse(
        _ url: URL,
        numericOrder: NumericDateOrder = .monthDayYear
    ) -> ParsedFilename {
        parse(basename: url.deletingPathExtension().lastPathComponent, numericOrder: numericOrder)
    }

    public static func parse(
        basename: String,
        numericOrder: NumericDateOrder = .monthDayYear
    ) -> ParsedFilename {
        var remainder = basename as NSString
        var stamp: BurnInStamp?

        if let hit = findDate(in: basename, numericOrder: numericOrder) {
            stamp = hit.stamp
            remainder = remainder.replacingCharacters(in: hit.range, with: " ") as NSString
        }

        return ParsedFilename(stamp: stamp, eventName: cleanEventName(remainder as String))
    }

    // MARK: - Date extraction

    private struct DateHit {
        var stamp: BurnInStamp
        var range: NSRange
    }

    private static func findDate(
        in text: String,
        numericOrder: NumericDateOrder
    ) -> DateHit? {
        // Ordered by how unambiguous each form is.

        // 1992-04-05, 1992.04.05, 19920405
        //
        // Boundaries are digit lookarounds rather than \b: underscores are word
        // characters, so \b never fires in `vhs_1992-06-14_Graduation`, which is
        // exactly the shape these filenames take.
        for match in regexMatches("(?<![0-9])((?:19|20)[0-9]{2})[-._]?([0-9]{2})[-._]?([0-9]{2})(?![0-9])", in: text) {
            guard let year = match.int(at: 1), let month = match.int(at: 2),
                  let day = match.int(at: 3), let range = match.range(at: 0),
                  isValid(year: year, month: month, day: day)
            else { continue }
            return DateHit(stamp: BurnInStamp(year: year, month: month, day: day), range: range)
        }

        // Apr 5 1992, April 5, 1992
        let monthWord = "(JAN|FEB|MAR|APR|MAY|JUN|JUL|AUG|SEP|OCT|NOV|DEC)[A-Z]*"
        for match in regexMatches("(?<![A-Z0-9])\(monthWord)[-._ ]+([0-9]{1,2})(?:ST|ND|RD|TH)?[,._ -]+((?:19|20)[0-9]{2})(?![0-9])", in: text) {
            guard let name = match.value(at: 1), let month = BurnInDateParser.fuzzyMonthIndex(String(name.prefix(3))),
                  let day = match.int(at: 2), let year = match.int(at: 3),
                  let range = match.range(at: 0), isValid(year: year, month: month, day: day)
            else { continue }
            return DateHit(stamp: BurnInStamp(year: year, month: month, day: day), range: range)
        }

        // 04-05-1992, 4.5.92
        for match in regexMatches("(?<![0-9])([0-9]{1,2})[-._/]([0-9]{1,2})[-._/]((?:19|20)?[0-9]{2})(?![0-9])", in: text) {
            guard let a = match.int(at: 1), let b = match.int(at: 2), let rawYear = match.int(at: 3),
                  let range = match.range(at: 0), let year = normaliseYear(rawYear)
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
            guard isValid(year: year, month: month, day: day) else { continue }
            return DateHit(stamp: BurnInStamp(year: year, month: month, day: day), range: range)
        }

        return nil
    }

    // MARK: - Event name

    static func cleanEventName(_ raw: String) -> String? {
        // Tested whole first: `MVI_1234` only reads as a camera name before it
        // is split on the underscore.
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if !regexMatches(cameraNamePattern, in: trimmed).isEmpty { return nil }

        let separators = CharacterSet(charactersIn: "_-.+()[]{}")
        let tokens = raw
            .components(separatedBy: separators)
            .flatMap { $0.components(separatedBy: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        let kept = tokens.filter { token in
            let upper = token.uppercased()
            if boilerplate.contains(upper) { return false }
            if cameraPrefixes.contains(upper) { return false }
            if !regexMatches(cameraNamePattern, in: upper).isEmpty { return false }
            // Bare numbers left over from a stripped date, or a sequence
            // counter. A four-digit number could be a year worth keeping, so
            // only drop short ones.
            if upper.count <= 2, Int(upper) != nil { return false }
            return true
        }

        guard !kept.isEmpty else { return nil }

        let name = kept.joined(separator: " ")
        // A name that is nothing but punctuation residue is not a name.
        guard name.rangeOfCharacter(from: .alphanumerics) != nil else { return nil }
        return name
    }

    // MARK: - Shared validation

    private static func normaliseYear(_ value: Int) -> Int? {
        switch value {
        case 1970...2035: return value
        case 70...99: return 1900 + value
        case 0...35: return 2000 + value
        default: return nil
        }
    }

    private static func isValid(year: Int, month: Int, day: Int) -> Bool {
        guard (1970...2035).contains(year), (1...12).contains(month), day >= 1 else { return false }
        let days: Int
        switch month {
        case 1, 3, 5, 7, 8, 10, 12: days = 31
        case 4, 6, 9, 11: days = 30
        default:
            let isLeap = (year % 4 == 0 && year % 100 != 0) || year % 400 == 0
            days = isLeap ? 29 : 28
        }
        return day <= days
    }
}
