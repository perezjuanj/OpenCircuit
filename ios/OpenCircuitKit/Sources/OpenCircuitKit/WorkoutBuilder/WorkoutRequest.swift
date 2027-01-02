// The workout builder's only input (#504, decision 131d). The buttons on the builder screen edit it;
// the optional text box only fills them.

import Foundation

public enum WorkoutFocus: String, Codable, CaseIterable, Sendable {
    case fullBody, upperBody, lowerBody, push, pull, core
}

public enum WorkoutEffort: String, Codable, CaseIterable, Sendable {
    case easier, normal, harder
}

/// A named muscle to lean into (decision 133f). Optional: most requests have none. The build stays
/// inside the focus; the emphasis only biases picks and extra sets toward these muscles.
public enum WorkoutEmphasis: String, Codable, CaseIterable, Sendable {
    case chest, back, shoulders, biceps, triceps, arms, quads, hamstrings, glutes

    /// The muscle groups this emphasis prefers, as the bank tags them.
    public var muscleGroups: Set<MuscleGroup> {
        switch self {
        case .chest: return [.chest]
        case .back: return [.lats, .traps]
        case .shoulders: return [.shoulders]
        case .biceps: return [.biceps]
        case .triceps: return [.triceps]
        case .arms: return [.biceps, .triceps, .forearms]
        case .quads: return [.quads]
        case .hamstrings: return [.hamstrings]
        case .glutes: return [.glutes]
        }
    }
}

public struct WorkoutRequest: Codable, Equatable, Hashable, Sendable {
    public static let minMinutes = 15
    public static let maxMinutes = 90
    public static let minuteStep = 5
    public static let defaultMinutes = 40
    /// Every allowed minutes value, 15 to 90 in steps of 5.
    public static let minuteChoices = Array(stride(from: minMinutes, through: maxMinutes, by: minuteStep))

    public var minutes: Int {
        didSet { minutes = Self.clampMinutes(minutes) }
    }
    /// nil = the person never chose any (the gear button reads "Choose equipment" and nothing is
    /// built). The empty set is a real pick: "No equipment".
    public var gear: Set<Gear>?
    public var focus: WorkoutFocus
    /// A muscle to lean into, or nil (decision 133f). Decodes as nil from requests saved before it
    /// existed, and is left out of the JSON while nil, so older builds keep reading new saves.
    public var emphasis: WorkoutEmphasis?
    /// true when the message asked for abs beside another focus ("arms and abs"), so the core exercise
    /// is never dropped for time (133m). Otherwise nil, and left out of the JSON.
    public var wantsCore: Bool?
    public var skipped: Set<BodyArea>
    public var effort: WorkoutEffort

    public init(minutes: Int = defaultMinutes, gear: Set<Gear>? = nil, focus: WorkoutFocus = .fullBody,
                emphasis: WorkoutEmphasis? = nil, wantsCore: Bool? = nil, skipped: Set<BodyArea> = [],
                effort: WorkoutEffort = .normal) {
        self.minutes = Self.clampMinutes(minutes)
        self.gear = gear
        self.focus = focus
        self.emphasis = emphasis
        self.wantsCore = wantsCore
        self.skipped = skipped
        self.effort = effort
    }

    /// Start values (decision 131d): 40 min (or the remembered minutes), the last used gear, full body,
    /// nothing skipped, normal. Skipped areas are never remembered.
    public static func start(rememberedMinutes: Int?, rememberedGear: Set<Gear>?) -> WorkoutRequest {
        WorkoutRequest(minutes: rememberedMinutes ?? defaultMinutes, gear: rememberedGear)
    }

    /// Into 15...90 on the 5-minute grid (nearest step, halves round up).
    public static func clampMinutes(_ value: Int) -> Int {
        let bounded = min(max(value, minMinutes), maxMinutes)
        let steps = (Double(bounded - minMinutes) / Double(minuteStep)).rounded(.toNearestOrAwayFromZero)
        return minMinutes + Int(steps) * minuteStep
    }
}
