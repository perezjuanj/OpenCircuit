import Foundation

/// The Kit's string catalog (#397, decision 99b).
///
/// Every user-facing Kit string is looked up in `Resources/Localizable.xcstrings` with
/// `String(localized: …, bundle: .module)`, never the app's main bundle, so the Kit's copy travels with
/// the package. Machine text (exports, diagnostics, HealthKit units, model prompts) is never localized.
public enum KitLocalization {
    /// The package resource bundle that holds the compiled Kit catalog.
    public static var bundle: Bundle { .module }
}
