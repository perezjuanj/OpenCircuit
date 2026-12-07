import Foundation

/// Raw ring sample coverage at staging time, independent of the estimated stages. Only holes
/// bracketed by records are reported; time outside the observed span has unknown coverage.
public struct SleepEpochCoverage: Equatable, Sendable {
    public let observedSpan: Range<Date>
    public let gaps: [Range<Date>]

    public init?(records: [BulkRecord], in window: Range<Date>) {
        self.init(recordDates: records.map { $0.date() }, in: window)
    }

    init?(recordDates: [Date], in window: Range<Date>) {
        let coverage = MeasuredCoverage(recordDates: recordDates)
        let observed = coverage.measuredPortions(of: window)
        guard let start = observed.first?.lowerBound, let end = observed.last?.upperBound else { return nil }
        let span = start ..< end
        // Match the staging cadence's nearest-epoch rule. A separation of 150 s plus less than
        // half an epoch is still one step. Only spans with records on both sides can be holes.
        let minimumGap = TimeInterval(BulkRecord.epochSeconds) / 2
        let gaps = zip(observed, observed.dropFirst()).compactMap { a, b -> Range<Date>? in
            guard b.lowerBound.timeIntervalSince(a.upperBound) >= minimumGap else { return nil }
            return a.upperBound ..< b.lowerBound
        }
        self.init(observedSpan: span, gaps: gaps)
    }

    init(observedSpan: Range<Date>, gaps: [Range<Date>]) {
        self.observedSpan = observedSpan
        self.gaps = gaps
    }
}
