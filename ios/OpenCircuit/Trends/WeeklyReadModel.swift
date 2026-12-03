// "Your week" (#427, decision 106): the loader that turns the store and this app's own workouts into
// the Kit's `WeeklyRead.Input`, the on-device model glue, the cache, and the Today gate.
//
// Local-first: the read and the plan are written by Apple's ON-DEVICE model through
// `SleepRecapModel.write` (`SystemLanguageModel.default`, never Private Cloud Compute), from facts
// worked out in Swift, and shown only after `WeeklyRead.vetRead` / `vetPlan` pass. Nothing here
// prints or logs a prompt, a reply or a model error (`WeeklyReadSourceTests` greps for it).
//
// READ AUTHORIZATION: nothing new. Workouts come from our own source, and their heart rate is read
// through the existing `WorkoutLoadReader`, both already covered by the app's read types.

import Foundation
import SwiftData
import HealthKit
import OpenCircuitKit

// MARK: - Loader

enum WeeklyReadLoader {

    /// Days loaded: the previous week starts at most 20 days before today (on the last weekday).
    static let lookbackDays = 22

    /// Build the Kit input from a trends load, the stored nights' bedtimes and the workouts.
    /// With a device switch on record (decision 29), only the days of the device that held the end
    /// of the compared week count, so a ring week is never compared with strap days.
    static func input(trends: TrendsData, bedtimes: [Date: Int], workouts: [WeeklyRead.Workout],
                      loads: [TrainingLoad.DatedLoad], goals: GoalHistory.Goals, now: Date,
                      calendar: Calendar = .current) -> WeeklyRead.Input {
        let rhrByDay = Dictionary(trends.restingHR.map { (calendar.startOfDay(for: $0.day), $0.bpm) },
                                  uniquingKeysWith: { a, _ in a })
        let reference = WeeklyRead.weeks(now: now, calendar: calendar)
            .flatMap { calendar.date(byAdding: .day, value: -1, to: $0.this.end) }
        let nightDevice = reference.map(trends.nightOwner), dayDevice = reference.map(trends.dayOwner)
        var days: [Date: WeeklyRead.Day] = [:]
        func day(_ d: Date) -> WeeklyRead.Day { days[d] ?? WeeklyRead.Day(date: d) }
        for p in trends.points {
            let d = calendar.startOfDay(for: p.date)
            var x = day(d)
            if trends.nightOwner(d) == nightDevice {
                x.asleepMin = p.sleepMinutes.flatMap { $0 > 0 ? $0 : nil }
                x.sleepScore = p.sleepScore.flatMap { $0 > 0 ? $0 : nil }
                x.stress = p.stressScore.flatMap { $0 > 0 ? $0 : nil }
                x.hrv = p.sleepHRVAvg.flatMap { $0 > 0 ? $0 : nil }
                x.bedtimeMinutes = x.asleepMin == nil ? nil : bedtimes[d]
            }
            if trends.dayOwner(d) == dayDevice {
                x.steps = p.steps.flatMap { $0 > 0 ? $0 : nil }
                x.exerciseMin = x.steps == nil ? nil : p.exerciseMin
            }
            days[d] = x
        }
        for (d, bpm) in rhrByDay where trends.dayOwner(d) == dayDevice && bpm > 0 {
            var x = day(d)
            x.restingHR = bpm
            days[d] = x
        }
        return WeeklyRead.Input(days: Array(days.values), workouts: workouts, loads: loads, goals: goals,
                                now: now, calendar: calendar)
    }

    /// Each stored night's in-bed start as minutes after local midnight, keyed by the night's day.
    @MainActor
    static func bedtimes(_ context: ModelContext, calendar: Calendar = .current) -> [Date: Int] {
        var out: [Date: Int] = [:]
        for s in (try? context.fetch(LocalStore.recentSleepSummariesDescriptor(limit: lookbackDays))) ?? []
        where s.asleepMin > 0 && s.inBedStart > .distantPast {
            let c = calendar.dateComponents([.hour, .minute], from: s.inBedStart)
            out[calendar.startOfDay(for: s.night)] = (c.hour ?? 0) * 60 + (c.minute ?? 0)
        }
        return out
    }

    /// The whole load for the card. nil = no week to read (the empty state).
    @MainActor
    static func load(container: ModelContainer, tempUnitRaw: String, now: Date = Date()) async -> WeeklyRead.Summary? {
        let trends = await TrendsData.loadAsync(container: container, tempUnitRaw: tempUnitRaw, lookbackDays: lookbackDays)
        let bedtimes = bedtimes(container.mainContext)
        let zones = await HeartRateZoneDefaults.currentZones()
        let loads = await WorkoutLoadReader().recentLoads(now: now, zones: zones)
        let workouts = await WeeklyWorkoutReader().workouts(since: now.addingTimeInterval(-Double(lookbackDays) * 86_400), now: now)
        let input = input(trends: trends, bedtimes: bedtimes, workouts: workouts, loads: loads,
                          goals: GoalHistory.Goals.fromDefaults(), now: now)
        return WeeklyRead.summarize(input)
    }
}

/// This app's own workouts' windows, for the count and the minutes. Their load comes from
/// `WorkoutLoadReader`, so the two can never score a workout differently.
@MainActor
struct WeeklyWorkoutReader {
    private let store = HKHealthStore()

    func workouts(since: Date, now: Date) async -> [WeeklyRead.Workout] {
        guard HKHealthStore.isHealthDataAvailable() else { return [] }
        let predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
            HKQuery.predicateForObjects(from: .default()),
            HKQuery.predicateForSamples(withStart: since, end: now, options: []),
        ])
        let found: [HKWorkout] = await withCheckedContinuation { cont in
            let query = HKSampleQuery(sampleType: HKWorkoutType.workoutType(), predicate: predicate,
                                      limit: HKObjectQueryNoLimit, sortDescriptors: nil) { _, samples, _ in
                cont.resume(returning: (samples as? [HKWorkout]) ?? [])
            }
            store.execute(query)
        }
        return found.map { WeeklyRead.Workout(start: $0.startDate, end: $0.endDate) }
    }
}

// MARK: - Today gate (106e)

enum WeeklyReadToday {
    /// Today's sections with the weekly card dropped on every day but the locale's first weekday.
    /// Hiding it in Edit Today already removed it from `shown`.
    static func sections(_ shown: [DashboardSection], now: Date = Date(),
                         calendar: Calendar = .current) -> [DashboardSection] {
        #if DEBUG && targetEnvironment(simulator)
        if DemoData.weeklyReadOnTodayAnyDay { return shown }
        #endif
        return WeeklyRead.isFirstWeekday(now, calendar: calendar) ? shown : shown.filter { $0 != .weeklyRead }
    }
}

// MARK: - Cache

/// One accepted model text and the prompt it answered.
struct WeeklyReadText: Equatable {
    let prompt: String
    let text: String
}

/// The last accepted read and plan, each with its prompt. A new week (or any new number) is a new
/// prompt, so the cache holds at most one week. UserDefaults, on this device only.
enum WeeklyReadCache {
    static let key = "weeklyRead.cache.v1"

    enum Part: String { case read, plan }

    static func load(_ part: Part, _ defaults: UserDefaults = .standard) -> WeeklyReadText? {
        guard let d = defaults.dictionary(forKey: key) as? [String: String],
              let prompt = d[part.rawValue + ".prompt"], let text = d[part.rawValue + ".text"] else { return nil }
        return WeeklyReadText(prompt: prompt, text: text)
    }

    static func save(_ value: WeeklyReadText, _ part: Part, _ defaults: UserDefaults = .standard) {
        var d = (defaults.dictionary(forKey: key) as? [String: String]) ?? [:]
        d[part.rawValue + ".prompt"] = value.prompt
        d[part.rawValue + ".text"] = value.text
        defaults.set(d, forKey: key)
    }

    /// The text to show for `prompt`: the cached one only while it answers exactly this prompt and
    /// the model is still available; otherwise nil, and the card shows its template.
    static func shown(_ cached: WeeklyReadText?, prompt: String?, modelAvailable: Bool) -> String? {
        guard modelAvailable, let cached, let prompt, cached.prompt == prompt else { return nil }
        return cached.text
    }
}

// MARK: - Model glue

enum WeeklyReadModel {

    typealias Writer = (String, String, Int, @escaping @Sendable (String) -> String?) async -> String?

    /// The texts to write for `summary`, skipping a part whose cached text already answers its
    /// prompt. nil `summary` (fewer than 4 days of every metric in either week, 106a): no model call.
    static func texts(for summary: WeeklyRead.Summary?, cachedRead: WeeklyReadText?, cachedPlan: WeeklyReadText?,
                      write: Writer = SleepRecapModel.writeLine) async -> (read: WeeklyReadText?, plan: WeeklyReadText?) {
        guard let summary else { return (nil, nil) }
        let readFacts = WeeklyRead.readFacts(summary), planFacts = WeeklyRead.planFacts(summary)
        let planKey = planPrompt(planFacts)
        var read: WeeklyReadText?, plan: WeeklyReadText?
        if cachedRead?.prompt != readFacts.prompt, let text = await writeRead(readFacts, write: write) {
            read = WeeklyReadText(prompt: readFacts.prompt, text: text)
        }
        guard !Task.isCancelled else { return (read, nil) }
        if cachedPlan?.prompt != planKey, let text = await writePlan(planFacts, write: write) {
            plan = WeeklyReadText(prompt: planKey, text: text)
        }
        return (read, plan)
    }

    /// The plan's cache key: every line's prompt, in order.
    static func planPrompt(_ facts: [SleepRecap.Facts]) -> String {
        facts.map(\.prompt).joined(separator: "\n---\n")
    }

    /// A vetted read, or nil (unavailable, refused, or both attempts failed the vet).
    static func writeRead(_ facts: SleepRecap.Facts,
                          write: Writer = SleepRecapModel.writeLine)
        async -> String? {
        await write(facts.prompt, WeeklyRead.readInstructions, 160) {
            if case .success(let t) = WeeklyRead.vetRead($0, facts: facts) { return t }
            return nil
        }
    }

    /// The vetted plan, one line per rule, or nil when any line fails: a plan is all model text or
    /// all template, never a mix under one byline.
    static func writePlan(_ facts: [SleepRecap.Facts],
                          write: Writer = SleepRecapModel.writeLine)
        async -> String? {
        var lines: [String] = []
        for f in facts {
            guard !Task.isCancelled else { return nil }
            let line = await write(f.prompt, WeeklyRead.planInstructions, 100) {
                if case .success(let t) = WeeklyRead.vetPlan($0, facts: f) { return t }
                return nil
            }
            guard let line else { return nil }
            lines.append(line)
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }
}

extension SleepRecapModel {
    /// `write(prompt:instructions:maxTokens:accept:)` as a plain function value, so tests can swap it.
    static func writeLine(_ prompt: String, _ instructions: String, _ maxTokens: Int,
                      _ accept: @escaping @Sendable (String) -> String?) async -> String? {
        await write(prompt: prompt, instructions: instructions, maxTokens: maxTokens, accept: accept)
    }
}
