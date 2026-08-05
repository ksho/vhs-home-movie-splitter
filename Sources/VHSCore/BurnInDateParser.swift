import Foundation

/// Which way round an all-numeric date reads, when the numbers themselves
/// cannot settle it.
public enum NumericDateOrder: String, Codable, Sendable {
    case monthDayYear
    case dayMonthYear
}

/// Reads camcorder timestamps out of raw OCR text.
///
/// Tuned against real captures, which look like:
///
///     PM12:17          AM 1:34
///     APR. 5 1992      DEC.26 1991
///
/// Note the AM/PM *prefix*, the trailing period on the month, and that the
/// space after it is optional. Over bright footage the stamp is low contrast
/// and picks up speckle between the day and the year, so the day/year split
/// is recovered from digit runs rather than a rigid separator pattern —
/// `APR. 5<noise>1992` still has to parse.
public enum BurnInDateParser {

    private static let monthNames = [
        "JAN", "FEB", "MAR", "APR", "MAY", "JUN",
        "JUL", "AUG", "SEP", "OCT", "NOV", "DEC",
    ]

    /// Characters Vision routinely returns in place of digits on a noisy,
    /// interlaced analog source.
    private static let digitLookalikes: [Character: Character] = [
        "O": "0", "Q": "0", "D": "0",
        "I": "1", "L": "1", "|": "1", "!": "1",
        "Z": "2",
        "S": "5",
        "G": "6",
        "T": "7",
        "B": "8",
    ]

    // MARK: - Entry points

    public static func parse(
        lines: [String],
        numericOrder: NumericDateOrder = .monthDayYear
    ) -> BurnInStamp? {
        let normalised = lines.map(normalise)

        // Date and time usually land on separate lines, but Vision sometimes
        // merges them. Try each line for each, then the whole block joined.
        let haystacks = normalised + [normalised.joined(separator: " ")]

        var found: (year: Int, month: Int, day: Int)?
        for line in haystacks {
            if let date = parseDate(in: line, numericOrder: numericOrder) {
                found = date
                break
            }
        }
        guard let date = found else { return nil }

        var clock: (hour: Int, minute: Int)?
        for line in haystacks {
            if let time = parseTime(in: line) {
                clock = time
                break
            }
        }

        return BurnInStamp(
            year: date.year,
            month: date.month,
            day: date.day,
            hour: clock?.hour,
            minute: clock?.minute
        )
    }

    public static func parse(
        text: String,
        numericOrder: NumericDateOrder = .monthDayYear
    ) -> BurnInStamp? {
        parse(lines: text.components(separatedBy: .newlines), numericOrder: numericOrder)
    }

    // MARK: - Date

    static func parseDate(
        in line: String,
        numericOrder: NumericDateOrder
    ) -> (year: Int, month: Int, day: Int)? {
        if let named = parseNamedMonthDate(in: line) { return named }
        return parseNumericDate(in: line, numericOrder: numericOrder)
    }

    /// `APR. 5 1992`, `DEC.26 1991`, `JAN 3 95`.
    private static func parseNamedMonthDate(in line: String) -> (year: Int, month: Int, day: Int)? {
        // Locate a token that is within one edit of a month abbreviation.
        // Fuzzy because `DEC` reads as `OEC` and `APR` as `APB` often enough
        // to matter.
        for match in regexMatches("[A-Z]{3}", in: line) {
            guard let token = match.value(at: 0), let range = match.range(at: 0) else { continue }
            guard let month = fuzzyMonthIndex(token) else { continue }

            let tail = String(line.dropFirst(range.location + range.length))
            let runs = digitRuns(in: normaliseDigits(tail))
            guard let (day, year) = dayAndYear(from: runs, month: month) else { continue }
            return (year, month, day)
        }
        return nil
    }

    /// `4/5/1992`, `04.05.92`, `4-5-92`.
    private static func parseNumericDate(
        in line: String,
        numericOrder: NumericDateOrder
    ) -> (year: Int, month: Int, day: Int)? {
        let normalised = normaliseDigits(line)
        for match in regexMatches("([0-9]{1,4})[/.\\-]([0-9]{1,2})[/.\\-]([0-9]{2,4})", in: normalised) {
            guard let a = match.int(at: 1), let b = match.int(at: 2), let c = match.int(at: 3) else {
                continue
            }

            // A four-digit leading field means ISO: 1992-04-05.
            if a > 1900 {
                if let year = normaliseYear(a), isValid(year: year, month: b, day: c) {
                    return (year, b, c)
                }
                continue
            }

            guard let year = normaliseYear(c) else { continue }

            // Let the values disambiguate where they can; fall back to the
            // configured order only when both readings are possible.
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
            if isValid(year: year, month: month, day: day) {
                return (year, month, day)
            }
        }
        return nil
    }

    /// Pulls a day and a year out of whatever digit runs survived the noise.
    private static func dayAndYear(from runs: [String], month: Int) -> (day: Int, year: Int)? {
        // The clean case: two runs, one of which is clearly a year.
        if runs.count >= 2 {
            for yearIndex in runs.indices.reversed() {
                guard let year = normaliseYear(Int(runs[yearIndex]) ?? -1) else { continue }
                for dayIndex in runs.indices where dayIndex != yearIndex {
                    guard runs[dayIndex].count <= 2, let day = Int(runs[dayIndex]) else { continue }
                    if isValid(year: year, month: month, day: day) {
                        return (day, year)
                    }
                }
            }
        }

        // Speckle between the day and the year read as a digit, welding them
        // into one run: `5<noise>1992` -> `501992`. The year is the tail; the
        // head is the day, possibly with one junk digit stuck to it.
        if let single = runs.first(where: { $0.count >= 5 && $0.count <= 6 }) {
            let year4 = String(single.suffix(4))
            let head = String(single.dropLast(4))
            if let year = normaliseYear(Int(year4) ?? -1) {
                for candidate in [head, String(head.prefix(1)), String(head.suffix(1))] {
                    if let day = Int(candidate), isValid(year: year, month: month, day: day) {
                        return (day, year)
                    }
                }
            }
        }

        return nil
    }

    // MARK: - Time

    /// `PM12:17`, `AM 1:34`, and the suffix form some camcorders use.
    static func parseTime(in line: String) -> (hour: Int, minute: Int)? {
        // Colons routinely read as semicolons or periods.
        let prefixForm = "([AP])\\s*M\\s*([0-9OISBZGLQD]{1,2})\\s*[:;.]\\s*([0-9OISBZGLQD]{2})"
        let suffixForm = "([0-9OISBZGLQD]{1,2})\\s*[:;.]\\s*([0-9OISBZGLQD]{2})\\s*([AP])\\s*M"

        if let match = regexMatches(prefixForm, in: line).first,
           let meridiem = match.value(at: 1),
           let hour = digitInt(match.value(at: 2)),
           let minute = digitInt(match.value(at: 3)) {
            return combine(hour: hour, minute: minute, meridiem: meridiem)
        }

        if let match = regexMatches(suffixForm, in: line).first,
           let hour = digitInt(match.value(at: 1)),
           let minute = digitInt(match.value(at: 2)),
           let meridiem = match.value(at: 3) {
            return combine(hour: hour, minute: minute, meridiem: meridiem)
        }

        return nil
    }

    private static func combine(hour: Int, minute: Int, meridiem: String) -> (hour: Int, minute: Int)? {
        guard (1...12).contains(hour), (0...59).contains(minute) else { return nil }
        let isPM = meridiem.uppercased().hasPrefix("P")
        let hour24: Int
        if hour == 12 {
            hour24 = isPM ? 12 : 0
        } else {
            hour24 = isPM ? hour + 12 : hour
        }
        return (hour24, minute)
    }

    // MARK: - Helpers

    private static func normalise(_ line: String) -> String {
        line.uppercased()
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private static func normaliseDigits(_ text: String) -> String {
        String(text.uppercased().map { digitLookalikes[$0] ?? $0 })
    }

    private static func digitInt(_ text: String?) -> Int? {
        guard let text else { return nil }
        return Int(normaliseDigits(text))
    }

    private static func digitRuns(in text: String) -> [String] {
        regexMatches("[0-9]+", in: text).compactMap { $0.value(at: 0) }
    }

    /// Two-digit years are unambiguous here: this is VHS, so `92` is 1992.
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
        return day <= daysInMonth(month: month, year: year)
    }

    private static func daysInMonth(month: Int, year: Int) -> Int {
        switch month {
        case 1, 3, 5, 7, 8, 10, 12: return 31
        case 4, 6, 9, 11: return 30
        case 2:
            let isLeap = (year % 4 == 0 && year % 100 != 0) || year % 400 == 0
            return isLeap ? 29 : 28
        default: return 0
        }
    }

    /// 1-based month index for a token within one edit of an abbreviation.
    static func fuzzyMonthIndex(_ token: String) -> Int? {
        let upper = token.uppercased()
        if let exact = monthNames.firstIndex(of: upper) { return exact + 1 }
        var best: (index: Int, distance: Int)?
        for (index, name) in monthNames.enumerated() {
            let distance = editDistance(upper, name)
            guard distance <= 1 else { continue }
            if best == nil || distance < best!.distance {
                best = (index, distance)
            }
        }
        return best.map { $0.index + 1 }
    }

    static func editDistance(_ lhs: String, _ rhs: String) -> Int {
        let a = Array(lhs), b = Array(rhs)
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var previous = Array(0...b.count)
        var current = [Int](repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            current[0] = i
            for j in 1...b.count {
                let cost = a[i - 1] == b[j - 1] ? 0 : 1
                current[j] = min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + cost)
            }
            swap(&previous, &current)
        }
        return previous[b.count]
    }
}

// MARK: - Regex plumbing

struct RegexMatch {
    let match: NSTextCheckingResult
    let source: NSString

    func range(at index: Int) -> NSRange? {
        let range = match.range(at: index)
        return range.location == NSNotFound ? nil : range
    }

    func value(at index: Int) -> String? {
        guard let range = range(at: index) else { return nil }
        return source.substring(with: range)
    }

    func int(at index: Int) -> Int? {
        value(at: index).flatMap(Int.init)
    }
}

func regexMatches(_ pattern: String, in text: String) -> [RegexMatch] {
    guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
        return []
    }
    let source = text as NSString
    let range = NSRange(location: 0, length: source.length)
    return regex.matches(in: text, options: [], range: range).map {
        RegexMatch(match: $0, source: source)
    }
}
