// The workout builder's rules (#504, decisions 131e to 131h): which exercises a request allows, the
// slots filled for each focus, sets, reps and rest, the time estimate, and the rotation that keeps
// workouts from repeating. Pure and seeded, so every pick is reproducible in a test.
//
// The numbers (3 x 10, 40 s a set, 60 s per exercise, the rests) are OpenCircuit's defaults, not
// published figures.

import Foundation

/// A typed weight: kilograms, plus the unit it was typed in (decision 131k).
public struct WorkoutWeight: Codable, Equatable, Hashable, Sendable {
    public var kg: Double
    public var unit: WeightUnit

    public init(kg: Double, unit: WeightUnit) {
        self.kg = kg
        self.unit = unit
    }
}

public enum WeightUnit: String, Codable, CaseIterable, Sendable {
    case kg, lb

    public static let kgPerPound = 0.45359237

    public func toKilograms(_ value: Double) -> Double { self == .kg ? value : value * Self.kgPerPound }
    public func fromKilograms(_ kg: Double) -> Double { self == .kg ? kg : kg / Self.kgPerPound }
}

/// One row of a workout: an exercise and what to do with it. Also the saved form.
public struct WorkoutItem: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var exerciseId: String
    /// The exercise's name when the row was saved, so a row whose id a later bank lacks still shows a
    /// name (decision 131l). The bank's name in the app's language wins whenever the id is known.
    public var savedName: String
    public var sets: Int
    /// Reps per set, or nil for a hold.
    public var reps: Int?
    /// Seconds held per set, or nil for reps.
    public var holdSeconds: Int?
    public var restSeconds: Int
    /// nil = no weight yet ("Add weight"), never a guessed number.
    public var weight: WorkoutWeight?

    public init(id: UUID = UUID(), exerciseId: String, savedName: String, sets: Int, reps: Int?,
                holdSeconds: Int?, restSeconds: Int, weight: WorkoutWeight? = nil) {
        self.id = id
        self.exerciseId = exerciseId
        self.savedName = savedName
        self.sets = sets
        self.reps = reps
        self.holdSeconds = holdSeconds
        self.restSeconds = restSeconds
        self.weight = weight
    }

    public static let setRange = 1...10
    public static let repRange = 1...100
    public static let holdRange = 5...300
    public static let restRange = 0...300
}

/// When each exercise was last built into a saved workout (decision 131h). Never used = oldest.
public struct RotationHistory: Equatable, Sendable {
    public var lastUsed: [String: Date]

    public init(lastUsed: [String: Date] = [:]) { self.lastUsed = lastUsed }

    /// From saved workouts: each exercise's newest saved time.
    public static func from(_ workouts: [SavedWorkout]) -> RotationHistory {
        var out: [String: Date] = [:]
        for w in workouts {
            for item in w.items where (out[item.exerciseId] ?? .distantPast) < w.savedAt {
                out[item.exerciseId] = w.savedAt
            }
        }
        return RotationHistory(lastUsed: out)
    }

    /// The same history with `ids` marked as used at `date`: Shuffle uses it so a new draw moves away
    /// from the exercises on screen.
    public func markingUsed(_ ids: some Sequence<String>, at date: Date) -> RotationHistory {
        var copy = self
        for id in ids { copy.lastUsed[id] = max(copy.lastUsed[id] ?? .distantPast, date) }
        return copy
    }
}

/// A small seeded generator (SplitMix64): the same seed gives the same workout.
public struct SeededGenerator: RandomNumberGenerator, Sendable {
    private var state: UInt64
    public init(seed: UInt64) { state = seed }
    public mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// Why a request built nothing.
public enum NothingFitsReason: Equatable, Sendable {
    /// No exercise of this focus uses only the chosen equipment.
    case equipment
    /// The equipment fits, but the skipped areas rule out every exercise.
    case skippedAreas
    /// Only exercises marked harder fit, and effort isn't harder.
    case effort
}

public enum WorkoutPlan: Equatable, Sendable {
    /// No equipment chosen yet: nothing is built until the person picks (decision 131d).
    case needsGear
    case workout([WorkoutItem])
    case nothingFits(NothingFitsReason)
}

/// Why a row in the manual Add list is outside the request. Still addable: the person decides.
public enum AddMark: Equatable, Hashable, Sendable {
    case needs(Gear)
    case uses(BodyArea)
    case harder
    /// Another row of the workout is the same kind of movement.
    case sameKindAs(exerciseId: String)
}

public enum WorkoutPlanner {

    // MARK: Slots (131f)

    public static func slots(for focus: WorkoutFocus) -> [ExerciseSlot] {
        switch focus {
        case .fullBody: return [.squat, .pushH, .hinge, .pullH, .core, .lunge, .pushV, .pullV, .shoulders, .biceps, .triceps, .calves]
        case .upperBody: return [.pushH, .pullH, .pushV, .pullV, .shoulders, .biceps, .triceps, .core]
        case .lowerBody: return [.squat, .hinge, .lunge, .calves, .core, .hinge]
        case .push: return [.pushH, .pushV, .shoulders, .triceps, .pushH, .core]
        case .pull: return [.pullH, .pullV, .biceps, .pullH, .core]
        case .core: return [.core, .core, .core, .core]
        }
    }

    // MARK: Hard rules (131e)

    /// The exercise's gear is inside the request's gear, none of its areas is skipped, and a harder
    /// one only when effort is harder. The family rule is per workout (`build`, `swapOffers`,
    /// `addSuggestions`).
    public static func allows(_ exercise: Exercise, _ request: WorkoutRequest) -> Bool {
        guard let gear = request.gear else { return false }
        return allows(exercise, gear: Gear.mask(gear), skipped: BodyArea.mask(request.skipped), effort: request.effort)
    }

    /// The same rule on bits: every gear bit of the exercise is owned, no skipped bit is shared.
    static func allows(_ exercise: Exercise, gear: UInt16, skipped: UInt16, effort: WorkoutEffort) -> Bool {
        exercise.gearMask & ~gear == 0
            && exercise.skipMask & skipped == 0
            && (exercise.level != .harder || effort == .harder)
    }

    /// `allows` for one request over many exercises.
    static func filter(_ bank: [Exercise], _ request: WorkoutRequest) -> [Exercise] {
        guard let gear = request.gear else { return [] }
        let g = Gear.mask(gear), s = BodyArea.mask(request.skipped)
        return bank.filter { allows($0, gear: g, skipped: s, effort: request.effort) }
    }

    // MARK: Sets (131g)

    public struct Prescription: Equatable, Sendable {
        public let sets: Int
        public let reps: Int?
        public let holdSeconds: Int?
        public let restSeconds: Int
    }

    public static let maxSets = 5

    static func baseSets(_ slot: ExerciseSlot) -> Int { 3 }

    static func reps(_ slot: ExerciseSlot) -> Int {
        switch slot {
        case .shoulders, .biceps, .triceps, .calves: return 12
        default: return 10
        }
    }

    static func rest(_ slot: ExerciseSlot) -> Int {
        switch slot {
        case .shoulders, .biceps, .triceps, .calves: return 60
        case .core: return 45
        default: return 90
        }
    }

    /// Sets, reps (or hold) and rest for an exercise at `position` in the final order.
    public static func prescription(_ exercise: Exercise, effort: WorkoutEffort, position: Int,
                                    extraSets: Int = 0) -> Prescription {
        var sets = baseSets(exercise.slot)
        switch effort {
        case .easier: sets -= 1
        case .normal: break
        case .harder: if position < 2 { sets += 1 }
        }
        sets = min(sets + extraSets, max(sets, maxSets))
        return Prescription(sets: sets, reps: exercise.hold == nil ? reps(exercise.slot) : nil,
                            holdSeconds: exercise.hold, restSeconds: rest(exercise.slot))
    }

    // MARK: Estimate (131g)

    public static let secondsPerSet = 40
    public static let secondsPerExercise = 60
    /// The plan may pass the asked time by at most this much.
    public static let overrunAllowance = 5 * 60

    /// 40 s a set (its seconds for a hold), doubled when done per side, plus rest between sets, plus
    /// 60 s for the exercise.
    public static func seconds(_ item: WorkoutItem, perSide: Bool) -> Int {
        seconds(sets: item.sets, holdSeconds: item.holdSeconds, restSeconds: item.restSeconds, perSide: perSide)
    }

    /// The one estimate formula; `build` uses it on prescriptions, `seconds(_:perSide:)` on rows.
    static func seconds(sets: Int, holdSeconds: Int?, restSeconds: Int, perSide: Bool) -> Int {
        let sets = max(sets, 0)
        let work = (holdSeconds ?? secondsPerSet) * (perSide ? 2 : 1)
        return sets * work + max(sets - 1, 0) * max(restSeconds, 0) + secondsPerExercise
    }

    public static func estimateSeconds(_ items: [WorkoutItem], bank: [String: Exercise]) -> Int {
        items.reduce(0) { $0 + seconds($1, perSide: bank[$1.exerciseId]?.perSide ?? false) }
    }

    /// Decision 132p: a build that came out short says so. The row count when there are fewer than 4
    /// rows and the estimate is more than 10 minutes under the asked time; nil otherwise. Nothing
    /// outside the options is ever added to fill the time.
    public static let fewRows = 4
    public static let fewRowsShortfallSeconds = 10 * 60

    public static func fewFit(_ items: [WorkoutItem], askedMinutes: Int, bank: [String: Exercise]) -> Int? {
        guard !items.isEmpty, items.count < fewRows else { return nil }
        let short = askedMinutes * 60 - estimateSeconds(items, bank: bank)
        return short > fewRowsShortfallSeconds ? items.count : nil
    }

    // MARK: Build (131f, 131g, 131h)

    private struct Pick {
        let exercise: Exercise
        let slotIndex: Int
        let order: Int
        var extraSets = 0
        let id: UUID

        var rank: Int { exercise.slot == .core ? Int.max : slotIndex }
    }

    /// Builds a workout for `request`. `seed` makes the random part reproducible; `weights` are the
    /// last saved weight per exercise (new rows start from them, else no weight). `avoiding` is what
    /// Shuffle draws away from (the exercises on screen): they come last in every slot, even after a
    /// bodyweight exercise (decision 131r).
    public static func build(_ request: WorkoutRequest, bank: [Exercise], history: RotationHistory,
                             seed: UInt64, weights: [String: WorkoutWeight] = [:],
                             language: ExerciseLanguage = .en, avoiding: Set<String> = []) -> WorkoutPlan {
        guard request.gear != nil else { return .needsGear }
        let slots = slots(for: request.focus)
        var bySlot: [ExerciseSlot: [Exercise]] = [:]
        for e in filter(bank, request) { bySlot[e.slot, default: []].append(e) }
        var rng = SeededGenerator(seed: seed)
        var uuidRng = SeededGenerator(seed: seed ^ 0x5EED_0F_1D5)
        let target = request.minutes * 60
        let limit = target + overrunAllowance
        var picks: [Pick] = []

        // The final order: as the slots are listed, core last, picks of one slot in pick order.
        func ordered(_ picks: [Pick]) -> [Pick] {
            picks.sorted { $0.rank != $1.rank ? $0.rank < $1.rank : $0.order < $1.order }
        }
        func estimate(_ picks: [Pick]) -> Int {
            var total = 0
            for (position, pick) in ordered(picks).enumerated() {
                let p = prescription(pick.exercise, effort: request.effort, position: position, extraSets: pick.extraSets)
                total += seconds(sets: p.sets, holdSeconds: p.holdSeconds, restSeconds: p.restSeconds,
                                 perSide: pick.exercise.perSide)
            }
            return total
        }

        // Exercises: one per slot in order, then again with families not used yet, until the next one
        // would pass the asked time by more than 5 minutes or nothing new fits.
        var used = Set<String>()
        var current = 0
        var stopped = false
        var round = 0
        while !stopped {
            var added = false
            for (index, slot) in slots.enumerated() {
                if round > 0 && current >= target { break }
                let candidates = (bySlot[slot] ?? []).filter { !used.contains($0.family) }
                guard !candidates.isEmpty else { continue }
                let choice = rotationPick(candidates, history: history, rng: &rng,
                                          preferEquipment: slot != .core, avoiding: avoiding)
                let next = Pick(exercise: choice, slotIndex: index, order: picks.count, id: uuid(&uuidRng))
                let after = estimate(picks + [next])
                if after > limit { stopped = true; break }
                picks.append(next)
                used.insert(choice.family)
                current = after
                added = true
            }
            round += 1
            if !added || current >= target { break }
        }

        guard !picks.isEmpty else { return .nothingFits(reason(request, bank: bank, slots: slots)) }

        // Sets: one more at a time from the top (up to 5), while the time isn't used.
        var growing = true
        while growing && current < target {
            growing = false
            for pick in ordered(picks) {
                guard current < target, let i = picks.firstIndex(where: { $0.id == pick.id }) else { break }
                var trial = picks
                trial[i].extraSets += 1
                let after = estimate(trial)
                // No change: this row is at five sets already.
                guard after > current else { continue }
                if after > limit { growing = false; break }
                picks = trial
                current = after
                growing = true
            }
        }
        return .workout(ordered(picks).enumerated().map { position, pick in
            let p = prescription(pick.exercise, effort: request.effort, position: position, extraSets: pick.extraSets)
            return WorkoutItem(id: pick.id, exerciseId: pick.exercise.id,
                               savedName: pick.exercise.name(in: language), sets: p.sets, reps: p.reps,
                               holdSeconds: p.holdSeconds, restSeconds: p.restSeconds,
                               weight: pick.exercise.takesWeight ? weights[pick.exercise.id] : nil)
        })
    }

    static func reason(_ request: WorkoutRequest, bank: [Exercise], slots: [ExerciseSlot]) -> NothingFitsReason {
        let gear = request.gear ?? []
        let inFocus = bank.filter { slots.contains($0.slot) }
        let gearFits = inFocus.filter { $0.gear.isSubset(of: gear) }
        if gearFits.isEmpty { return .equipment }
        if !gearFits.contains(where: { $0.skipFor.isDisjoint(with: request.skipped) }) { return .skippedAreas }
        return .effort
    }

    /// Within a slot (decisions 131h, 131r): what Shuffle avoids comes last; then, unless the slot is
    /// core, exercises that use some of the picked equipment come before those that need none; then
    /// the one least recently built into a saved workout; ties by a seeded draw over id order. Every
    /// candidate already obeys 131e, so an allowed exercise with any gear uses the picked equipment.
    /// Each tier only narrows the list, so with no equipment picked the draw is the same as before.
    static func rotationPick(_ candidates: [Exercise], history: RotationHistory,
                             rng: inout SeededGenerator, preferEquipment: Bool = false,
                             avoiding: Set<String> = []) -> Exercise {
        var candidates = candidates
        if !avoiding.isEmpty {
            let fresh = candidates.filter { !avoiding.contains($0.id) }
            if !fresh.isEmpty { candidates = fresh }
        }
        if preferEquipment {
            let equipped = candidates.filter { $0.gearMask != 0 }
            if !equipped.isEmpty { candidates = equipped }
        }
        let when = { (e: Exercise) in history.lastUsed[e.id] ?? .distantPast }
        let oldest = candidates.map(when).min() ?? .distantPast
        let tied = candidates.filter { when($0) == oldest }.sorted { $0.id < $1.id }
        return tied[Int(rng.next() % UInt64(tied.count))]
    }

    private static func uuid(_ rng: inout SeededGenerator) -> UUID {
        let a = rng.next(), b = rng.next()
        var bytes = [UInt8](repeating: 0, count: 16)
        for i in 0..<8 { bytes[i] = UInt8(truncatingIfNeeded: a >> (8 * i)); bytes[8 + i] = UInt8(truncatingIfNeeded: b >> (8 * i)) }
        bytes[6] = (bytes[6] & 0x0F) | 0x40
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    // MARK: Edits (131e)

    /// Exercises the row can be swapped for: the same slot, inside the request, of no family another
    /// row already has. Those that use the picked equipment first (decision 131r), then least
    /// recently used.
    public static func swapOffers(for item: WorkoutItem, in items: [WorkoutItem], request: WorkoutRequest,
                                  bank: [Exercise], byId: [String: Exercise]? = nil,
                                  history: RotationHistory = RotationHistory()) -> [Exercise] {
        let byId = byId ?? Dictionary(bank.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        guard let current = byId[item.exerciseId] else { return [] }
        var others = Set<String>()
        for row in items where row.id != item.id { if let f = byId[row.exerciseId]?.family { others.insert(f) } }
        let offers = filter(bank, request).filter {
            $0.id != current.id && $0.slot == current.slot && !others.contains($0.family)
        }
        let ordered = leastRecentFirst(offers, history: history)
        return ordered.filter { $0.gearMask != 0 } + ordered.filter { $0.gearMask == 0 }
    }

    /// Never used first, then oldest; ties keep the bank's order.
    static func leastRecentFirst(_ list: [Exercise], history: RotationHistory) -> [Exercise] {
        guard !history.lastUsed.isEmpty else { return list }
        return list.enumerated().sorted {
            let a = history.lastUsed[$0.element.id] ?? .distantPast, b = history.lastUsed[$1.element.id] ?? .distantPast
            return a != b ? a < b : $0.offset < $1.offset
        }.map(\.element)
    }

    /// Exercises to suggest on Add: inside the request and of a family not in the workout, the focus's
    /// slots first in their order, least recently used first within a slot.
    public static func addSuggestions(for items: [WorkoutItem], request: WorkoutRequest, bank: [Exercise],
                                      byId: [String: Exercise]? = nil,
                                      history: RotationHistory = RotationHistory()) -> [Exercise] {
        let byId = byId ?? Dictionary(bank.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var families = Set<String>()
        for row in items { if let f = byId[row.exerciseId]?.family { families.insert(f) } }
        let slots = slots(for: request.focus)
        let open = leastRecentFirst(filter(bank, request).filter { !families.contains($0.family) }, history: history)
        // The focus's slots first, in their order; the rest after, in bank order.
        var out: [Exercise] = []
        for slot in slots where !out.contains(where: { $0.slot == slot }) {
            out += open.filter { $0.slot == slot }
        }
        out += open.filter { !slots.contains($0.slot) }
        return out
    }

    /// Why `exercise` is outside the request, for the manual Add list (empty = inside). A request with
    /// no equipment chosen yet marks no gear.
    public static func marks(for exercise: Exercise, in items: [WorkoutItem], request: WorkoutRequest,
                             bank: [String: Exercise]) -> [AddMark] {
        var out: [AddMark] = []
        if let gear = request.gear {
            out += exercise.gear.subtracting(gear).sorted().map(AddMark.needs)
        }
        out += exercise.skipFor.intersection(request.skipped).sorted().map(AddMark.uses)
        if exercise.level == .harder && request.effort != .harder { out.append(.harder) }
        if let twin = items.first(where: { bank[$0.exerciseId]?.family == exercise.family }) {
            out.append(.sameKindAs(exerciseId: twin.exerciseId))
        }
        return out
    }

    /// A new row for `exercise` (manual Add, or a blank workout), with the slot's defaults.
    public static func newItem(_ exercise: Exercise, effort: WorkoutEffort = .normal,
                               weights: [String: WorkoutWeight] = [:], language: ExerciseLanguage = .en) -> WorkoutItem {
        let p = prescription(exercise, effort: effort, position: Int.max)
        return WorkoutItem(exerciseId: exercise.id, savedName: exercise.name(in: language), sets: p.sets,
                           reps: p.reps, holdSeconds: p.holdSeconds, restSeconds: p.restSeconds,
                           weight: exercise.takesWeight ? weights[exercise.id] : nil)
    }

    /// `item` swapped to `exercise`: the person's sets and rest stay, reps or hold follow the new
    /// exercise, and the weight is the new exercise's last saved one (or none).
    public static func swapped(_ item: WorkoutItem, to exercise: Exercise, weights: [String: WorkoutWeight] = [:],
                               language: ExerciseLanguage = .en) -> WorkoutItem {
        var out = item
        out.exerciseId = exercise.id
        out.savedName = exercise.name(in: language)
        if let hold = exercise.hold {
            out.holdSeconds = hold
            out.reps = nil
        } else {
            out.reps = item.reps ?? reps(exercise.slot)
            out.holdSeconds = nil
        }
        out.weight = exercise.takesWeight ? weights[exercise.id] : nil
        return out
    }
}
