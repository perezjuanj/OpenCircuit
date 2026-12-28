// What a breathing session feels like, so it can be followed with the eyes closed: quick taps that
// speed up and grow while breathing in, slow taps that spread out and fade while breathing out, and
// one firm tap to say "hold". A pure function of the pattern, like the circle, so the two can't drift.

import Foundation
import UIKit

struct BreathingTap: Equatable {
    /// Seconds from the start: of the phase in `BreathingPhase.taps`, of the session in `nextTap(after:)`.
    var at: TimeInterval
    /// 0…1, for `UIImpactFeedbackGenerator.impactOccurred(intensity:)`.
    var intensity: Double
    var kind: BreathingPhaseKind
}

extension BreathingPhase {
    /// Seconds between two taps at the start and the end of a breath. Breathing out is slower than
    /// breathing in at every moment, so the two can't be confused.
    static let inhaleGaps = (first: 0.36, last: 0.14)
    static let exhaleGaps = (first: 0.50, last: 1.00)

    var taps: [BreathingTap] {
        switch kind {
        case .inhale: return taps(gaps: Self.inhaleGaps, intensity: (0.40, 0.90))
        case .exhale: return taps(gaps: Self.exhaleGaps, intensity: (0.70, 0.25))
        case .holdFull, .holdEmpty: return [BreathingTap(at: 0, intensity: 1, kind: kind)]
        }
    }

    private func taps(gaps: (first: Double, last: Double), intensity: (first: Double, last: Double)) -> [BreathingTap] {
        var out: [BreathingTap] = []
        var t = 0.0
        // The end is left clear, so the next phase's first tap stands on its own.
        while t <= duration - Self.inhaleGaps.last {
            let progress = t / duration
            out.append(BreathingTap(at: t, intensity: intensity.first + (intensity.last - intensity.first) * progress, kind: kind))
            t += gaps.first + (gaps.last - gaps.first) * progress
        }
        return out
    }
}

extension BreathingPattern {
    /// The first tap later than `elapsed` seconds into the session. Negative time gives the tap at 0.
    func nextTap(after elapsed: TimeInterval) -> BreathingTap {
        var cycleStart = max(0, (elapsed / cycleDuration).rounded(.down)) * cycleDuration
        while true {
            var phaseStart = cycleStart
            for phase in phases {
                for tap in phase.taps where phaseStart + tap.at > elapsed {
                    return BreathingTap(at: phaseStart + tap.at, intensity: tap.intensity, kind: tap.kind)
                }
                phaseStart += phase.duration
            }
            cycleStart += cycleDuration   // past this cycle's last tap: every cycle starts with one
        }
    }
}

/// Plays the taps. The generators follow the phone's own System Haptics setting.
@MainActor
final class BreathingHapticPlayer {
    private let inhale = UIImpactFeedbackGenerator(style: .light)
    private let exhale = UIImpactFeedbackGenerator(style: .soft)
    private let hold = UIImpactFeedbackGenerator(style: .medium)

    /// A tap later than this is dropped: after a stall or the background, silence beats a burst.
    nonisolated static let latest: TimeInterval = 0.1

    private func generator(_ kind: BreathingPhaseKind) -> UIImpactFeedbackGenerator {
        switch kind {
        case .inhale: return inhale
        case .exhale: return exhale
        case .holdFull, .holdEmpty: return hold
        }
    }

    /// Runs until the session's length is reached or the task is cancelled.
    func run(_ pattern: BreathingPattern, startedAt: Date, length: TimeInterval) async {
        var last = Date().timeIntervalSince(startedAt) - Self.latest
        while !Task.isCancelled {
            let tap = pattern.nextTap(after: last)
            guard tap.at < length else { return }
            let generator = generator(tap.kind)
            generator.prepare()
            let wait = tap.at - Date().timeIntervalSince(startedAt)
            if wait > 0 { try? await Task.sleep(for: .seconds(wait), tolerance: .zero) }
            guard !Task.isCancelled else { return }
            let now = Date().timeIntervalSince(startedAt)
            guard now - tap.at <= Self.latest else {
                last = now - Self.latest
                continue
            }
            last = tap.at
            if UIApplication.shared.applicationState == .active {
                generator.impactOccurred(intensity: tap.intensity)
            }
        }
    }
}
