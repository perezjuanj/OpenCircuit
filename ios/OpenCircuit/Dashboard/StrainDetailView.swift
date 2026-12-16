// The Strain detail (#391, decision 93c), opened from the Strain dial on Today's scores card. It
// absorbs the old "About Strain" sheet (its bullets, the zones it used and the default-age note move
// here verbatim) and adds the score itself, with its band and freshness, and a way to today's heart rate.
//
// It shows `TrendsData.todayStrain`, the reading the dial shows (invariant I3). Decision 115 adds today's
// suggested range (`TodayScores.target`, the same state the dial's line shows): today's strain against it,
// why it sits where it does, and its sources; or what the range is still waiting for.

import SwiftUI
import OpenCircuitKit

/// The former sheet's name. The detail replaces it, and its existing tests (`StrainTileTests`,
/// `ProfileDefaultsTests`, `ProfileScreenHostedTests`) keep pinning the moved copy and wiring unmodified.
typealias StrainInfoSheet = StrainDetailView

struct StrainDetailView: View {
    let reading: DailyStrain.Reading?
    /// True while Profile age has never been set, so the 220 − age maximum rests on the placeholder
    /// age. Same predicate as the Profile age row (`ProfileDefaultsStatus`).
    var ageIsDefault: Bool = ProfileDefaultsStatus.current().age
    /// Opens today's heart-rate chart. No row when nil.
    var onHeartRate: (() -> Void)?
    /// Today's suggested range state, from Today's scores model. No section when nil.
    var target: TargetStrain.State? = nil
    /// The Recovery tier Today shows now (nil: not scored), so the why-line never states another (115k).
    var recoveryTier: WellnessBalance.Tier? = nil

    @ScaledMetric(relativeTo: .largeTitle) private var ringSize: CGFloat = 150
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    static let defaultAgeNote = String(localized: "Your age isn't set in Profile, so this maximum uses a default age of 35. Set your age in Profile for zones that fit you.")

    static let bullets = [
        String(localized: "Strain is how hard your heart has worked today, on a 0 to 21 scale. It adds up the time your heart rate spends in the upper zones of your heart-rate reserve, and harder zones count more."),
        String(localized: "It starts again at midnight and only goes up through the day. The suggested range is for the whole day, so early on today's total usually sits below it."),
        String(localized: "Light is under 10, moderate 10 to 14, high 14 to 18, and all out 18 or more."),
        String(localized: "Your zones come from your resting heart rate (the same one the Resting HR tile shows) and an estimated maximum of 220 minus the age in your profile, or the maximum you set in Heart Rate Zones."),
        String(localized: "It's an estimate from your wearable's heart-rate readings, which come every minute or few minutes, not every beat. It needs at least 10 minutes of them to score."),
        String(localized: "Strain stays in the app. Apple Health has no type for it."),
    ]

    private var valueText: String? { StrainTileText.value(reading) }

    var body: some View {
        List {
            Section { hero }
                .listRowBackground(Color.clear)
            if let target { suggestedRange(target) }
            zones
            Section("About strain") {
                ForEach(Self.bullets, id: \.self) { Text($0).font(.subheadline) }
            }
            Section {
                if let onHeartRate {
                    Button(action: onHeartRate) { linkRow(String(localized: "Today's heart rate"), icon: .heart, tint: Theme.hr) }
                        .buttonStyle(.plain)
                        .accessibilityHint("Opens today's heart-rate chart")
                }
                NavigationLink {
                    HealthSourcesView(focus: .strain)
                } label: {
                    linkRow(String(localized: "Sources & methods"), icon: .info, tint: Theme.accent, chevron: false)
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Strain")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var hero: some View {
        VStack(spacing: 8) {
            ReadinessRing(progress: reading?.gaugeFraction, tint: Theme.energy, lineWidth: 15) {
                VStack(spacing: 0) {
                    Text(valueText ?? TodayScoresCopy.missing)
                        .font(.system(size: ringSize * 0.3, weight: .bold, design: .rounded))
                        .monospacedDigit().contentTransition(.numericText())
                        .foregroundStyle(valueText == nil ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.primary))
                        .minimumScaleFactor(0.5).lineLimit(1)
                    if valueText != nil {
                        Text("of 21").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .frame(width: ringSize, height: ringSize)
            if valueText != nil {
                if let band = StrainTileText.bandLine(reading) {
                    Text(band).font(.title3.weight(.semibold))
                }
                if let fresh = StrainTileText.freshness(reading) {
                    Text(fresh).font(.caption).foregroundStyle(.secondary)
                }
            } else {
                Text(StrainTileText.status(reading))
                    .font(.callout).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(StrainTileText.accessibilityLabel(reading))
    }

    /// Decision 115f: today's strain against the suggested range, the one-line why, and the sources.
    private func suggestedRange(_ target: TargetStrain.State) -> some View {
        Section {
            if case let .range(range) = target {
                VStack(alignment: .leading, spacing: 8) {
                    // Side by side, or one under the other at accessibility sizes so neither line breaks mid-word.
                    let stacked = dynamicTypeSize.isAccessibilitySize
                    let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                                         : AnyLayout(HStackLayout(alignment: .firstTextBaseline))
                    layout {
                        Text(TodayScoresCopy.keepingRangeTogether(StrainTargetCopy.rangeLine(range))).font(.headline)
                            .fixedSize(horizontal: false, vertical: true)
                        if !stacked { Spacer(minLength: 8) }
                        if let position = StrainTargetCopy.positionLine(range, reading: reading) {
                            Text(position).font(.subheadline).foregroundStyle(.secondary)
                                .multilineTextAlignment(stacked ? .leading : .trailing)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    StrainRangeBar(range: range, strain: reading?.strain)
                        .frame(height: 14)
                        .accessibilityHidden(true)
                    Text(StrainTargetCopy.why(range, recoveryTier: recoveryTier)).font(.subheadline)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 4)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(StrainTargetCopy.accessibility(range, reading: reading, recoveryTier: recoveryTier))
            } else {
                Text(StrainTargetCopy.waiting(target) ?? "").font(.subheadline)
                    .fixedSize(horizontal: false, vertical: true)
            }
            NavigationLink {
                HealthSourcesView(focus: .targetStrain)
            } label: {
                linkRow(StrainTargetCopy.sourcesLink, icon: .info, tint: Theme.accent, chevron: false)
            }
        } header: {
            Text("Suggested range")
        } footer: {
            Text(StrainTargetCopy.footer)
        }
    }

    /// The zones today's score was built on, and the default-age note whenever the maximum rests on it.
    @ViewBuilder
    private var zones: some View {
        let rhr = reading?.restingHR
        if rhr != nil || ageIsDefault {
            Section("Today's zones use") {
                if let reading, let rhr {
                    LabeledContent("Resting heart rate", value: String(localized: "\(String(rhr)) bpm"))
                    LabeledContent("Estimated maximum",
                                   value: String(localized: "\(String(reading.maxHR)) bpm") + (ageIsDefault ? String(localized: " (default age)") : ""))
                }
                if ageIsDefault { Text(Self.defaultAgeNote).font(.subheadline) }
            }
        }
    }

    /// A NavigationLink draws its own disclosure chevron; a plain button row gets a Keyline one.
    private func linkRow(_ title: String, icon: KeylineIcon, tint: Color, chevron: Bool = true) -> some View {
        HStack(spacing: 10) {
            KeylineGlyph(icon, size: 16).foregroundStyle(tint)
            Text(title).font(.body)
            Spacer()
            if chevron {
                KeylineGlyph(.chevronRight, size: 12, relativeTo: .caption).foregroundStyle(.tertiary)
            }
        }
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }
}

/// The 0…21 scale with the suggested range shaded and today's strain marked. Decorative: the section's
/// words carry the same facts for VoiceOver.
private struct StrainRangeBar: View {
    let range: TargetStrain.Range
    let strain: Double?

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            let x = { (v: Double) in CGFloat(min(max(v / DailyStrain.scaleMax, 0), 1)) * w }
            ZStack(alignment: .leading) {
                Capsule().fill(Color.secondary.opacity(0.18)).frame(height: h * 0.5)
                Capsule().fill(Theme.energy.opacity(0.45))
                    .frame(width: max(x(range.high) - x(range.low), h * 0.5), height: h * 0.5)
                    .offset(x: x(range.low))
                if let strain {
                    Circle().fill(Theme.energy)
                        .overlay(Circle().stroke(Color(.systemBackground), lineWidth: 2))
                        .frame(width: h, height: h)
                        .offset(x: min(max(x(strain) - h / 2, 0), w - h))
                }
            }
            .frame(height: h)
        }
    }
}

/// The suggested range's words on the Strain detail (decision 115), kept out of the view so a test pins them.
/// "Suggested" only; no injury-risk wording.
enum StrainTargetCopy {
    static let footer = String(localized: "A suggestion for today, built from your own days. It's an OpenCircuit estimate, not medical advice.")
    static let sourcesLink = String(localized: "How the range is worked out")

    /// "Suggested 10.5–13.0"
    static func rangeLine(_ r: TargetStrain.Range) -> String {
        String(localized: "Suggested \(TodayScoresCopy.targetRangeText(r))")
    }

    /// Today's strain so far against the range; nil while today has no strain.
    static func positionLine(_ r: TargetStrain.Range, reading: DailyStrain.Reading?) -> String? {
        guard let strain = reading?.strain else { return nil }
        let value = OnScreenFormat.string(format: "%.1f", strain)
        switch r.position(of: strain) {
        case .below:  return String(localized: "\(value) so far, below it")
        case .within: return String(localized: "\(value) so far, within it")
        case .above:  return String(localized: "\(value) so far, above it")
        }
    }

    /// The one-line why: the Recovery tier, and where that puts the range against the typical day.
    static func why(_ r: TargetStrain.Range) -> String {
        let typical = OnScreenFormat.string(format: "%.1f", r.typical)
        let days = String(r.days)
        switch r.tier {
        case .excellent:
            return String(localized: "Recovery is excellent, so the range runs from your typical day (\(typical), the median of \(days) recent days) to 2 above it.")
        case .good:
            return String(localized: "Recovery is good, so the range sits around your typical day (\(typical), the median of \(days) recent days).")
        case .needsImprovement:
            return String(localized: "Recovery needs improvement, so the range sits below your typical day (\(typical), the median of \(days) recent days).")
        }
    }

    /// The why-line against the Recovery tier Today shows now (decision 115k). The range keeps the tier it was
    /// set with (115i), so when Recovery has since been re-scored to another tier, or isn't scored right now,
    /// the line says what Recovery WAS when the range was set, never a tier Today no longer shows.
    static func why(_ r: TargetStrain.Range, recoveryTier: WellnessBalance.Tier?) -> String {
        guard recoveryTier != r.tier else { return why(r) }
        let typical = OnScreenFormat.string(format: "%.1f", r.typical)
        let days = String(r.days)
        switch r.tier {
        case .excellent:
            return String(localized: "Recovery was excellent when today's range was set, so it runs from your typical day (\(typical), the median of \(days) recent days) to 2 above it.")
        case .good:
            return String(localized: "Recovery was good when today's range was set, so it sits around your typical day (\(typical), the median of \(days) recent days).")
        case .needsImprovement:
            return String(localized: "Recovery needed improvement when today's range was set, so it sits below your typical day (\(typical), the median of \(days) recent days).")
        }
    }

    /// What a range that isn't there yet is waiting for; nil for a range.
    static func waiting(_ t: TargetStrain.State) -> String? {
        switch t {
        case .range: return nil
        case let .needsDays(have, need):
            return String(localized: "The suggested range needs \(String(need)) days with a strain score in the last 14. So far: \(String(have)).")
        case .waitingForRecovery:
            return String(localized: "Waiting for last night's recovery. The range follows this morning's Recovery, so it appears once last night has a sleep score.")
        case .waitingForYesterday:
            return String(localized: "Waiting for yesterday's final strain. The range is set once yesterday's readings have synced, and then it stays the same all day.")
        }
    }

    static func accessibility(_ r: TargetStrain.Range, reading: DailyStrain.Reading?) -> String {
        [TodayScoresCopy.strainTargetAccessibility(.range(r)), positionLine(r, reading: reading), why(r)]
            .compactMap { $0 }.joined(separator: ". ")
    }

    /// As above, with the why-line against the Recovery tier Today shows now.
    static func accessibility(_ r: TargetStrain.Range, reading: DailyStrain.Reading?,
                              recoveryTier: WellnessBalance.Tier?) -> String {
        [TodayScoresCopy.strainTargetAccessibility(.range(r)), positionLine(r, reading: reading),
         why(r, recoveryTier: recoveryTier)]
            .compactMap { $0 }.joined(separator: ". ")
    }
}
