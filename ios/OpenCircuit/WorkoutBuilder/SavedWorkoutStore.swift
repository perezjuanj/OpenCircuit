// The app's saved workouts (#504, decision 131l): the Kit's `SavedWorkoutFile` (one versioned JSON
// file in Application Support, atomic, off the main actor, readable after first unlock) behind a
// main-actor store the screens observe. No SwiftData model, no Apple Health read or write.
//
// Also the builder's two remembered choices (decision 131d): the gear and the minutes. Skipped areas
// are never remembered. Reset sync state keeps all of this (decision 131m): settings the person made.

import Foundation
import OpenCircuitKit

@MainActor
final class SavedWorkoutStore: ObservableObject {
    static let shared: SavedWorkoutStore = {
        #if DEBUG && targetEnvironment(simulator)
        if let demo = DemoWorkouts.fileIfRequested() { return SavedWorkoutStore(file: demo) }
        #endif
        return SavedWorkoutStore(file: SavedWorkoutFile(url: SavedWorkoutStore.standardURL))
    }()

    nonisolated static var standardURL: URL {
        let dir = (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                appropriateFor: nil, create: true))
            ?? FileManager.default.temporaryDirectory
        return dir.appendingPathComponent(SavedWorkouts.fileName)
    }

    @Published private(set) var workouts: [SavedWorkout] = []
    @Published private(set) var loaded = false
    /// One line for the list and the card: the file was kept aside, or is from a newer version.
    @Published private(set) var notice: String?

    private(set) var file: SavedWorkoutFile

    init(file: SavedWorkoutFile) {
        self.file = file
    }

    /// Points the store at another file (tests, demo screens).
    func use(_ file: SavedWorkoutFile) {
        self.file = file
        workouts = []
        loaded = false
        notice = nil
    }

    func load() async {
        let list = await file.load()
        let state = await file.state
        workouts = list
        notice = Self.notice(for: state)
        loaded = true
    }

    static func notice(for state: SavedWorkoutFile.State) -> String? {
        switch state {
        case .ok: return nil
        case .recoveredUnreadable: return WorkoutBuilderCopy.unreadableNotice
        case .newerVersion: return WorkoutBuilderCopy.newerNotice
        }
    }

    /// Saves (adds or replaces by id). Throws so the screen can say it failed.
    func save(_ workout: SavedWorkout) async throws {
        workouts = try await file.upsert(workout)
    }

    func delete(_ id: UUID) async throws {
        workouts = try await file.delete(id)
    }

    func duplicate(_ workout: SavedWorkout, now: Date = Date()) async throws -> SavedWorkout {
        var copy = workout
        copy.id = UUID()
        copy.items = copy.items.map { var i = $0; i.id = UUID(); return i }
        copy.createdAt = now
        copy.savedAt = now
        copy.name = SavedWorkouts.uniqueName("\(workout.name) \(WorkoutBuilderCopy.copySuffix)",
                                             taken: workouts.map(\.name))
        try await save(copy)
        return copy
    }

    func rename(_ workout: SavedWorkout, to name: String, now: Date = Date()) async throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var renamed = workout
        renamed.name = SavedWorkouts.uniqueName(trimmed, taken: workouts.filter { $0.id != workout.id }.map(\.name))
        renamed.savedAt = now
        try await save(renamed)
    }

    var history: RotationHistory { RotationHistory.from(workouts) }
    var lastWeights: [String: WorkoutWeight] { SavedWorkouts.lastWeights(workouts) }

    /// The saved workouts for "Export health data", read straight from the file (the export runs on
    /// the main actor and synchronously). An unreadable file exports nothing; it is never touched.
    nonisolated static func readForExport(url: URL = standardURL) -> [SavedWorkout] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        switch SavedWorkouts.decode(data) {
        case .workouts(let list), .newer(_, let list): return list
        case .unreadable: return []
        }
    }

    func message(for error: Error) -> String {
        switch error as? SavedWorkoutFile.SaveError {
        case .readOnlyNewerVersion: return WorkoutBuilderCopy.newerNotice
        case .full: return WorkoutBuilderCopy.fullNotice
        case nil: return WorkoutBuilderCopy.saveFailed
        }
    }
}

/// The builder's remembered gear and minutes (decision 131d). UserDefaults, like other settings.
enum WorkoutBuilderSettings {
    static let gearKey = "workoutBuilder.gear.v1"
    static let minutesKey = "workoutBuilder.minutes.v1"

    static func rememberedGear(_ defaults: UserDefaults = .standard) -> Set<Gear>? {
        guard let raw = defaults.array(forKey: gearKey) as? [String] else { return nil }
        return Set(raw.compactMap(Gear.init(rawValue:)))
    }

    static func rememberedMinutes(_ defaults: UserDefaults = .standard) -> Int? {
        guard defaults.object(forKey: minutesKey) != nil else { return nil }
        return WorkoutRequest.clampMinutes(defaults.integer(forKey: minutesKey))
    }

    static func remember(_ request: WorkoutRequest, _ defaults: UserDefaults = .standard) {
        if let gear = request.gear { defaults.set(gear.map(\.rawValue).sorted(), forKey: gearKey) }
        defaults.set(request.minutes, forKey: minutesKey)
    }

    static func startRequest(_ defaults: UserDefaults = .standard) -> WorkoutRequest {
        WorkoutRequest.start(rememberedMinutes: rememberedMinutes(defaults), rememberedGear: rememberedGear(defaults))
    }
}

/// The body-measurement setting (`units.body`, Profile) as a weight unit.
enum WorkoutWeightUnit {
    static let key = "units.body"

    static func unit(_ raw: String?) -> WeightUnit {
        switch raw {
        case "imperial": return .lb
        case "metric": return .kg
        default: return Locale.current.measurementSystem == .us ? .lb : .kg
        }
    }
}
