// "How sleep need is worked out": every term behind the Sleep card's need line, with its value, which
// parts are published research and which are OpenCircuit's own estimates. Opened from the Sleep card.

import SwiftUI
import OpenCircuitKit

struct SleepNeedView: View {
    let result: SleepNeed.Result
    /// When `result` was worked out; a bedtime before this is already past.
    let computedAt: Date
    @Environment(\.dismiss) private var dismiss

    private var bedtime: Date? { SleepNeedText.upcomingBedtime(result, now: computedAt) }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    row(String(localized: "Sleep goal"), SleepNeedText.duration(result.goalMin),
                        String(localized: "Your goal for the day tonight's sleep ends on, weekday or weekend. Change it in Profile."))
                    row(String(localized: "Sleep debt"), result.hasEnoughNights ? SleepNeedText.debtValue(result) : String(localized: "none yet"),
                        result.hasEnoughNights
                            ? String(localized: "Worked out over your last \(String(result.nightsUsed)) recorded nights. A night with no recording is left out, not counted as no sleep.")
                            : String(localized: "Debt needs at least 3 recorded nights; you have \(String(result.knownNights)). Until then it adds nothing."))
                    row(String(localized: "Recent naps"), result.napMin > 0 ? "−\(SleepNeedText.duration(result.napMin))" : String(localized: "none"),
                        String(localized: "Naps since you last woke, in the past 18 hours, taken off tonight's need."))
                    row(String(localized: "Need tonight"), SleepNeedText.duration(result.needMin), needNote)
                } header: {
                    Text("Tonight")
                }

                Section {
                    row(String(localized: "Wake time"), result.nextWake.map(SleepNeedText.clock) ?? String(localized: "not set"),
                        result.nextWake == nil
                            ? String(localized: "No sleep schedule is set in OpenCircuit, so there is no bedtime to suggest. Turn on a sleep schedule in Profile to get one.")
                            : String(localized: "From the sleep schedule you set in OpenCircuit (Profile)."))
                    row(String(localized: "Time to fall asleep"), SleepNeedText.duration(result.latencyMin),
                        result.latencyIsDefault
                            ? String(localized: "Assumed until 3 nights record when you fell asleep.")
                            : String(localized: "The median of your recent nights, between 0 and 60 minutes."))
                    if result.nextWake != nil {
                        row(String(localized: "In bed by"), bedtime.map(SleepNeedText.clock) ?? String(localized: "now"),
                            bedtime == nil
                                ? String(localized: "Past the time to be in bed for your wake time. Sooner is better.")
                                : String(localized: "Wake time, minus need, minus time to fall asleep."))
                    }
                } header: {
                    Text("Bedtime")
                }

                Section {
                    Text("Each night's debt is 55% of what is left after your goal plus the debt carried in, minus the sleep you got (naps that day included). Debt under 10 minutes counts as none, and extra sleep never builds a credit. Need is held between 1 hour under and 2 hours over your goal.")
                        .font(.footnote)
                    Text("The 55% carry, the 14-night window, the 10-minute floor, the 18-hour window for recent naps, the limits on need and the 15-minute default for falling asleep are OpenCircuit estimates, not published figures. This is an estimate to plan around, not medical advice.")
                        .font(.footnote).foregroundStyle(.secondary)
                } header: {
                    Text("How it is worked out")
                }

                Section {
                    ForEach(HealthSources.source(.sleepNeed).citations, id: \.self) { citation in
                        Link(destination: citation.url) {
                            Label {
                                Text(citation.text).font(.footnote).multilineTextAlignment(.leading)
                            } icon: {
                                Image(systemName: "book.closed")
                            }
                        }
                        .accessibilityHint("Opens the source in Safari")
                    }
                } header: {
                    Text("Sources")
                } footer: {
                    Text("Research shows that restricted sleep accumulates and takes several nights to repay. The goal itself follows the published adult sleep-duration advice.")
                }
            }
            .navigationTitle("How sleep need is worked out")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
            }
        }
    }

    private var needNote: String {
        if result.needMin < result.unclampedNeedMin {
            return String(localized: "Goal plus debt less naps is \(SleepNeedText.duration(result.unclampedNeedMin)); held to 2 hours over your goal.")
        }
        if result.needMin > result.unclampedNeedMin {
            return String(localized: "Goal plus debt less naps is \(SleepNeedText.duration(max(result.unclampedNeedMin, 0))); held to 1 hour under your goal.")
        }
        return String(localized: "Goal, plus debt, less naps.")
    }

    private func row(_ title: String, _ value: String, _ note: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(.subheadline.weight(.semibold))
                Spacer()
                Text(value).font(.subheadline.weight(.semibold)).monospacedDigit()
            }
            Text(note).font(.caption).foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue("\(value). \(note)")
    }
}
