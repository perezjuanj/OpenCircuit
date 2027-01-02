// Following a saved workout (#504, decision 132): which exercise and set is next, the sets logged so far,
// the rest between sets, holds, pause, skip, jump and undo. A pure value with injected time, so every
// rule is tested without a clock, a screen or a recorder.
//
// Times are absolute: a rest ends at a date and a hold counts from the date it started, so the run is
// right after the app was suspended, minimized or the phone locked. A pause (the workout's own, mirrored
// here) freezes both and shifts them by its length when it ends, so a pause never eats rest.
//
// The run never reads or writes Apple Health, and it never ends the workout: after the last set it says
// all sets are done and waits.

import Foundation

/// Which recorder the run follows.
public enum WorkoutRunDevice: String, Codable, CaseIterable, Sendable {
    case ring, strap
}

/// One logged set (decision 132k): what the person tapped, never a guess.
public struct WorkoutLoggedSet: Codable, Equatable, Hashable, Sendable {
    /// The planned row (`WorkoutItem.id`).
    public var rowId: UUID
    public var exerciseId: String
    public var name: String
    /// 1-based within its row.
    public var setNumber: Int
    /// Reps done, for a reps row.
    public var reps: Int?
    /// Seconds held, for a hold.
    public var seconds: Int?
    /// nil = logged without a weight.
    public var weight: WorkoutWeight?
    public var at: Date

    public init(rowId: UUID, exerciseId: String, name: String, setNumber: Int, reps: Int?, seconds: Int?,
                weight: WorkoutWeight?, at: Date) {
        self.rowId = rowId
        self.exerciseId = exerciseId
        self.name = name
        self.setNumber = setNumber
        self.reps = reps
        self.seconds = seconds
        self.weight = weight
        self.at = at
    }
}

public struct WorkoutRun: Equatable, Sendable {
    /// A planned row as the run needs it.
    public struct Row: Equatable, Sendable {
        public let item: WorkoutItem
        /// The bank's name in the app's language, or the saved name for an id the bank lacks.
        public let name: String
        /// Done one side, then the other ("each side"); a hold counts down each side in turn.
        public let perSide: Bool

        public init(item: WorkoutItem, name: String, perSide: Bool) {
            self.item = item
            self.name = name
            self.perSide = perSide
        }

        public var id: UUID { item.id }
        public var isHold: Bool { item.holdSeconds != nil }
    }

    /// What the next set starts from: the steppers' values.
    public struct Draft: Equatable, Sendable {
        public var weight: WorkoutWeight?
        public var reps: Int?
        public var seconds: Int?
    }

    public struct Hold: Equatable, Sendable {
        /// When the current side's countdown started (moved later by every pause).
        public var startedAt: Date
        /// 1, then 2 for a per-side hold.
        public var side: Int
        /// Seconds per side.
        public let target: Int
        public let weight: WorkoutWeight?
        /// Seconds the first side was held, once the second side runs (132q-5: the set logs the
        /// shorter side).
        public var firstSideSeconds: Int? = nil

        /// What the set logs once the side it is on ended after `held` seconds.
        func setSeconds(lastSide held: Int) -> Int { firstSideSeconds.map { min($0, held) } ?? held }

        /// The second side starts at `time`, the first having been held `held` seconds.
        func secondSide(from time: Date, firstHeld held: Int) -> Hold {
            var next = self
            next.firstSideSeconds = held
            next.side = 2
            next.startedAt = time
            return next
        }
    }

    public struct Rest: Equatable, Sendable {
        /// When the rest is over (moved later by every pause, and by plus and minus 15 s).
        public var endsAt: Date
        /// The rest's length so far, for "of 1:30".
        public var total: Int
    }

    public enum Phase: Equatable, Sendable {
        case exercise
        case hold(Hold)
        case rest(Rest)
        /// Nothing left that isn't skipped. Never ends the workout by itself (132j).
        case allDone
    }

    /// Something the screen acts on (a buzz, a line), coming out of `tick`.
    public enum Event: Equatable, Sendable {
        case restOver
        case holdSideOver
        case holdDone(WorkoutLoggedSet)
    }

    /// Everything undo puts back. The workout's pause is not in it: undo never pauses or resumes.
    public struct Snapshot: Equatable, Sendable {
        public let current: Int
        public let logged: [WorkoutLoggedSet]
        public let skipped: Set<UUID>
        public let phase: Phase
        public let drafts: [UUID: Draft]
    }

    public static let restStep = 15
    /// A clock reading this much earlier than the latest one is the phone's clock set back (132q-4);
    /// less is time-sync jitter.
    public static let clockSlack: TimeInterval = 1

    public let rows: [Row]
    public private(set) var current: Int
    public private(set) var logged: [WorkoutLoggedSet] = []
    /// Rows the person skipped: their sets left undone, picked up again from the list.
    public private(set) var skipped: Set<UUID> = []
    public private(set) var phase: Phase = .exercise
    /// The workout is paused since then.
    public private(set) var pausedAt: Date?
    public private(set) var drafts: [UUID: Draft]
    /// The latest clock reading the run has seen, to notice the phone's clock being set back.
    public private(set) var latestClock: Date?
    private var undoStack: [Snapshot] = []
    /// The state when the running hold was started: what undo of its set puts back.
    private var holdOrigin: Snapshot?

    /// `lastWeights`: the last logged weight per exercise id (from earlier workouts' logs). A row starts
    /// from it, else from the saved workout's weight, else no weight ("Add weight"), never a guess (132f).
    /// A row with per-set targets starts each set from its own planned entry instead (135e), and a row
    /// whose text said bodyweight starts without a weight.
    public init(rows: [Row], lastWeights: [String: WorkoutWeight] = [:]) {
        self.rows = rows
        current = 0
        var drafts: [UUID: Draft] = [:]
        for row in rows {
            let item = row.item
            var weight = item.bodyweight == true ? nil : (lastWeights[item.exerciseId] ?? item.weight)
            if let planned = item.perSetWeights?.first, let w = planned { weight = w }
            var reps = item.reps
            if let planned = item.perSetReps?.first { reps = planned }
            drafts[row.id] = Draft(weight: weight, reps: reps, seconds: item.holdSeconds)
        }
        self.drafts = drafts
        if rows.isEmpty || nextPosition(from: 0) == nil { phase = .allDone } else { current = nextPosition(from: 0)! }
    }

    // MARK: Reading

    public var snapshot: Snapshot {
        Snapshot(current: current, logged: logged, skipped: skipped, phase: phase, drafts: drafts)
    }

    public var currentRow: Row? { rows.indices.contains(current) ? rows[current] : nil }

    public func done(_ rowId: UUID) -> Int { logged.reduce(0) { $0 + ($1.rowId == rowId ? 1 : 0) } }

    public func remaining(_ row: Row) -> Int { max(0, row.item.sets - done(row.id)) }

    public func isFinished(_ row: Row) -> Bool { remaining(row) == 0 }

    /// The set the current row is on (1-based), never past its last.
    public var currentSetNumber: Int {
        guard let row = currentRow else { return 0 }
        return min(done(row.id) + 1, row.item.sets)
    }

    public var totalSets: Int { rows.reduce(0) { $0 + max(0, $1.item.sets) } }
    public var doneSets: Int { logged.count }
    public var isPaused: Bool { pausedAt != nil }
    public var canUndo: Bool { !undoStack.isEmpty }
    /// Sets left undone in skipped rows, for the all-done screen.
    public var skippedSetsLeft: Int { rows.filter { skipped.contains($0.id) }.reduce(0) { $0 + remaining($1) } }

    public func draft(_ rowId: UUID) -> Draft { drafts[rowId] ?? Draft() }

    /// The clock the run counts on: frozen at the pause while paused.
    private func clock(_ now: Date) -> Date { pausedAt ?? now }

    /// How a reading compares with the latest one seen. A pause stops the countdowns, so while paused
    /// the clock may do what it likes.
    private enum ClockReading { case forward, jitter(TimeInterval), setBack }

    private func reading(_ now: Date) -> ClockReading {
        guard pausedAt == nil, let latestClock, now < latestClock else { return .forward }
        let back = latestClock.timeIntervalSince(now)
        return back > Self.clockSlack ? .setBack : .jitter(back)
    }

    /// The time the countdowns are read at: the run's clock, never earlier than the latest reading
    /// (jitter adds nothing), and nil once the clock was set back (the countdown is over).
    private func countdownClock(_ now: Date) -> Date? {
        switch reading(now) {
        case .forward: return clock(now)
        case .jitter: return latestClock
        case .setBack: return nil
        }
    }

    /// Seconds of rest left: never negative and never more than the rest's length (132q-4).
    public func restRemaining(at now: Date) -> TimeInterval {
        guard case .rest(let rest) = phase, let time = countdownClock(now) else { return 0 }
        return min(TimeInterval(max(0, rest.total)), max(0, rest.endsAt.timeIntervalSince(time)))
    }

    /// Seconds of the current hold side left: never negative and never more than the side's length.
    public func holdRemaining(at now: Date) -> TimeInterval {
        guard case .hold(let hold) = phase, let time = countdownClock(now) else { return 0 }
        return max(0, TimeInterval(hold.target) - max(0, time.timeIntervalSince(hold.startedAt)))
    }

    /// Notes a clock reading, before every action and tick. The phone's clock set back (132q-4): the run
    /// can't know how much real time passed, and a rest or a hold must never get longer, so the
    /// countdown is over: a rest returns to the exercise, a hold's side ends with the seconds known to
    /// be held. Jitter moves the countdowns back by itself, so it adds nothing either.
    private mutating func see(_ now: Date) -> [Event] {
        var events: [Event] = []
        switch reading(now) {
        case .forward:
            break
        case .jitter(let back):
            switch phase {
            case .rest(var rest):
                rest.endsAt = rest.endsAt.addingTimeInterval(-back)
                phase = .rest(rest)
            case .hold(var hold):
                hold.startedAt = hold.startedAt.addingTimeInterval(-back)
                phase = .hold(hold)
            case .exercise, .allDone:
                break
            }
        case .setBack:
            let known = latestClock ?? now
            switch phase {
            case .rest:
                phase = .exercise
                events.append(.restOver)
            case .hold(let hold):
                guard let row = currentRow else { break }
                let held = Int(min(Double(hold.target), max(0, known.timeIntervalSince(hold.startedAt))).rounded(.down))
                if row.perSide && hold.side == 1 {
                    phase = .hold(hold.secondSide(from: now, firstHeld: held))
                    events.append(.holdSideOver)
                } else {
                    completeHold(row: row, hold: hold, seconds: hold.setSeconds(lastSide: held), at: now, restFrom: now)
                    if let last = logged.last { events.append(.holdDone(last)) }
                }
            case .exercise, .allDone:
                break
            }
        }
        latestClock = now
        return events
    }

    /// When the rest-is-over notification should fire: the rest's end while it runs, nil otherwise
    /// (no rest, or paused). The app schedules, moves and cancels exactly one notification by this.
    public var restNotificationDate: Date? {
        guard pausedAt == nil, case .rest(let rest) = phase else { return nil }
        return rest.endsAt
    }

    // MARK: Steppers

    public mutating func setDraftWeight(_ weight: WorkoutWeight?, for rowId: UUID) {
        guard drafts[rowId] != nil else { return }
        drafts[rowId]?.weight = weight
    }

    public mutating func setDraftReps(_ reps: Int?, for rowId: UUID) {
        guard drafts[rowId] != nil else { return }
        drafts[rowId]?.reps = reps.map { min(max($0, WorkoutItem.repRange.lowerBound), WorkoutItem.repRange.upperBound) }
    }

    public mutating func setDraftSeconds(_ seconds: Int?, for rowId: UUID) {
        guard drafts[rowId] != nil else { return }
        drafts[rowId]?.seconds = seconds.map { min(max($0, 1), WorkoutItem.holdRange.upperBound) }
    }

    // MARK: Sets

    /// "Set done" on the exercise screen: logs the current row's next set with what is on the steppers
    /// (or the values given). False when there is no set to log.
    @discardableResult
    public mutating func logSet(reps: Int? = nil, seconds: Int? = nil, weight: WorkoutWeight?? = nil, at now: Date) -> Bool {
        _ = see(now)
        guard phase == .exercise, let row = currentRow, !isFinished(row) else { return false }
        let draft = self.draft(row.id)
        let before = snapshot
        let entry = WorkoutLoggedSet(rowId: row.id, exerciseId: row.item.exerciseId, name: row.name,
                                     setNumber: done(row.id) + 1,
                                     reps: row.isHold ? nil : (reps ?? draft.reps ?? row.item.reps),
                                     seconds: row.isHold ? (seconds ?? draft.seconds ?? row.item.holdSeconds) : nil,
                                     weight: weight ?? draft.weight, at: now)
        record(entry, before: before)
        // The set carries the real time of the tap (132q-3); the rest counts on the run's clock, which
        // stands still during a pause.
        advance(after: row, at: clock(now))
        return true
    }

    /// "Start hold": counts down the row's seconds (each side in turn where per side).
    @discardableResult
    public mutating func startHold(at now: Date) -> Bool {
        _ = see(now)
        guard phase == .exercise, let row = currentRow, row.isHold, !isFinished(row) else { return false }
        let target = max(1, draft(row.id).seconds ?? row.item.holdSeconds ?? 1)
        holdOrigin = snapshot
        phase = .hold(Hold(startedAt: clock(now), side: 1, target: target, weight: draft(row.id).weight))
        return true
    }

    /// "Set done" during a hold. On the first side of an each-side hold it goes to the second side
    /// (132q-5); otherwise it logs the seconds really held (the shorter side, for an each-side hold).
    /// True when a set was logged.
    @discardableResult
    public mutating func finishHold(at now: Date) -> Bool {
        _ = see(now)
        guard case .hold(let hold) = phase, let row = currentRow else { return false }
        let held = Int(min(Double(hold.target), max(0, clock(now).timeIntervalSince(hold.startedAt))).rounded(.down))
        if row.perSide && hold.side == 1 {
            phase = .hold(hold.secondSide(from: clock(now), firstHeld: held))
            return false
        }
        completeHold(row: row, hold: hold, seconds: hold.setSeconds(lastSide: held), at: now, restFrom: clock(now))
        return true
    }

    /// `time` is what the set carries (the tap, or the hold's end); `restFrom` is where the rest counts
    /// from on the run's clock.
    private mutating func completeHold(row: Row, hold: Hold, seconds: Int, at time: Date, restFrom: Date) {
        let before = holdOrigin ?? Snapshot(current: current, logged: logged, skipped: skipped, phase: .exercise, drafts: drafts)
        holdOrigin = nil
        let entry = WorkoutLoggedSet(rowId: row.id, exerciseId: row.item.exerciseId, name: row.name,
                                     setNumber: done(row.id) + 1, reps: nil, seconds: seconds,
                                     weight: hold.weight, at: time)
        record(entry, before: before)
        advance(after: row, at: restFrom)
    }

    private mutating func record(_ entry: WorkoutLoggedSet, before: Snapshot) {
        undoStack.append(before)
        logged.append(entry)
        // The next set of a per-set row starts from its own planned entry (135e); a nil entry keeps
        // the draft (what was just lifted), as a flat row always did.
        if let row = rows.first(where: { $0.id == entry.rowId }) {
            let next = done(row.id) + 1
            if next <= row.item.sets {
                if let planned = row.item.perSetWeights, next - 1 < planned.count, let w = planned[next - 1] {
                    drafts[row.id]?.weight = w
                }
                if let planned = row.item.perSetReps, next - 1 < planned.count {
                    drafts[row.id]?.reps = planned[next - 1]
                }
            }
        }
    }

    /// After a logged set: rest (unless it was the last set left, or the rest is 0), then the next set.
    private mutating func advance(after row: Row, at time: Date) {
        guard let next = nextPosition(from: current) else {
            phase = .allDone
            return
        }
        current = next
        let rest = max(0, row.item.restSeconds)
        phase = rest > 0 ? .rest(Rest(endsAt: time.addingTimeInterval(TimeInterval(rest)), total: rest)) : .exercise
    }

    /// The first row from `start` on (then from the top) with a set left that isn't skipped.
    private func nextPosition(from start: Int) -> Int? {
        guard !rows.isEmpty else { return nil }
        for offset in 0..<rows.count {
            let i = (max(0, start) + offset) % rows.count
            if !isFinished(rows[i]) && !skipped.contains(rows[i].id) { return i }
        }
        return nil
    }

    // MARK: Time

    /// Tells the run about a later clock reading it wasn't given. The app looks at the clock far more often
    /// than it stores the run, so without this a clock set back is only noticed when it lands before the
    /// last action (132q-4). It changes no countdown by itself; paused, nothing counts down.
    public mutating func noteClock(_ seen: Date) {
        guard pausedAt == nil, seen > (latestClock ?? .distantPast) else { return }
        latestClock = seen
    }

    /// Follows the clock: a hold that reached zero switches side or logs its set, a rest that reached its
    /// end goes back to the exercise. Catches up on everything that happened while the app was away.
    @discardableResult
    public mutating func tick(now: Date) -> [Event] {
        guard pausedAt == nil else {
            latestClock = now
            return []
        }
        var events = see(now)
        while true {
            switch phase {
            case .hold(var hold):
                let end = hold.startedAt.addingTimeInterval(TimeInterval(hold.target))
                guard now >= end, let row = currentRow else { return events }
                if row.perSide && hold.side == 1 {
                    phase = .hold(hold.secondSide(from: end, firstHeld: hold.target))
                    events.append(.holdSideOver)
                } else {
                    completeHold(row: row, hold: hold, seconds: hold.setSeconds(lastSide: hold.target), at: end, restFrom: end)
                    if let last = logged.last { events.append(.holdDone(last)) }
                }
            case .rest(let rest):
                guard now >= rest.endsAt else { return events }
                phase = .exercise
                events.append(.restOver)
            case .exercise, .allDone:
                return events
            }
        }
    }

    // MARK: Rest

    public mutating func skipRest(at now: Date) {
        _ = see(now)
        guard case .rest = phase else { return }
        phase = .exercise
    }

    /// Minus or plus 15 s. A rest taken down to nothing is over.
    public mutating func adjustRest(by seconds: Int, at now: Date) {
        _ = see(now)
        guard case .rest(var rest) = phase else { return }
        rest.endsAt = rest.endsAt.addingTimeInterval(TimeInterval(seconds))
        rest.total = max(0, rest.total + seconds)
        if rest.endsAt <= clock(now) { phase = .exercise } else { phase = .rest(rest) }
    }

    // MARK: Skip, jump, undo

    /// "Skip": the current row's other sets stay undone and the run moves on. They can be picked up from
    /// the list.
    public mutating func skipExercise(at now: Date) {
        _ = see(now)
        switch phase {
        case .exercise, .hold: break
        case .rest, .allDone: return
        }
        guard let row = currentRow else { return }
        holdOrigin = nil
        skipped.insert(row.id)
        if let next = nextPosition(from: current) {
            current = next
            phase = .exercise
        } else {
            phase = .allDone
        }
    }

    /// From the list: go to any row with a set left (a skipped one too, which is picked up again).
    @discardableResult
    public mutating func jump(to rowId: UUID, at now: Date) -> Bool {
        _ = see(now)
        guard let i = rows.firstIndex(where: { $0.id == rowId }), !isFinished(rows[i]) else { return false }
        holdOrigin = nil
        skipped.remove(rowId)
        current = i
        phase = .exercise
        return true
    }

    /// Takes back the last logged set: everything as it was just before it, except the workout's pause.
    @discardableResult
    public mutating func undo(at now: Date) -> WorkoutLoggedSet? {
        _ = see(now)
        guard let before = undoStack.popLast(), let removed = logged.last else { return nil }
        current = before.current
        logged = before.logged
        skipped = before.skipped
        phase = before.phase
        drafts = before.drafts
        holdOrigin = nil
        return removed
    }

    // MARK: Pause (the workout's)

    public mutating func pause(at now: Date) {
        guard pausedAt == nil else { return }
        _ = see(now)
        pausedAt = now
    }

    /// Resuming moves the rest's end and the hold's start by the pause's length on the clock: later
    /// after a pause, and earlier when the clock was set back during it, so what was left at the pause
    /// is exactly what is left after it (132q-4).
    public mutating func resume(at now: Date) {
        guard let pausedAt else { return }
        latestClock = now
        let shift = now.timeIntervalSince(pausedAt)
        switch phase {
        case .rest(var rest):
            rest.endsAt = rest.endsAt.addingTimeInterval(shift)
            phase = .rest(rest)
        case .hold(var hold):
            hold.startedAt = hold.startedAt.addingTimeInterval(shift)
            phase = .hold(hold)
        case .exercise, .allDone:
            break
        }
        self.pausedAt = nil
    }
}

// MARK: - Weight steps (132f)

public enum WorkoutWeightStep {
    /// 2.5 kg, or 5 lb when the unit is pounds.
    public static func size(_ unit: WeightUnit) -> Double { unit == .kg ? 2.5 : 5 }

    /// One step up; from no weight, one step.
    public static func up(_ weight: WorkoutWeight?, unit: WeightUnit) -> WorkoutWeight {
        let shown = weight.map { unit.fromKilograms($0.kg) } ?? 0
        let next = min(unit.fromKilograms(TypedValue.maxKilograms), shown + size(unit))
        return WorkoutWeight(kg: unit.toKilograms(next), unit: unit)
    }

    /// One step down; reaching 0 clears the weight (logged without one).
    public static func down(_ weight: WorkoutWeight?, unit: WeightUnit) -> WorkoutWeight? {
        guard let weight else { return nil }
        let next = unit.fromKilograms(weight.kg) - size(unit)
        guard next > 0.001 else { return nil }
        return WorkoutWeight(kg: unit.toKilograms(next), unit: unit)
    }
}

// MARK: - Start (132c)

/// Why a saved workout can't start this moment: the page says it in one line and Start stays disabled
/// until it clears by itself.
public enum WorkoutRunStartBlock: Equatable, Sendable {
    case workoutRunning
    case interruptedWorkoutWaiting
    case noDevice
    case strapNeedsKey
    case syncing
}

public enum WorkoutRunStart {
    public struct Context: Equatable, Sendable {
        /// Either recorder records (starting, active or saving) in this process.
        public var recording: Bool
        /// An "Interrupted workout" alert waits for an answer.
        public var recoveryWaiting: Bool
        /// The chosen device is connected and ready.
        public var deviceReady: Bool
        /// The strap is chosen and ready but has no key for its live heart rate.
        public var strapWithoutKey: Bool
        /// The device's sync (or the ring's workout hold) owns the link.
        public var syncing: Bool
        /// The shortcut's own gate (`workoutShortcutDeviceReady`): the last word.
        public var shortcutGateOpen: Bool

        public init(recording: Bool, recoveryWaiting: Bool, deviceReady: Bool, strapWithoutKey: Bool = false,
                    syncing: Bool, shortcutGateOpen: Bool) {
            self.recording = recording
            self.recoveryWaiting = recoveryWaiting
            self.deviceReady = deviceReady
            self.strapWithoutKey = strapWithoutKey
            self.syncing = syncing
            self.shortcutGateOpen = shortcutGateOpen
        }
    }

    /// nil = Start may start. The order is what a person needs to know first.
    public static func block(_ c: Context) -> WorkoutRunStartBlock? {
        if c.recording { return .workoutRunning }
        if c.recoveryWaiting { return .interruptedWorkoutWaiting }
        if !c.deviceReady { return .noDevice }
        if c.strapWithoutKey { return .strapNeedsKey }
        if c.syncing { return .syncing }
        // The shortcut's gate covers a recorder still saving the last workout: it counts as running.
        if !c.shortcutGateOpen { return .workoutRunning }
        return nil
    }
}

// MARK: - The rest notification (132i)

/// One local notification at the rest's end. After every change to the run the app compares the
/// notification date before and after (`WorkoutRun.restNotificationDate`): unchanged, nothing happens; a
/// rest that started schedules once; skip, pause, end, undo or a jump cancel; minus or plus 15 s and a
/// resume move it (cancel, then one new one). At most one is ever pending.
public enum RestNotificationPlan {
    public struct Change: Equatable, Sendable {
        public let cancel: Bool
        public let schedule: Date?
    }

    public static func change(from old: Date?, to new: Date?) -> Change {
        guard old != new else { return Change(cancel: false, schedule: nil) }
        return Change(cancel: old != nil, schedule: new)
    }
}
