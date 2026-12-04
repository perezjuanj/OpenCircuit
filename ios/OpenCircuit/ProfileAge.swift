import Foundation

/// The profile age, worked out from the birthday (decision 105i).
///
/// Profile used to store a typed age (`userProfile.age`), which never moved: a year after setup every
/// age-based number (BMR and calories, max HR and zones, Strain, VO₂ max, workouts, Body age) still used
/// last year's age. Profile now stores the birthday as a calendar date and every reader asks this type
/// for the age, so it goes up on the birthday by itself.
///
/// - The birthday is stored as "yyyy-MM-dd" (a calendar date, not an instant), so moving time zones
///   never shifts it by a day.
/// - Without a birthday, a typed age from an earlier build is still used as it is, so nothing changes
///   for anyone until they add a birthday.
/// - Neither set: `resolved` is nil ("Not set") and `current` is the 35 placeholder the app has always
///   used.
///
/// Nothing else reads `userProfile.age` directly (`ProfileAgeTests` greps for it).
enum ProfileAge {
    static let birthDateKey = "userProfile.birthDate"
    /// The typed age from builds before 105i. Read only through `resolved`.
    static let legacyAgeKey = "userProfile.age"
    /// The age every number used while nothing is set.
    static let placeholder = 35
    /// The youngest and oldest ages Profile accepts (the old age stepper's range).
    static let allowedAges = 13...120

    /// A Gregorian calendar in the current time zone. The birthday is a date, so the age turns over at
    /// local midnight on the birthday.
    static var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = .current
        return c
    }

    // MARK: Pure

    /// "1990-04-17" → year, month, day. Nil for anything else, including impossible dates.
    static func parse(_ raw: String) -> DateComponents? {
        let parts = raw.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
              let y = Int(parts[0]), let m = Int(parts[1]), let d = Int(parts[2]) else { return nil }
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        let comps = DateComponents(year: y, month: m, day: d)
        guard let date = utc.date(from: comps),
              utc.dateComponents([.year, .month, .day], from: date) == comps else { return nil }
        return comps
    }

    /// Year, month, day → "1990-04-17".
    static func format(_ c: DateComponents) -> String? {
        guard let y = c.year, let m = c.month, let d = c.day else { return nil }
        return String(format: "%04d-%02d-%02d", locale: Locale(identifier: "en_US_POSIX"), y, m, d)
    }

    /// The local calendar date of `date`, as stored.
    static func format(date: Date, calendar cal: Calendar = calendar) -> String? {
        format(cal.dateComponents([.year, .month, .day], from: date))
    }

    /// Whole years from the birthday to `now`'s local date: the year difference, minus one until the
    /// birthday's month and day come round. Worked out by hand so a 29 February birthday turns over on
    /// 1 March in other years (Foundation's year difference counts it on 28 February).
    static func age(birth: DateComponents, at now: Date, calendar cal: Calendar = calendar) -> Int? {
        guard let by = birth.year, let bm = birth.month, let bd = birth.day else { return nil }
        let today = cal.dateComponents([.year, .month, .day], from: now)
        guard let ny = today.year, let nm = today.month, let nd = today.day else { return nil }
        let beforeBirthday = (nm, nd) < (bm, bd)
        return ny - by - (beforeBirthday ? 1 : 0)
    }

    /// The age to use: from the birthday when one is stored, else a typed age from before 105i, else nil.
    static func resolved(birthDateRaw: String?, legacyAge: Int?, now: Date, calendar cal: Calendar = calendar) -> Int? {
        if let raw = birthDateRaw, let birth = parse(raw), let years = age(birth: birth, at: now, calendar: cal) {
            return max(years, 0)
        }
        return legacyAge
    }

    // MARK: UserDefaults

    static func birthDateRaw(_ defaults: UserDefaults = .standard) -> String? {
        defaults.string(forKey: birthDateKey).flatMap { parse($0) == nil ? nil : $0 }
    }

    static func legacyAge(_ defaults: UserDefaults = .standard) -> Int? {
        defaults.object(forKey: legacyAgeKey) as? Int
    }

    /// The age, or nil while neither a birthday nor a typed age is stored.
    static func resolved(_ defaults: UserDefaults = .standard, now: Date = Date()) -> Int? {
        resolved(birthDateRaw: birthDateRaw(defaults), legacyAge: legacyAge(defaults), now: now)
    }

    /// The age every calculation uses: `resolved`, or the 35 placeholder.
    static func current(_ defaults: UserDefaults = .standard, now: Date = Date()) -> Int {
        resolved(defaults, now: now) ?? placeholder
    }

    /// True once a birthday or a typed age is stored.
    static func isSet(_ defaults: UserDefaults = .standard) -> Bool {
        birthDateRaw(defaults) != nil || legacyAge(defaults) != nil
    }

    /// True when only a typed age from before 105i is stored: Profile asks for the birthday.
    static func needsBirthday(_ defaults: UserDefaults = .standard) -> Bool {
        birthDateRaw(defaults) == nil && legacyAge(defaults) != nil
    }

    /// The birthday as a local date for the picker, nil while none is stored.
    static func birthDate(_ defaults: UserDefaults = .standard, calendar cal: Calendar = calendar) -> Date? {
        birthDateRaw(defaults).flatMap(parse).flatMap { cal.date(from: $0) }
    }

    /// The dates the birthday picker allows: ages 13 to 120 today.
    static func pickerRange(now: Date = Date(), calendar cal: Calendar = calendar) -> ClosedRange<Date> {
        let today = cal.startOfDay(for: now)
        let latest = cal.date(byAdding: .year, value: -allowedAges.lowerBound, to: today) ?? today
        let earliest = cal.date(byAdding: .year, value: -allowedAges.upperBound, to: today) ?? today
        return earliest...latest
    }

    /// Where the picker opens when no birthday is stored: the typed age's year when there is one (so a
    /// legacy user only adjusts the month and day), else 35 years ago.
    static func pickerStart(_ defaults: UserDefaults = .standard, now: Date = Date(), calendar cal: Calendar = calendar) -> Date {
        if let date = birthDate(defaults, calendar: cal) { return date }
        let years = legacyAge(defaults) ?? placeholder
        let start = cal.date(byAdding: .year, value: -years, to: cal.startOfDay(for: now)) ?? now
        let range = pickerRange(now: now, calendar: cal)
        return min(max(start, range.lowerBound), range.upperBound)
    }

    /// Saves the birthday picked in Profile.
    static func setBirthDate(_ date: Date, _ defaults: UserDefaults = .standard, calendar cal: Calendar = calendar) {
        guard let raw = format(date: date, calendar: cal) else { return }
        defaults.set(raw, forKey: birthDateKey)
    }
}
