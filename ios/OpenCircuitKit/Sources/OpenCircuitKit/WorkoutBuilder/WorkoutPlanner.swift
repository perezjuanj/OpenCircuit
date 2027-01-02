// The workout builder's rules (#504, decisions 131e to 131h, 133a to 133f): which exercises a request
// allows, the asks filled for each focus, sets, reps and rest, the time estimate, and the rotation
// that keeps workouts from repeating. Pure and seeded, so every pick is reproducible in a test.
//
// The numbers (3 x 10, 40 s a set, 60 s per exercise, the rests, the 12-sets-a-muscle ceiling) are
// OpenCircuit's defaults, not published figures.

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
    /// nil = no weight yet ("Add weight"), never a guessed number. For a row with per-set weights it
    /// mirrors the last stated set, so "new workouts start from it" (131k) keeps working (135d).
    public var weight: WorkoutWeight?
    /// A weight per set (decision 135b), from a typed workout ("set 1-2 at 30 kg, set 3 at 25 kg") or
    /// the row editor. nil entries are sets the text gave no weight. nil = one weight for every set.
    public var perSetWeights: [WorkoutWeight?]?
    /// Reps per set ("12/10/8"); `reps` mirrors the last entry. nil = the same reps every set.
    public var perSetReps: [Int]?
    /// true = the person SAID bodyweight: the row never asks to "Add weight", whatever the exercise's
    /// gear tag says (135b). nil = not stated (older rows decode to nil and encode as before).
    public var bodyweight: Bool?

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

    // MARK: Asks (133b)

    /// One pick to make: a slot, with soft preferences for the exercise's kind and primary muscles.
    /// Preferences are tiers inside the pick (they only narrow the candidates); the 131e rules stay hard.
    public struct PlanAsk: Equatable, Sendable {
        public let slot: ExerciseSlot
        public let kind: ExerciseKind?
        public let muscles: Set<MuscleGroup>?
        /// The emphasis's own ask (133f): for it, and only it, the named muscle outranks equipment,
        /// so a bodyweight good morning still serves "legs, hamstrings" on a dumbbell day.
        public let emphasisAsk: Bool

        init(_ slot: ExerciseSlot, _ kind: ExerciseKind? = nil, _ muscles: Set<MuscleGroup>? = nil,
             emphasisAsk: Bool = false) {
            self.slot = slot
            self.kind = kind
            self.muscles = muscles
            self.emphasisAsk = emphasisAsk
        }
    }

    /// The asks per focus (decision 133b, tuned by 133i): compounds carry the session, isolations
    /// follow, and every focus but core ends with its single optional core ask (133d). Muscle
    /// preferences keep a pull day's balance: back work before and above arm work, one rear-delt
    /// pick; a second row or pulldown comes before pullovers, pull-aparts and shrugs (133i). The
    /// order also decides what the per-length exercise cap keeps.
    public static func asks(for focus: WorkoutFocus) -> [PlanAsk] {
        switch focus {
        case .fullBody: return [PlanAsk(.squat, .compound), PlanAsk(.pushH, .compound), PlanAsk(.hinge, .compound),
                                PlanAsk(.pullH, .compound), PlanAsk(.lunge, .compound), PlanAsk(.pushV, .compound),
                                PlanAsk(.pullV, .compound), PlanAsk(.shoulders, .isolation), PlanAsk(.biceps),
                                PlanAsk(.triceps), PlanAsk(.calves), PlanAsk(.core)]
        case .upperBody: return [PlanAsk(.pushH, .compound), PlanAsk(.pullH, .compound), PlanAsk(.pushV, .compound),
                                 PlanAsk(.pullV, .compound), PlanAsk(.biceps), PlanAsk(.triceps),
                                 PlanAsk(.shoulders, .isolation), PlanAsk(.pullH, .isolation, [.shoulders]),
                                 PlanAsk(.core)]
        case .lowerBody: return [PlanAsk(.squat, .compound), PlanAsk(.hinge, .compound, [.hamstrings]),
                                 PlanAsk(.lunge, .compound), PlanAsk(.hinge, .isolation, [.hamstrings]),
                                 PlanAsk(.calves), PlanAsk(.squat, .isolation, [.quads]), PlanAsk(.core)]
        case .push: return [PlanAsk(.pushH, .compound), PlanAsk(.pushV, .compound), PlanAsk(.pushH, .compound),
                            PlanAsk(.shoulders, .isolation), PlanAsk(.pushH, .isolation), PlanAsk(.triceps),
                            PlanAsk(.triceps), PlanAsk(.core)]
        case .pull: return [PlanAsk(.pullH, .compound, [.lats]), PlanAsk(.pullV, .compound),
                            PlanAsk(.pullH, .compound, [.lats]), PlanAsk(.biceps),
                            PlanAsk(.pullH, .isolation, [.shoulders]), PlanAsk(.pullV, .isolation, [.lats]),
                            PlanAsk(.biceps), PlanAsk(.core)]
        case .core: return [PlanAsk(.core), PlanAsk(.core), PlanAsk(.core), PlanAsk(.core)]
        }
    }

    /// `asks(for:)` plus the emphasis's extra ask (decision 133f), inserted after the day's first
    /// compounds and early enough to land inside the per-length cap (133i); the emphasis never
    /// widens the focus. Also returns how many leading asks form the session's base: the base gets
    /// its fourth-set boost before any later ask runs (133i).
    static func plan(for request: WorkoutRequest) -> (asks: [PlanAsk], priority: Int) {
        var list = asks(for: request.focus)
        var priority = min(4, list.count)
        // Abs asked for by name are picked right after the two main lifts, so time never drops them
        // even at 20 minutes (133m). They still come last in the workout.
        if request.wantsCore == true, request.focus != .core {
            list.removeAll { $0.slot == .core }
            list.insert(PlanAsk(.core), at: min(2, list.count))
            priority = min(priority + 1, list.count)
        }
        guard let emphasis = request.emphasis else { return (list, priority) }
        let muscles = emphasis.muscleGroups
        let slots: [ExerciseSlot]
        switch emphasis {
        case .chest: slots = [.pushH]
        case .back: slots = [.pullH]
        case .shoulders: slots = [.shoulders]
        case .biceps: slots = [.biceps]
        case .triceps: slots = [.triceps]
        case .arms: slots = [.biceps, .triceps]
        case .quads: slots = [.squat]
        case .hamstrings: slots = [.hinge]
        case .glutes: slots = [.hinge]
        }
        let present = Set(list.map(\.slot))
        let extras = slots.filter { present.contains($0) }.map { PlanAsk($0, nil, muscles, emphasisAsk: true) }
        guard !extras.isEmpty else { return (list, priority) }
        list.insert(contentsOf: extras, at: min(3, list.count))
        priority += extras.count
        return (list, priority)
    }

    /// The slots a focus draws from, in ask order without repeats (Add lists group by these).
    public static func slots(for focus: WorkoutFocus) -> [ExerciseSlot] {
        var seen = Set<ExerciseSlot>()
        return asks(for: focus).map(\.slot).filter { seen.insert($0).inserted }
    }

    // MARK: Hard rules (131e)

    /// The exercise's gear is inside the request's gear, none of its areas is skipped, and a harder
    /// one only when effort is harder. The family rule is per workout (`build`, `swapOffers`,
    /// `addSuggestions`): at most two of a family, the second only once fresh families ran out (133c).
    public static func allows(_ exercise: Exercise, _ request: WorkoutRequest) -> Bool {
        guard let gear = request.gear else { return false }
        return allows(exercise, gear: Gear.mask(gear), skipped: BodyArea.mask(request.skipped), effort: request.effort)
    }

    /// The same rule on bits: every gear bit of the exercise is owned, no skipped bit is shared.
    static func allows(_ exercise: Exercise, gear: UInt16, skipped: UInt16, effort: WorkoutEffort) -> Bool {
        exercise.gearMask & ~gear == 0
            && exercise.skipMask & skipped == 0
            && !tooHard(exercise, gear: gear, effort: effort)
    }

    /// `harder` exercises wait for harder effort, except that a normal day with a pull-up bar and no
    /// cables gets its pull-ups: nothing else picked pulls from above (133k).
    static func tooHard(_ exercise: Exercise, gear: UInt16, effort: WorkoutEffort) -> Bool {
        guard exercise.level == .harder, effort != .harder else { return false }
        return !(effort == .normal && exercise.slot == .pullV && gear & Gear.mask([.cables]) == 0)
    }

    /// `allows` for one request over many exercises.
    static func filter(_ bank: [Exercise], _ request: WorkoutRequest) -> [Exercise] {
        guard let gear = request.gear else { return [] }
        let g = Gear.mask(gear), s = BodyArea.mask(request.skipped)
        // Rear delts are pull work, so a push day never draws them (133k).
        return bank.filter {
            allows($0, gear: g, skipped: s, effort: request.effort)
                && !(request.focus == .push && $0.family == rearDeltFamily)
        }
    }

    // MARK: Sets (131g)

    public struct Prescription: Equatable, Sendable {
        public let sets: Int
        public let reps: Int?
        public let holdSeconds: Int?
        public let restSeconds: Int
    }

    public static let maxSets = 5
    /// One session never programs more than this many sets whose primary muscles include one muscle
    /// (decision 133e). An OpenCircuit ceiling, not a published figure.
    public static let maxSetsPerMuscle = 12

    static let rearDeltFamily = "rear" // i18n: machine

    static func baseSets(_ slot: ExerciseSlot) -> Int { 3 }

    /// Isolation work runs lighter and shorter than compounds (133i): 12 reps with 60 s rests, vs
    /// 10 reps with 90 s; core stays short at 45 s.
    static func reps(_ exercise: Exercise) -> Int {
        if exercise.slot == .core { return 10 }
        return exercise.kind == .isolation ? 12 : 10
    }

    static func rest(_ exercise: Exercise) -> Int {
        if exercise.slot == .core { return 45 }
        return exercise.kind == .isolation ? 60 : 90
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
        return Prescription(sets: sets, reps: exercise.hold == nil ? reps(exercise) : nil,
                            holdSeconds: exercise.hold, restSeconds: rest(exercise))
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

    /// Decisions 132p and 133e: a build that came out short says so. The row count when the estimate
    /// is more than 10 minutes under the asked time; nil otherwise. Nothing outside the options is
    /// ever added to fill the time, so a thin bank shows as a short, honest plan.
    public static let fewRowsShortfallSeconds = 10 * 60

    public static func fewFit(_ items: [WorkoutItem], askedMinutes: Int, bank: [String: Exercise]) -> Int? {
        guard !items.isEmpty else { return nil }
        let short = askedMinutes * 60 - estimateSeconds(items, bank: bank)
        return short > fewRowsShortfallSeconds ? items.count : nil
    }

    // MARK: Build (131g, 131h, 133b, 133c, 133d, 133e)

    private struct Pick {
        let exercise: Exercise
        let askIndex: Int
        let order: Int
        var extraSets = 0
        /// Decision 133f: the first two emphasis-matched picks start one set higher, so a named
        /// muscle shows more work even when no extra exercise exists for the gear.
        var boosted = false
        let id: UUID

        /// Compounds first, isolations after, core last (133a), each block in ask order.
        var rank: Int { exercise.slot == .core ? 2 : exercise.kind == .isolation ? 1 : 0 }
    }

    /// How many exercises besides core a session holds at most (133i): about 5 total at 20-30
    /// minutes, 7 at 40-45, 8 at 60 and 10 at 75+. Leftover time first becomes a fourth set on the
    /// main compounds, not more exercises. An OpenCircuit ceiling, not a published figure.
    public static func maxNonCoreExercises(minutes: Int) -> Int {
        minutes <= 30 ? 4 : minutes <= 45 ? 6 : minutes < 75 ? 7 : 9
    }

    /// Builds a workout for `request`. `seed` makes the random part reproducible; `weights` are the
    /// last saved weight per exercise (new rows start from them, else no weight). `avoiding` is what
    /// Shuffle draws away from (the exercises on screen): they come last in every pick, even after a
    /// bodyweight exercise (decision 131r).
    public static func build(_ request: WorkoutRequest, bank: [Exercise], history: RotationHistory,
                             seed: UInt64, weights: [String: WorkoutWeight] = [:],
                             language: ExerciseLanguage = .en, avoiding: Set<String> = []) -> WorkoutPlan {
        guard request.gear != nil else { return .needsGear }
        let (asks, priorityCount) = plan(for: request)
        var bySlot: [ExerciseSlot: [Exercise]] = [:]
        for e in filter(bank, request) { bySlot[e.slot, default: []].append(e) }
        var rng = SeededGenerator(seed: seed)
        var uuidRng = SeededGenerator(seed: seed ^ 0x5EED_0F_1D5)
        let emphasis = request.emphasis?.muscleGroups
        let target = request.minutes * 60
        let limit = target + overrunAllowance
        let gearPicked = !(request.gear ?? []).isEmpty
        let cap = maxNonCoreExercises(minutes: request.minutes)
        var picks: [Pick] = []

        func ordered(_ picks: [Pick]) -> [Pick] {
            // Compounds, then isolations, then core (133a); inside a block, the order picked, so a
            // later round's pick never jumps ahead of the session's real work (133i).
            picks.sorted { $0.rank != $1.rank ? $0.rank < $1.rank : $0.order < $1.order }
        }
        func prescription(of pick: Pick, position: Int) -> Prescription {
            Self.prescription(pick.exercise, effort: request.effort, position: position,
                              extraSets: pick.extraSets + (pick.boosted ? 1 : 0))
        }
        func estimate(_ picks: [Pick]) -> Int {
            var total = 0
            for (position, pick) in ordered(picks).enumerated() {
                let p = prescription(of: pick, position: position)
                total += seconds(sets: p.sets, holdSeconds: p.holdSeconds, restSeconds: p.restSeconds,
                                 perSide: pick.exercise.perSide)
            }
            return total
        }
        func setsByPrimaryMuscle(_ picks: [Pick]) -> [MuscleGroup: Int] {
            var out: [MuscleGroup: Int] = [:]
            for (position, pick) in ordered(picks).enumerated() {
                let sets = prescription(of: pick, position: position).sets
                for m in pick.exercise.muscles.primary { out[m, default: 0] += sets }
            }
            return out
        }
        func matches(_ e: Exercise, _ muscles: Set<MuscleGroup>?) -> Bool {
            guard let muscles else { return false }
            return e.muscles.primary.contains(where: muscles.contains)
        }

        // Exercises: each ask in order picks a fresh family first; a second exercise of a used family
        // comes when the ask's kind has no fresh family left (a second row before a first shrug, 133c
        // as amended by 133i) and never a third. On a gear day an equipped second-of-family beats a
        // fresh bodyweight family (131r hardened by 133i: superman never outranks a real row). A pull
        // day keeps back work at or above biceps work, an upper day keeps the press and pull sides
        // within one exercise of each other (133b), and a lower day keeps hamstring sets at or above
        // half the quad sets (133i), whatever the bank offers.
        var familyCount: [String: Int] = [:]
        var usedIds = Set<String>()
        var boostsLeft = emphasis == nil ? 0 : 2
        var current = 0
        var stopped = false

        func quadHamGuardFails(adding candidate: Exercise?, to picks: [Pick]) -> Bool {
            guard request.focus == .lowerBody else { return false }
            var trial = picks
            if let candidate {
                guard candidate.muscles.primary.contains(.quads) else { return false }
                trial.append(Pick(exercise: candidate, askIndex: 0, order: picks.count, id: UUID()))
            }
            let sets = setsByPrimaryMuscle(trial)
            // Before any hamstring work lands (the first squat of round 0) there is nothing to balance.
            guard sets[.hamstrings, default: 0] > 0 else { return false }
            return sets[.quads, default: 0] > 2 * sets[.hamstrings, default: 0]
        }

        func runAsks(round: Int, range: Range<Int>) -> Bool {
            var added = false
            for (index, ask) in zip(range, asks[range]) {
                if stopped { break }
                if round > 0 && current >= target { break }
                let nonCore = picks.filter { $0.exercise.slot != .core }.count
                if ask.slot != .core && nonCore >= cap { continue }
                if ask.slot == .core && request.focus != .core && round > 0 { continue }
                if request.focus == .pull && ask.slot == .biceps {
                    let back = picks.filter {
                        $0.exercise.slot == .pullV
                            || !Set($0.exercise.muscles.primary).isDisjoint(with: [.lats, .traps, .lowerBack])
                    }.count
                    let biceps = picks.filter { $0.exercise.muscles.primary.contains(.biceps) }.count
                    guard back > biceps else { continue }
                }
                if request.focus == .upperBody {
                    let push = picks.filter { $0.exercise.slot == .pushH || $0.exercise.slot == .pushV }.count
                    let pull = picks.filter { $0.exercise.slot == .pullH || $0.exercise.slot == .pullV }.count
                    if ask.slot == .pushH || ask.slot == .pushV, push > pull { continue }
                    if ask.slot == .pullH || ask.slot == .pullV, pull > push { continue }
                }
                // (133i) Three or four presses carry a push day; the rest is isolation work.
                if request.focus == .push, ask.kind == .compound, ask.slot == .pushH || ask.slot == .pushV {
                    let presses = picks.filter {
                        ($0.exercise.slot == .pushH || $0.exercise.slot == .pushV) && $0.exercise.kind == .compound
                    }.count
                    guard presses < 4 else { continue }
                }
                let setsSoFar = setsByPrimaryMuscle(picks)
                // (133k) Three loaded rows or pulldowns leave no place for a bodyweight pull.
                let pullsLoaded = request.focus == .pull && picks.filter {
                    ($0.exercise.slot == .pullH || $0.exercise.slot == .pullV)
                        && $0.exercise.kind == .compound && $0.exercise.gearMask != 0
                }.count >= 3
                let allowed = (bySlot[ask.slot] ?? []).filter { e in
                    if pullsLoaded, e.slot != .core, e.gearMask == 0 { return false }
                    guard !usedIds.contains(e.id), familyCount[e.family, default: 0] < 2 else { return false }
                    // 133e: never add an exercise that would push a primary muscle past the ceiling.
                    let sets = Self.prescription(e, effort: request.effort, position: 0).sets
                    return !e.muscles.primary.contains { setsSoFar[$0, default: 0] + sets > maxSetsPerMuscle }
                }
                let fresh = allowed.filter { familyCount[$0.family, default: 0] == 0 }
                // Layered pool: the ask's kind prefers fresh families, then a second of a family
                // (133c as amended by 133i), then anything fresh, then anything allowed. What
                // Shuffle avoids drops out of a layer first, so a shown exercise never pins its
                // layer when another choice exists (131r).
                var layers: [[Exercise]]
                if let kind = ask.kind {
                    layers = [fresh.filter { $0.kind == kind }, allowed.filter { $0.kind == kind }, fresh, allowed]
                } else {
                    layers = [fresh, allowed]
                }
                var pool = layers.compactMap { layer -> [Exercise]? in
                    var kept = layer.filter { !avoiding.contains($0.id) }
                    // With equipment picked, a layer's equipped members beat its bodyweight ones
                    // (133i) -- except for the emphasis's ask, where the muscle wins.
                    if gearPicked, ask.slot != .core, !ask.emphasisAsk {
                        let equipped = kept.filter { $0.gearMask != 0 }
                        if !equipped.isEmpty { kept = equipped }
                    }
                    return kept.isEmpty ? nil : kept
                }.first ?? layers.first { !$0.isEmpty } ?? []
                if gearPicked, ask.slot != .core, !pool.isEmpty, pool.allSatisfy({ $0.gearMask == 0 }) {
                    // Shuffle's avoiding outranks the hardening: a shown equipment exercise never
                    // forces itself back when only bodyweight is left unshown (131r).
                    let equipped = allowed.filter { $0.gearMask != 0 && !avoiding.contains($0.id) }
                    if !equipped.isEmpty { pool = equipped }
                }
                guard !pool.isEmpty else { continue }
                let choice = rotationPick(pool, kind: ask.kind, muscles: ask.muscles, emphasis: emphasis,
                                          history: history, rng: &rng,
                                          preferEquipment: ask.slot != .core,
                                          muscleFirst: ask.emphasisAsk, avoiding: avoiding)
                if quadHamGuardFails(adding: choice, to: picks) { continue }
                var next = Pick(exercise: choice, askIndex: index, order: picks.count, id: uuid(&uuidRng))
                if boostsLeft > 0, choice.slot != .core, matches(choice, emphasis) {
                    next.boosted = true
                }
                let after = estimate(picks + [next])
                if after > limit { stopped = true; break }
                picks.append(next)
                if next.boosted { boostsLeft -= 1 }
                familyCount[choice.family, default: 0] += 1
                usedIds.insert(choice.id)
                current = after
                added = true
            }
            return added
        }

        // The base session (the leading asks), then a fourth set on its first two compounds, then
        // the remaining asks and extra rounds only if time still remains, then single sets (133i).
        func mainCompoundBoost() {
            var changed = true
            while changed && current < target {
                changed = false
                let mains = picks.filter { $0.exercise.kind == .compound && $0.exercise.slot != .core }
                    .sorted { $0.order < $1.order }.prefix(2)
                for main in mains {
                    guard current < target, let i = picks.firstIndex(where: { $0.id == main.id }) else { break }
                    let position = ordered(picks).firstIndex { $0.id == main.id } ?? 0
                    guard prescription(of: picks[i], position: position).sets < 4 else { continue }
                    var trial = picks
                    trial[i].extraSets += 1
                    let sets = setsByPrimaryMuscle(trial)
                    // The 12-set ceiling (133e) and the lower day's quad balance (133i) hold here too.
                    if main.exercise.muscles.primary.contains(where: { sets[$0, default: 0] > maxSetsPerMuscle }) { continue }
                    if request.focus == .lowerBody, main.exercise.muscles.primary.contains(.quads),
                       sets[.hamstrings, default: 0] > 0,
                       sets[.quads, default: 0] > 2 * sets[.hamstrings, default: 0] { continue }
                    let after = estimate(trial)
                    guard after > current, after <= limit else { continue }
                    picks = trial
                    current = after
                    changed = true
                }
            }
        }
        _ = runAsks(round: 0, range: 0..<priorityCount)
        mainCompoundBoost()
        _ = runAsks(round: 0, range: priorityCount..<asks.count)
        guard !picks.isEmpty else { return .nothingFits(reason(request, bank: bank, slots: asks.map(\.slot))) }

        var round = 1
        while current < target && !stopped {
            guard runAsks(round: round, range: 0..<asks.count) else { break }
            round += 1
        }

        // Sets: one more at a time while the time isn't used -- the emphasis's exercises first, then
        // plan order; a core exercise only on a core day (133d), at most 5 per exercise and 12 per
        // primary muscle (133e); quads stay within twice the hamstring sets on a lower day (133i).
        func growthOrder(_ picks: [Pick]) -> [Pick] {
            let inOrder = ordered(picks)
            guard let emphasis else { return inOrder }
            return inOrder.filter { matches($0.exercise, emphasis) } + inOrder.filter { !matches($0.exercise, emphasis) }
        }
        var growing = true
        while growing && current < target {
            growing = false
            for pick in growthOrder(picks) {
                guard current < target, let i = picks.firstIndex(where: { $0.id == pick.id }) else { break }
                if pick.exercise.slot == .core && request.focus != .core { continue }
                // Isolation work stays at four sets; only compounds may reach five (133i).
                if pick.exercise.kind == .isolation {
                    let position = ordered(picks).firstIndex { $0.id == pick.id } ?? 0
                    if prescription(of: picks[i], position: position).sets >= 4 { continue }
                }
                let setsSoFar = setsByPrimaryMuscle(picks)
                if pick.exercise.muscles.primary.contains(where: { setsSoFar[$0, default: 0] >= maxSetsPerMuscle }) {
                    continue
                }
                var trial = picks
                trial[i].extraSets += 1
                if request.focus == .lowerBody, pick.exercise.muscles.primary.contains(.quads) {
                    let sets = setsByPrimaryMuscle(trial)
                    if sets[.hamstrings, default: 0] > 0,
                       sets[.quads, default: 0] > 2 * sets[.hamstrings, default: 0] { continue }
                }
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
            let p = prescription(of: pick, position: position)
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

    /// One pick (decisions 131h, 131r, 133b, 133f). Tiers, each only narrowing the candidates: what
    /// Shuffle avoids goes last; the ask's kind; the ask's muscles; the emphasis's muscles; exercises
    /// that use some of the picked equipment before those that need none, with band-only moves after
    /// the rest of the equipment (131r and 133i, unless the slot is core); the one least recently
    /// built into a saved workout; ties by a seeded draw over id order. The muscle tiers outrank the
    /// equipment tier so a named muscle is served even when only a bodyweight move works it; the
    /// build's pool already prefers equipped candidates for a slot (133i).
    static func rotationPick(_ candidates: [Exercise], kind: ExerciseKind? = nil,
                             muscles: Set<MuscleGroup>? = nil, emphasis: Set<MuscleGroup>? = nil,
                             history: RotationHistory, rng: inout SeededGenerator,
                             preferEquipment: Bool = false, muscleFirst: Bool = false,
                             avoiding: Set<String> = []) -> Exercise {
        var candidates = candidates
        func narrow(_ keep: (Exercise) -> Bool) {
            let kept = candidates.filter(keep)
            if !kept.isEmpty { candidates = kept }
        }
        if !avoiding.isEmpty { narrow { !avoiding.contains($0.id) } }
        if let kind { narrow { $0.kind == kind } }
        if muscleFirst, let muscles { narrow { $0.muscles.primary.contains(where: muscles.contains) } }
        if muscleFirst, let emphasis { narrow { $0.muscles.primary.contains(where: emphasis.contains) } }
        if preferEquipment {
            narrow { $0.gearMask != 0 }
            // 133i: a band move never beats barbells, dumbbells, cables or machines when those are
            // picked; on a bands-only day the pool is all bands and this narrows nothing.
            narrow { $0.gear != [.bands] }
        }
        if !muscleFirst, let muscles { narrow { $0.muscles.primary.contains(where: muscles.contains) } }
        if !muscleFirst, let emphasis { narrow { $0.muscles.primary.contains(where: emphasis.contains) } }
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

    // MARK: Edits (131e, 133c)

    /// How many rows of `items` (other than `except`) are of each family.
    private static func familyCounts(_ items: [WorkoutItem], byId: [String: Exercise], except: UUID? = nil) -> [String: Int] {
        var out: [String: Int] = [:]
        for row in items where row.id != except {
            if let f = byId[row.exerciseId]?.family { out[f, default: 0] += 1 }
        }
        return out
    }

    /// Exercises the row can be swapped for: the same slot, inside the request, not already a row,
    /// and of no family that already has two other rows (133c). Fresh families first, then a used
    /// family's second variation; those that use the picked equipment first within each (131r), then
    /// least recently used.
    public static func swapOffers(for item: WorkoutItem, in items: [WorkoutItem], request: WorkoutRequest,
                                  bank: [Exercise], byId: [String: Exercise]? = nil,
                                  history: RotationHistory = RotationHistory()) -> [Exercise] {
        let byId = byId ?? Dictionary(bank.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        guard let current = byId[item.exerciseId] else { return [] }
        let counts = familyCounts(items, byId: byId, except: item.id)
        let rowIds = Set(items.filter { $0.id != item.id }.map(\.exerciseId))
        let offers = filter(bank, request).filter {
            $0.id != current.id && !rowIds.contains($0.id) && $0.slot == current.slot
                && counts[$0.family, default: 0] < 2
        }
        let ordered = leastRecentFirst(offers, history: history)
        func block(_ list: [Exercise]) -> [Exercise] {
            list.filter { $0.gearMask != 0 } + list.filter { $0.gearMask == 0 }
        }
        return block(ordered.filter { counts[$0.family, default: 0] == 0 })
            + block(ordered.filter { counts[$0.family, default: 0] > 0 })
    }

    /// Never used first, then oldest; ties keep the bank's order.
    static func leastRecentFirst(_ list: [Exercise], history: RotationHistory) -> [Exercise] {
        guard !history.lastUsed.isEmpty else { return list }
        return list.enumerated().sorted {
            let a = history.lastUsed[$0.element.id] ?? .distantPast, b = history.lastUsed[$1.element.id] ?? .distantPast
            return a != b ? a < b : $0.offset < $1.offset
        }.map(\.element)
    }

    /// Exercises to suggest on Add: inside the request, not already a row, and under the family cap
    /// (133c); the focus's slots first in their order, fresh families before a second variation,
    /// least recently used within a slot.
    public static func addSuggestions(for items: [WorkoutItem], request: WorkoutRequest, bank: [Exercise],
                                      byId: [String: Exercise]? = nil,
                                      history: RotationHistory = RotationHistory()) -> [Exercise] {
        let byId = byId ?? Dictionary(bank.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let counts = familyCounts(items, byId: byId)
        let rowIds = Set(items.map(\.exerciseId))
        let slots = slots(for: request.focus)
        let open = leastRecentFirst(filter(bank, request).filter {
            !rowIds.contains($0.id) && counts[$0.family, default: 0] < 2
        }, history: history)
        let fresh = open.filter { counts[$0.family, default: 0] == 0 }
        let second = open.filter { counts[$0.family, default: 0] > 0 }
        var out: [Exercise] = []
        for slot in slots where !out.contains(where: { $0.slot == slot }) {
            out += fresh.filter { $0.slot == slot } + second.filter { $0.slot == slot }
        }
        out += fresh.filter { !slots.contains($0.slot) } + second.filter { !slots.contains($0.slot) }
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
        if tooHard(exercise, gear: Gear.mask(request.gear ?? []), effort: request.effort) { out.append(.harder) }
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
            out.reps = item.reps ?? reps(exercise)
            out.holdSeconds = nil
        }
        out.weight = exercise.takesWeight ? weights[exercise.id] : nil
        return out
    }
}
