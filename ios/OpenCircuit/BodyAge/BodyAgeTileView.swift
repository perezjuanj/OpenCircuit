// The Body age tile in Your Numbers (#426, decision 105e): the value, the years against the real age, and
// an "estimate" tag. It is in the grid only while `BodyAgeSummary.tileAvailable` (the gates passed, or a
// stored value exists to show, marked when today's estimate is gated or stale).

import SwiftUI
import OpenCircuitKit

/// What the tile draws, worked out from the summary so a test can pin it without a view.
struct BodyAgeTileModel: Equatable {
    let valueText: String?
    let deltaText: String?
    /// The reason today's number is not new, nil when it is.
    let gateText: String?
    let accessibilityLabel: String

    init(_ summary: BodyAgeSummary) {
        let shown = summary.shown.map { Int($0.rounded()) }
        let years = summary.yearsDelta
        let gate: BodyAge.Gate? = {
            if case .gated(let g) = summary.state { return g }
            return nil
        }()
        valueText = shown.map(String.init)
        deltaText = years.map(BodyAgeCopy.delta)
        gateText = gate.map(BodyAgeCopy.tileGate)
        accessibilityLabel = BodyAgeCopy.accessibility(shown: shown, years: years, gate: gate)
    }
}

struct BodyAgeTileView: View {
    let summary: BodyAgeSummary

    @ScaledMetric(relativeTo: .title) private var valueSize: CGFloat = 30

    private var model: BodyAgeTileModel { BodyAgeTileModel(summary) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                KeylineGlyph(.activity, size: 14, relativeTo: .caption)
                    .foregroundStyle(Theme.accent)
                Text(BodyAgeCopy.title.uppercased())
                    .font(.caption2.weight(.semibold)).tracking(0.6)
                    .foregroundStyle(.secondary)
                    .lineLimit(1).minimumScaleFactor(0.8)
                Spacer(minLength: 2)
                Text(BodyAgeCopy.estimateTag)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            Text(model.valueText ?? "—")
                .font(.system(size: valueSize, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(model.valueText == nil ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.primary))
                .lineLimit(1).minimumScaleFactor(0.6)
            if let delta = model.deltaText {
                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    if let years = summary.yearsDelta, years != 0 {
                        KeylineGlyph(years < 0 ? .arrowDownRight : .arrowUpRight, size: 11, relativeTo: .caption2)
                            .foregroundStyle(.secondary)
                    }
                    Text(delta)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if let gate = model.gateText {
                Text(gate)
                    .font(.caption2)
                    .foregroundStyle(Color.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .ocCardSurface(padding: 12)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(model.accessibilityLabel)
        .accessibilityHint(Text("Opens body age and what moves it"))
        .accessibilityAddTraits(.isButton)
    }
}
