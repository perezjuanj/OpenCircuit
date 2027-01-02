// The exercise bank of the workout builder (#504, decision 131a): 90 exercises bundled as one JSON
// file, `ios/ExerciseLibrary/bank.json`, beside their pictures. The slot, gear, skipFor, family, level,
// perSide and hold tags are OpenCircuit's own and win over the source collection's. The names and
// steps are CC BY-SA 4.0 (or MIT, per `stepsLicense`) and are NOT under the app's licence; see
// `ios/ExerciseLibrary/README.md`.
//
// Names and steps are looked up by the app's language with English as the fallback. They live in the
// JSON, not in the string catalog.

import Foundation

/// A movement pattern. The builder fills one exercise per slot (decision 131f).
public enum ExerciseSlot: String, Codable, CaseIterable, Sendable {
    case squat, lunge, hinge, pushH, pushV, pullH, pullV, shoulders, biceps, triceps, calves, core
}

/// A piece of equipment. A request's gear is a set of these; the empty set is "No equipment".
public enum Gear: String, Codable, CaseIterable, Sendable, Comparable {
    case dumbbells, barbell, kettlebell, bench, bands, pullUpBar, cables, machines

    public static func < (a: Gear, b: Gear) -> Bool {
        allCases.firstIndex(of: a)! < allCases.firstIndex(of: b)!
    }

    /// Gear that takes a weight: a new row with any of these says "Add weight" (decision 131k).
    var bit: UInt16 {
        switch self {
        case .dumbbells: return 1
        case .barbell: return 2
        case .kettlebell: return 4
        case .bench: return 8
        case .bands: return 16
        case .pullUpBar: return 32
        case .cables: return 64
        case .machines: return 128
        }
    }

    /// The set as bits, for the builder's hot loop.
    public static func mask(_ set: Set<Gear>) -> UInt16 { set.reduce(0) { $0 | $1.bit } }

    public var takesWeight: Bool {
        switch self {
        case .dumbbells, .barbell, .kettlebell, .machines, .cables: return true
        case .bench, .bands, .pullUpBar: return false
        }
    }
}

/// A body area the person can ask to skip. A filter over our own tags, never a claim about an injury.
public enum BodyArea: String, Codable, CaseIterable, Sendable, Comparable {
    case shoulder, knee, lowerBack, wrist, hip, neck, elbow, ankle

    public static func < (a: BodyArea, b: BodyArea) -> Bool {
        allCases.firstIndex(of: a)! < allCases.firstIndex(of: b)!
    }

    var bit: UInt16 {
        switch self {
        case .shoulder: return 1
        case .knee: return 2
        case .lowerBack: return 4
        case .wrist: return 8
        case .hip: return 16
        case .neck: return 32
        case .elbow: return 64
        case .ankle: return 128
        }
    }

    public static func mask(_ set: Set<BodyArea>) -> UInt16 { set.reduce(0) { $0 | $1.bit } }
}

public enum ExerciseLevel: String, Codable, Sendable {
    case standard, harder
}

/// OpenCircuit's own compound/isolation tag (decision 133a): compounds come first in a plan,
/// isolations after, core last. A programming order, never a claim about the exercise.
public enum ExerciseKind: String, Codable, Sendable {
    case compound, isolation
}

/// A muscle group as the bank names it (the pictures light the same groups).
public enum MuscleGroup: String, Codable, CaseIterable, Sendable {
    case shoulders, glutes, lowerBack = "lower_back", obliques, hamstrings, traps, quads, abs, adductors
    case biceps, chest, calves, forearms, triceps, lats
}

/// The languages the bank carries names and steps in. `pt` is Brazilian Portuguese.
public enum ExerciseLanguage: String, CaseIterable, Sendable {
    case en, de, es, fr, it, pt

    /// The bank language for a locale: its language code, `pt` for any Portuguese, English otherwise.
    public static func forLocale(_ locale: Locale) -> ExerciseLanguage {
        let code: String?
        if #available(macOS 13, iOS 16, *) { code = locale.language.languageCode?.identifier } else { code = nil }
        return code.flatMap(ExerciseLanguage.init(rawValue:)) ?? .en
    }
}

/// A class, so lists of exercises copy one reference instead of every field (the builder's sweep
/// handles hundreds of thousands of lists). Immutable, so it is Sendable; equal by id.
public final class Exercise: Codable, Equatable, Hashable, Identifiable, Sendable {
    public static func == (a: Exercise, b: Exercise) -> Bool { a.id == b.id }
    public func hash(into hasher: inout Hasher) { hasher.combine(id) }

    public struct Muscles: Codable, Equatable, Sendable {
        public let primary: [MuscleGroup]
        public let secondary: [MuscleGroup]
    }

    public let id: String
    /// The English name, the fallback for every language.
    public let name: String
    /// Names in the other languages, keyed by `ExerciseLanguage` raw value.
    public let names: [String: String]
    public let slot: ExerciseSlot
    public let gear: Set<Gear>
    public let skipFor: Set<BodyArea>
    /// Near-duplicates share a family; a workout never holds two of one family (decision 131e).
    public let family: String
    public let level: ExerciseLevel
    /// Compound or isolation (decision 133a); orders the plan.
    public let kind: ExerciseKind
    /// Done one side, then the other: twice the time per set.
    public let perSide: Bool
    /// A held position in seconds per set, instead of reps.
    public let hold: Int?
    /// False for the holds, which have a still only.
    public let animated: Bool
    public let muscles: Muscles
    public let steps: [String: [String]]
    /// SPDX id of the steps' licence: CC-BY-SA-4.0 or MIT.
    public let stepsLicense: String
    /// Set when OpenCircuit changed the source text (listed in ExerciseLibrary/README.md).
    public let stepsChanged: String?

    public func name(in language: ExerciseLanguage) -> String {
        language == .en ? name : (names[language.rawValue] ?? name)
    }

    public func steps(in language: ExerciseLanguage) -> [String] {
        if let list = steps[language.rawValue], !list.isEmpty { return list }
        return steps[ExerciseLanguage.en.rawValue] ?? []
    }

    /// True when a row of this exercise takes a weight (decision 131k).
    public var takesWeight: Bool { gear.contains { $0.takesWeight } }

    /// `gear` and `skipFor` as bits (`Gear.mask`, `BodyArea.mask`), worked out once when decoded.
    public let gearMask: UInt16
    public let skipMask: UInt16

    private enum CodingKeys: String, CodingKey {
        case id, name, names, slot, gear, skipFor, family, level, kind, perSide, hold, animated, muscles, steps
        case stepsLicense, stepsChanged
    }

    public required init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        names = try c.decodeIfPresent([String: String].self, forKey: .names) ?? [:]
        slot = try c.decode(ExerciseSlot.self, forKey: .slot)
        gear = try c.decode(Set<Gear>.self, forKey: .gear)
        skipFor = try c.decode(Set<BodyArea>.self, forKey: .skipFor)
        family = try c.decode(String.self, forKey: .family)
        level = try c.decode(ExerciseLevel.self, forKey: .level)
        kind = try c.decode(ExerciseKind.self, forKey: .kind)
        perSide = try c.decode(Bool.self, forKey: .perSide)
        hold = try c.decodeIfPresent(Int.self, forKey: .hold)
        animated = try c.decode(Bool.self, forKey: .animated)
        muscles = try c.decode(Muscles.self, forKey: .muscles)
        steps = try c.decode([String: [String]].self, forKey: .steps)
        stepsLicense = try c.decode(String.self, forKey: .stepsLicense)
        stepsChanged = try c.decodeIfPresent(String.self, forKey: .stepsChanged)
        gearMask = Gear.mask(gear)
        skipMask = BodyArea.mask(skipFor)
    }

    public var stillFileName: String { "\(id)-still.webp" } // i18n: machine
    public var animationFileName: String? { animated ? "\(id)-animation.webp" : nil } // i18n: machine
}

/// The decoded bank file.
public struct ExerciseBank: Codable, Sendable {
    public let source: String
    public let commit: String
    public let license: String
    public let exercises: [Exercise]

    public init(source: String, commit: String, license: String, exercises: [Exercise]) {
        self.source = source
        self.commit = commit
        self.license = license
        self.exercises = exercises
    }

    public static func decode(_ data: Data) throws -> ExerciseBank {
        try JSONDecoder().decode(ExerciseBank.self, from: data)
    }

    /// Exercises by id.
    public var byId: [String: Exercise] {
        Dictionary(exercises.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// The source collection's page at the pinned commit, for the credit line.
    public var sourceURL: URL? { URL(string: "\(source)/tree/\(commit)") }
}
