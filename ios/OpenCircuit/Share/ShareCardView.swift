// The share card's picture (#464, decision 116c): a FIXED layout drawn at the layout's pixel size, so
// Dynamic Type affects the sheet's controls and never the image. Every font is a fixed size; no text carries
// a line limit or a scale factor, so a long translation wraps instead of truncating (`ShareCardLayoutTests`).

import SwiftUI
import OpenCircuitKit

enum ShareCardMetrics {
    static let margin: CGFloat = 84
    static let appNameSize: CGFloat = 40
    static let dateSize: CGFloat = 56
    static let footerSize: CGFloat = 32
    static let labelSize: CGFloat = 30
    static let statusSize: CGFloat = 34
    /// The stacked (Story) layout's text sits beside a 300 pt dial.
    static let stackedLabelSize: CGFloat = 36
    static let stackedStatusSize: CGFloat = 42
    static let columnWidth: CGFloat = 296
    static let ringSize: CGFloat = 256
    static let stackedRingSize: CGFloat = 300
}

/// A dial's reason line. Wraps to as many lines as it needs.
struct ShareCardStatusText: View {
    let text: String
    let size: CGFloat
    var alignment: TextAlignment = .center

    var body: some View {
        Text(text)
            .font(.system(size: size))
            .foregroundStyle(.secondary)
            .multilineTextAlignment(alignment)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// The card at its canvas size, on its own background.
struct ShareCardView: View {
    let content: ShareCardContent
    let layout: ShareCardLayout
    let colorScheme: ColorScheme

    var body: some View {
        ShareCardBody(content: content, layout: layout)
            .frame(width: layout.pixelSize.width, height: layout.pixelSize.height)
            .background(colorScheme == .dark ? Color(white: 0.07) : Color(white: 0.96))
            .environment(\.colorScheme, colorScheme)
    }
}

/// The card's content with its margins and no fixed height: its natural height is what the layout test
/// measures against the canvas.
struct ShareCardBody: View {
    let content: ShareCardContent
    let layout: ShareCardLayout

    var body: some View {
        VStack(spacing: 0) {
            header
            Spacer(minLength: 40)
            if layout.stacksDials {
                VStack(alignment: .leading, spacing: 72) {
                    ForEach(Array(content.dials.enumerated()), id: \.offset) { _, dial in
                        stackedRow(dial)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                HStack(alignment: .top, spacing: 12) {
                    ForEach(Array(content.dials.enumerated()), id: \.offset) { _, dial in
                        column(dial)
                    }
                }
            }
            Spacer(minLength: 40)
            Text(ShareCardContent.footer)
                .font(.system(size: ShareCardMetrics.footerSize))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, ShareCardMetrics.margin)
        .padding(.vertical, ShareCardMetrics.margin)
    }

    private var header: some View {
        VStack(spacing: 14) {
            Text(ShareCardContent.appName)
                .font(.system(size: ShareCardMetrics.appNameSize, weight: .semibold))
                .foregroundStyle(Theme.accent)
            Text(content.dateText)
                .font(.system(size: ShareCardMetrics.dateSize, weight: .bold))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
    }

    private func column(_ dial: ShareCardContent.Dial) -> some View {
        VStack(spacing: 0) {
            ring(dial, size: ShareCardMetrics.ringSize)
            Text(dial.label)
                .font(.system(size: ShareCardMetrics.labelSize, weight: .semibold))
                .tracking(1.4)
                .foregroundStyle(.secondary)
                .padding(.top, 28)
            ShareCardStatusText(text: dial.status, size: ShareCardMetrics.statusSize)
                .padding(.top, 8)
        }
        .frame(width: ShareCardMetrics.columnWidth)
    }

    private func stackedRow(_ dial: ShareCardContent.Dial) -> some View {
        HStack(spacing: 48) {
            ring(dial, size: ShareCardMetrics.stackedRingSize)
            VStack(alignment: .leading, spacing: 8) {
                Text(dial.label)
                    .font(.system(size: ShareCardMetrics.stackedLabelSize, weight: .semibold))
                    .tracking(1.6)
                    .foregroundStyle(.secondary)
                ShareCardStatusText(text: dial.status, size: ShareCardMetrics.stackedStatusSize, alignment: .leading)
            }
            Spacer(minLength: 0)
        }
    }

    private func ring(_ dial: ShareCardContent.Dial, size: CGFloat) -> some View {
        ReadinessRing(progress: dial.fill, tint: dial.tint, lowConfidence: dial.dashed, lineWidth: size * 0.1) {
            Text(dial.value ?? TodayScoresCopy.missing)
                .font(.system(size: size * 0.32, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(dial.value == nil ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.primary))
        }
        .frame(width: size, height: size)
    }
}
