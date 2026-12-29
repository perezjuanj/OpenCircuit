// Typed weight and reps in the workout editor (#504, decision 131k). The view keeps the text as a draft
// and saves it on focus loss, Return and leaving the screen, never per keystroke. Parsing uses the
// view's locale and the WHOLE string must parse: "12abc" or "1.2.3" is refused, not read as 12.

import Foundation

public enum TypedValue {
    /// Over this many kilograms a typed weight is refused as a typo.
    public static let maxKilograms = 500.0

    public enum Problem: Error, Equatable, Sendable {
        case notANumber
        case notPositive
        case tooLarge
    }

    /// A number typed in `locale`, or nil unless the whole (trimmed) text is one number.
    public static func number(_ text: String, locale: Locale) -> Double? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let formatter = NumberFormatter()
        formatter.locale = locale
        formatter.numberStyle = .decimal
        formatter.isLenient = false
        // Grouping is refused: in English "12,5" would otherwise read as 125.
        formatter.usesGroupingSeparator = false
        var object: AnyObject?
        var range = NSRange(location: 0, length: (trimmed as NSString).length)
        do {
            try formatter.getObjectValue(&object, for: trimmed, range: &range)
        } catch {
            return nil
        }
        guard range.location == 0, range.length == (trimmed as NSString).length,
              let value = (object as? NSNumber)?.doubleValue, value.isFinite else { return nil }
        return value
    }

    /// A weight typed in `unit`, checked: positive and at most 500 kg.
    public static func weight(_ text: String, unit: WeightUnit, locale: Locale) -> Result<WorkoutWeight, Problem> {
        guard let value = number(text, locale: locale) else { return .failure(.notANumber) }
        guard value > 0 else { return .failure(.notPositive) }
        let kg = unit.toKilograms(value)
        guard kg <= maxKilograms else { return .failure(.tooLarge) }
        return .success(WorkoutWeight(kg: kg, unit: unit))
    }

    /// Whole reps, 1 to 100.
    public static func reps(_ text: String, locale: Locale) -> Result<Int, Problem> {
        guard let value = number(text, locale: locale), value == value.rounded(), abs(value) < 1e6
        else { return .failure(.notANumber) }
        guard value > 0 else { return .failure(.notPositive) }
        guard Int(value) <= WorkoutItem.repRange.upperBound else { return .failure(.tooLarge) }
        return .success(Int(value))
    }

    /// The weight in `unit` for an edit field: kept to at most two decimals, no grouping.
    public static func editText(_ weight: WorkoutWeight, in unit: WeightUnit, locale: Locale) -> String {
        let formatter = NumberFormatter()
        formatter.locale = locale
        formatter.numberStyle = .decimal
        formatter.usesGroupingSeparator = false
        formatter.maximumFractionDigits = 2
        formatter.minimumFractionDigits = 0
        return formatter.string(from: NSNumber(value: unit.fromKilograms(weight.kg))) ?? ""
    }
}
