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

/// The weight field's draft (decision 131k). The text the person types stays here and is saved only
/// on `commit` (focus loss, Return, leaving the screen), never per keystroke. When the unit setting
/// flips, the draft is saved (or, if it can't be read, cleared) BEFORE the field shows the other unit,
/// so typed pounds are never read as kilograms.
public struct WeightDraft: Equatable, Sendable {
    public private(set) var saved: WorkoutWeight?
    public private(set) var unit: WeightUnit
    public var text: String
    /// The last commit's problem, for one line under the field. nil after a good commit.
    public private(set) var problem: TypedValue.Problem?

    public init(saved: WorkoutWeight?, unit: WeightUnit, locale: Locale) {
        self.saved = saved
        self.unit = unit
        self.text = saved.map { TypedValue.editText($0, in: unit, locale: locale) } ?? ""
        self.problem = nil
    }

    /// Saves the text: empty clears the weight, a valid number replaces it, anything else is refused
    /// (the stored weight stays and `problem` says why). Returns the weight to store.
    @discardableResult
    public mutating func commit(locale: Locale) -> WorkoutWeight? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            saved = nil
            problem = nil
            return nil
        }
        // Unchanged text: keep the stored value exactly (no round trip through two decimals).
        if let saved, trimmed == TypedValue.editText(saved, in: unit, locale: locale) {
            problem = nil
            return saved
        }
        switch TypedValue.weight(trimmed, unit: unit, locale: locale) {
        case .success(let weight):
            saved = weight
            problem = nil
        case .failure(let p):
            problem = p
        }
        return saved
    }

    /// The unit setting changed: commit what was typed in the old unit, or clear a draft that can't
    /// be read, then show the stored weight in the new unit.
    @discardableResult
    public mutating func unitChanged(to newUnit: WeightUnit, locale: Locale) -> WorkoutWeight? {
        guard newUnit != unit else { return saved }
        commit(locale: locale)
        unit = newUnit
        text = saved.map { TypedValue.editText($0, in: newUnit, locale: locale) } ?? ""
        return saved
    }
}
