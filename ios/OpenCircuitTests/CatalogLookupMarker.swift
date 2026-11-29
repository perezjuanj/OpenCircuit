import Foundation
import ObjectiveC

/// Test-only: while installed, every string that comes out of a string catalog is wrapped in ⟦…⟧
/// (#397). `String(localized:)` resolves through `-[NSBundle _localizedStringForKey:value:table:localizations:]`
/// and `NSLocalizedString` through `-[NSBundle localizedStringForKey:value:table:]`; both are swapped.
/// Running a production path under it shows which of its output came from the catalog, which is how
/// `MachineTextNotLocalizedTests` proves machine text never does (decision 99d).
enum CatalogLookupMarker {
    static let open = "⟦", close = "⟧"
    private static let pairs: [(Selector, Selector)] = [
        (NSSelectorFromString("_localizedStringForKey:value:table:localizations:"),
         #selector(Bundle.oc_marked(_:value:table:localizations:))),
        (#selector(Bundle.localizedString(forKey:value:table:)),
         #selector(Bundle.oc_marked(forKey:value:table:))),
    ]

    static func run<T>(_ body: () throws -> T) rethrows -> T {
        swap()
        defer { swap() }
        return try body()
    }

    static func isMarked(_ s: String) -> Bool { s.contains(open) || s.contains(close) }

    private static func swap() {
        for (original, marked) in pairs {
            guard let a = class_getInstanceMethod(Bundle.self, original),
                  let b = class_getInstanceMethod(Bundle.self, marked) else {
                fatalError("NSBundle no longer has \(original); update CatalogLookupMarker")
            }
            method_exchangeImplementations(a, b)
        }
    }
}

extension Bundle {
    // After the swap each of these names the original implementation, so the call below is the real lookup.
    @objc func oc_marked(_ key: String, value: String?, table: String?, localizations: [String]?) -> String {
        CatalogLookupMarker.open + oc_marked(key, value: value, table: table, localizations: localizations)
            + CatalogLookupMarker.close
    }

    @objc func oc_marked(forKey key: String, value: String?, table: String?) -> String {
        CatalogLookupMarker.open + oc_marked(forKey: key, value: value, table: table) + CatalogLookupMarker.close
    }
}
