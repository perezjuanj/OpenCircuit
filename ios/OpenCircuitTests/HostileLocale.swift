import Foundation
import ObjectiveC

/// Test-only: while installed, `+[NSLocale currentLocale]` and `autoupdatingCurrentLocale` answer
/// German with a Buddhist calendar, so any formatter that is NOT pinned to POSIX (a bare
/// `DateFormatter()`, an `NSNumberFormatter`) writes a Buddhist year and German digits (#397 N2).
/// Swift's `Locale.current` and FormatStyle's default don't follow it; for those the tests feed
/// values of 1000 or more, which a FormatStyle groups even on an en_US host.
enum HostileLocale {
    static let identifier = "de_DE@calendar=buddhist"

    static func run<T>(_ body: () throws -> T) rethrows -> T {
        let originals = swap(nil)
        defer { _ = swap(originals) }
        return try body()
    }

    private static func swap(_ restore: [IMP]?) -> [IMP] {
        let replacement = class_getClassMethod(NSLocale.self, #selector(NSLocale.oc_hostileCurrent))!
        var previous: [IMP] = []
        for (i, name) in ["currentLocale", "autoupdatingCurrentLocale"].enumerated() {
            let m = class_getClassMethod(NSLocale.self, NSSelectorFromString(name))!
            previous.append(method_setImplementation(m, restore?[i] ?? method_getImplementation(replacement)))
        }
        return previous
    }
}

extension NSLocale {
    @objc class func oc_hostileCurrent() -> Locale { Locale(identifier: HostileLocale.identifier) }
}
