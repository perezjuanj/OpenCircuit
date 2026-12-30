// The set log on disk (#504, decision 132k): the Kit's `WorkoutSetLogFile` (one versioned JSON file in
// Application Support, atomic, readable after first unlock, written under a lock so two writers never
// lose data) behind a main-actor store the screens observe. Writes run in order, one after another, so a
// later write never lands before an earlier one. Nothing here reads or writes Apple Health. Reset sync
// state keeps the file (decision 132o): it is what the person logged.

import Foundation
import OpenCircuitKit

@MainActor
final class WorkoutSetLogStore: ObservableObject {
    static let shared: WorkoutSetLogStore = {
        #if DEBUG && targetEnvironment(simulator)
        if let demo = DemoWorkoutRun.logFileIfRequested() { return WorkoutSetLogStore(file: demo) }
        #endif
        return WorkoutSetLogStore(file: WorkoutSetLogFile(url: WorkoutSetLogStore.standardURL))
    }()

    nonisolated static var standardURL: URL {
        let dir = (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                appropriateFor: nil, create: true))
            ?? FileManager.default.temporaryDirectory
        return dir.appendingPathComponent(WorkoutSetLogs.fileName)
    }

    @Published private(set) var entries: [WorkoutSetLogEntry] = []
    @Published private(set) var loaded = false
    /// The last write failed (review S3): the run screen says so once. The next good write clears it,
    /// and since every write carries the whole entry, the sets that failed are written with it.
    @Published private(set) var writeFailed = false
    private(set) var file: WorkoutSetLogFile
    /// The last write, so the next one waits for it: writes land in the order they were asked for.
    private var lastWrite: Task<Void, Never>?

    init(file: WorkoutSetLogFile) {
        self.file = file
    }

    /// Points the store at another file (tests, demo screens).
    func use(_ file: WorkoutSetLogFile) {
        self.file = file
        entries = []
        loaded = false
        writeFailed = false
        lastWrite = nil
    }

    func load() async {
        await lastWrite?.value
        entries = await file.load()
        loaded = true
    }

    /// Runs `write` after every write asked for before it, then publishes the file's list.
    @discardableResult
    private func enqueue(_ write: @escaping @Sendable (WorkoutSetLogFile) async throws -> [WorkoutSetLogEntry]) -> Task<Void, Never> {
        let previous = lastWrite
        let file = file
        let task = Task { @MainActor [weak self] in
            await previous?.value
            do {
                let list = try await write(file)
                self?.entries = list
                self?.loaded = true
                if self?.writeFailed == true { self?.writeFailed = false }
            } catch {
                if self?.writeFailed == false { self?.writeFailed = true }
            }
        }
        lastWrite = task
        return task
    }

    @discardableResult
    func upsert(_ entry: WorkoutSetLogEntry) -> Task<Void, Never> {
        enqueue { try await $0.upsert(entry) }
    }

    @discardableResult
    func close(device: WorkoutRunDevice, start: Date, at: Date) -> Task<Void, Never> {
        enqueue { try await $0.close(device: device, start: start, at: at) }
    }

    @discardableResult
    func closeOrphans(keepOpen: [(WorkoutRunDevice, Date)]) -> Task<Void, Never> {
        let keep = keepOpen.map { KeepOpen(device: $0.0, start: $0.1) }
        return enqueue { try await $0.closeOrphans(keepOpen: keep.map { ($0.device, $0.start) }) }
    }

    @discardableResult
    func delete(device: WorkoutRunDevice, start: Date) -> Task<Void, Never> {
        enqueue { try await $0.delete(device: device, start: start) }
    }

    /// A workout deleted from the history (132o): its log goes too, on either device (the history can't
    /// always tell which one recorded it, and two workouts never start within a second on one phone).
    @discardableResult
    func deleteLogs(ofWorkoutStartingAt start: Date) -> Task<Void, Never> {
        delete(device: .ring, start: start)
        return delete(device: .strap, start: start)
    }

    /// Waits for every write asked for so far (tests, and the history's delete).
    func flush() async { await lastWrite?.value }

    private struct KeepOpen: Sendable {
        let device: WorkoutRunDevice
        let start: Date
    }

    // MARK: Reading

    /// The entry for a workout (132m): on `device`, starting within a second of `start`.
    func entry(device: WorkoutRunDevice, start: Date) -> WorkoutSetLogEntry? {
        entries.filter { $0.matches(device: device, start: start) }.max { $0.updatedAt < $1.updatedAt }
    }

    /// For the history, whose workouts don't always say which device recorded them: either device.
    func entry(start: Date, preferring device: WorkoutRunDevice) -> WorkoutSetLogEntry? {
        entry(device: device, start: start)
            ?? entry(device: device == .ring ? .strap : .ring, start: start)
    }

    /// The set log for "Export health data", read straight from the file (the export is synchronous).
    nonisolated static func readForExport(url: URL = standardURL) -> [WorkoutSetLogEntry] {
        WorkoutSetLogFile.readForExport(url: url)
    }
}
