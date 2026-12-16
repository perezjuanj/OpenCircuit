// What the share card says (#464, decision 116b): the date, the three dials from the SAME `TodayScores` and
// `TodayScoresCopy` the Today card uses, the app name and the footer. Nothing else: no heart rate, no times,
// no device or vendor name, no location. Pure, so a test pins every state against the card.
//
// A missing value is an empty dial and its reason, never a 0. The one place the card's line is left out is a
// scored Sleep: the card's line there is the time asleep, and the image carries no times.

import SwiftUI
import OpenCircuitKit

struct ShareCardContent: Equatable {
    struct Dial: Equatable {
        let label: String
        /// The centre text, or nil for an empty dial.
        let value: String?
        /// The tier, the band or the reason there is no value; empty when the dial has nothing to add.
        let status: String
        /// 0...1, or nil for the empty track.
        let fill: Double?
        let tint: Color
        /// Dashed track: the value rests on fewer inputs than usual.
        let dashed: Bool
    }

    let dateText: String
    let sleep: Dial
    let recovery: Dial
    let strain: Dial

    static let appName = "OpenCircuit"
    static let footer = String(localized: "Estimates, not medical advice")

    var dials: [Dial] { [sleep, recovery, strain] }

    /// Strain still loading or Recovery still checking its vitals: the card shows a placeholder, and the
    /// image waits for the real state rather than draw a dial with no reason.
    static func isReady(_ scores: TodayScores) -> Bool {
        scores.strain != .loading && scores.recovery != .pending
    }

    static func make(_ scores: TodayScores, date: Date, locale: Locale = .current) -> ShareCardContent {
        ShareCardContent(
            dateText: date.formatted(Date.FormatStyle(date: .complete, time: .omitted).locale(locale)),
            sleep: dial(label: TodayScoresCopy.sleepLabel, value: TodayScoresCopy.sleepValue(scores.sleep),
                        status: sleepStatus(scores.sleep), fill: scores.sleepFill,
                        tint: Theme.sleep, dashed: false),
            recovery: dial(label: TodayScoresCopy.recoveryLabel, value: TodayScoresCopy.recoveryValue(scores.recovery),
                           status: TodayScoresCopy.recoveryStatus(scores.recovery), fill: scores.recoveryFill,
                           tint: scores.recovery.result?.tier.ringColor ?? Theme.readiness,
                           dashed: scores.recovery.isLowConfidence),
            strain: dial(label: TodayScoresCopy.strainLabel, value: TodayScoresCopy.strainValue(scores.strain),
                         status: TodayScoresCopy.strainStatus(scores.strain), fill: scores.strainFill,
                         tint: Theme.energy, dashed: false))
    }

    /// The card's reason for a missing night or score; a scored night's line is its time asleep, left out.
    static func sleepStatus(_ sleep: TodayScores.Sleep) -> String {
        if case .scored = sleep { return "" }
        return TodayScoresCopy.sleepStatus(sleep)
    }

    private static func dial(label: String, value: String, status: String, fill: Double?,
                             tint: Color, dashed: Bool) -> Dial {
        let shown: String? = value == TodayScoresCopy.missing ? nil : value
        return Dial(label: label, value: shown,
                    status: status.trimmingCharacters(in: .whitespaces),
                    fill: shown == nil ? nil : fill.map { min(max($0, 0), 1) },
                    tint: tint, dashed: dashed)
    }
}
