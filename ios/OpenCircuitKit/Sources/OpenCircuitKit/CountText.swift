import Foundation

/// A count in a catalog plural, printed exactly as printf prints it (#397, decision 99a).
///
/// `String(localized: "\(n) things")` and `String.localizedStringWithFormat` group the count with the
/// locale's separator ("1,234 things"), where OpenCircuit has always written "1234 things". Here the
/// plural format is looked up (its stringsdict variant still picks "thing"/"things") and filled with
/// `locale: nil`, which never groups. Look the format up with `NSLocalizedString` at the call site, so
/// the string extractor still finds the key.
public enum CountText {
    public static func format(_ localizedFormat: String, _ count: Int) -> String {
        String(format: localizedFormat, locale: nil, count)
    }
}
