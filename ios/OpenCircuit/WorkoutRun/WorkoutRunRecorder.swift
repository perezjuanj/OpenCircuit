// The small interface a run needs from a recorder (#504, decision 132a), and one adapter per recorder.
// The recorders don't change: `WorkoutSessionManager` (ring) and `StrapWorkoutRecorder` (strap) keep
// starting, pausing, ending, recovering and saving exactly as before, and the adapters only read them
// and call the same pause, resume and end their own screens call. A run is linked to a workout by the
// device and the workout's start date.

import Foundation
import OpenCircuitKit

@MainActor
protocol WorkoutRunRecording: AnyObject {
    var device: WorkoutRunDevice { get }
    /// The recording workout's start; nil while nothing records.
    var workoutStart: Date? { get }
    var isPaused: Bool { get }
    /// Running time so far, pauses left out.
    var activeSeconds: TimeInterval { get }
    /// The live reading, or nil once it is older than the recorder's own limit: never a held value.
    var heartRate: Int? { get }
    var zones: HeartRateZones? { get }
    /// After the end: whether Apple Health took the workout, when the recorder can tell.
    var savedToHealth: Bool? { get }
    func pause()
    func resume()
    func end() async
}

extension WorkoutRunRecording {
    var isRecording: Bool { workoutStart != nil }

    /// The zone of the shown reading; nil with no reading.
    var heartRateZone: HRZone? {
        guard let bpm = heartRate, let zones else { return nil }
        return zones.zone(bpm: bpm)
    }
}

enum WorkoutRunHeartRate {
    /// A reading the recorder calls stale is not shown (132e): "--", never the last value held.
    static func shown(bpm: Int?, isStale: Bool, linkDown: Bool = false) -> Int? {
        guard let bpm, !isStale, !linkDown else { return nil }
        return bpm
    }
}

/// The ring's recorder, read through its own published state.
@MainActor
final class RingRunRecorder: WorkoutRunRecording {
    let manager: WorkoutSessionManager
    init(_ manager: WorkoutSessionManager) { self.manager = manager }

    var device: WorkoutRunDevice { .ring }
    var workoutStart: Date? { manager.runWorkoutStart }
    var isPaused: Bool { manager.isPaused }
    var activeSeconds: TimeInterval { manager.elapsedSeconds }
    var heartRate: Int? { WorkoutRunHeartRate.shown(bpm: manager.currentHR, isStale: manager.currentHRIsStale) }
    var zones: HeartRateZones? { manager.activeZones }
    var savedToHealth: Bool? { manager.finishedWorkoutSavedToHealth }
    func pause() { manager.pause() }
    func resume() { manager.resume() }
    func end() async { await manager.stop() }
}

/// The strap's recorder.
@MainActor
final class StrapRunRecorder: WorkoutRunRecording {
    let recorder: StrapWorkoutRecorder
    init(_ recorder: StrapWorkoutRecorder) { self.recorder = recorder }

    var device: WorkoutRunDevice { .strap }
    var workoutStart: Date? { recorder.isRecording ? recorder.ledger?.start : nil }
    var isPaused: Bool { recorder.isPaused }
    var activeSeconds: TimeInterval { recorder.activeSeconds }
    var heartRate: Int? {
        WorkoutRunHeartRate.shown(bpm: recorder.currentHR, isStale: recorder.currentHRIsStale, linkDown: recorder.linkDown)
    }
    var zones: HeartRateZones? { recorder.isRecording ? recorder.activeZones : nil }
    var savedToHealth: Bool? {
        switch recorder.state {
        case .finished(_, let saved), .measuringRecovery(_, let saved): return recorder.workoutSavePending ? nil : saved
        default: return nil
        }
    }
    func pause() { recorder.pause() }
    func resume() { recorder.resume() }
    func end() async { await recorder.end() }
}
