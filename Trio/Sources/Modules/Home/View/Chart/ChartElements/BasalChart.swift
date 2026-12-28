import Charts
import CoreData
import Foundation
import SwiftUI

private struct TempBasalChartSignature: Equatable {
    let id: NSManagedObjectID
    let timestamp: Date?
    let duration: Int16
    let rate: Decimal?
    let isScheduled: Bool
}

private struct SuspensionSignature: Equatable {
    let id: NSManagedObjectID
    let timestamp: Date?
    let type: String?
}

struct BasalProfile: Hashable {
    let amount: Double
    var isOverwritten: Bool
    let startDate: Date
    let endDate: Date?
    init(amount: Double, isOverwritten: Bool, startDate: Date, endDate: Date? = nil) {
        self.amount = amount
        self.isOverwritten = isOverwritten
        self.startDate = startDate
        self.endDate = endDate
    }
}

struct PreparedTempBasal: Equatable {
    let start: Date
    let end: Date
    let rate: Double
    let isScheduled: Bool
}

extension MainChartCanvas {
    private var tempBasalSignatures: [TempBasalChartSignature] {
        state.tempBasals.map {
            TempBasalChartSignature(
                id: $0.objectID,
                timestamp: $0.timestamp,
                duration: $0.tempBasal?.duration ?? 0,
                rate: $0.tempBasal?.rate?.decimalValue,
                isScheduled: $0.tempBasal?.isScheduledBasal ?? false
            )
        }
    }

    private var suspensionSignatures: [SuspensionSignature] {
        state.suspendAndResumeEvents.map {
            SuspensionSignature(id: $0.objectID, timestamp: $0.timestamp, type: $0.type)
        }
    }

    var basalChart: some View {
        // Use the full series for the scale, even when the peak is outside the visible window.
        let bars = preparedTempBasals
        let profiles = basalProfiles
        let top = basalDomainMax
        return VStack {
            Chart {
                drawCurrentTimeMarker()
                drawTempBasals(bars, top: top)
                drawBasalProfile(profiles, top: top)
                drawSuspensions(profiles, top: top)
            }.onChange(of: tempBasalSignatures) {
                calculateBasals()
                calculateTempBasals()
            }
            .onChange(of: state.basalProfile) {
                calculateBasals()
                calculateTempBasals()
            }
            .onChange(of: suspensionSignatures) {
                calculateTempBasals()
            }
            .onChange(of: state.maxBasal) {
                calculateBasals()
            }
            .frame(width: canvasWidth, height: basalHeight)
            .chartXScale(domain: windowStart ... windowEnd)
            .chartXAxis { mainChartXAxis } // grid lines only; hour labels render once, on the bottom pane
            .chartYAxis(.hidden)
            .chartYScale(domain: 0 ... top)
        }
    }

    /// Upper bound of the basal chart's y-domain. The bars hang from the top of the plot
    /// (drawn at `basalDomainMax - rate`), so the tallest rate spans the full strip height —
    /// matching the old rendering, which achieved the same look by rotating and mirroring
    /// the plot content.
    @MainActor func recomputeBasalDomainMax() {
        let tempMax = preparedTempBasals.lazy.map(\.rate).max() ?? 0
        let profileMax = basalProfiles.lazy.map(\.amount).max() ?? 0
        basalDomainMax = max(tempMax, profileMax, 0.1)
    }
    private typealias BasalBar = PreparedTempBasal

    /// To be used instead of "now" for basal calculations so we can skip
    /// redundant updates happening within the same second.
    static func secondAnchoredNow() -> Date {
        Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
    }
}

// MARK: - Draw functions

extension MainChartCanvas {
    private func drawTempBasals(_ bars: [BasalBar], top: Double) -> some ChartContent {
        // only bars overlapping the render window; the rest clip invisibly but still cost layout
        let visible = bars.filter { $0.end >= windowStart && $0.start <= windowEnd }
        return ForEach(visible, id: \.start) { basal in
            RectangleMark(
                xStart: .value("start", basal.start),
                xEnd: .value("end", basal.end),
                yStart: .value("rate-start", top),
                yEnd: .value("rate-end", top - basal.rate)
            ).foregroundStyle(
                .linearGradient(
                    colors: [
                        Color.insulin.opacity(0.6),
                        Color.insulin.opacity(0.1)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            ).alignsMarkStylesWithPlotArea()
                .opacity(basal.isScheduled ? 0.5 : 1)

            LineMark(x: .value("Start Date", basal.start), y: .value("Amount", top - basal.rate))
                .lineStyle(.init(lineWidth: 1)).foregroundStyle(Color.insulin)
                .opacity(basal.isScheduled ? 0.5 : 1)

            LineMark(x: .value("End Date", basal.end), y: .value("Amount", top - basal.rate))
                .lineStyle(.init(lineWidth: 1)).foregroundStyle(Color.insulin)
                .opacity(basal.isScheduled ? 0.5 : 1)
        }
    }

    private func drawBasalProfile(_ profiles: [BasalProfile], top: Double) -> some ChartContent {
        /// dashed profile line
        let visible = profiles.filter { ($0.endDate ?? state.endMarker) >= windowStart && $0.startDate <= windowEnd }
        return ForEach(visible, id: \.self) { profile in
            LineMark(
                x: .value("Start Date", profile.startDate),
                y: .value("Amount", top - profile.amount),
                series: .value("profile", "profile")
            ).lineStyle(.init(lineWidth: 2, dash: [2, 4])).foregroundStyle(Color.insulin)
            LineMark(
                x: .value("End Date", profile.endDate ?? state.endMarker),
                y: .value("Amount", top - profile.amount),
                series: .value("profile", "profile")
            ).lineStyle(.init(lineWidth: 2.5, dash: [2, 4])).foregroundStyle(Color.insulin)
        }
    }

    /// Suspend→resume intervals resolved once, so the mark loop does no per-mark lookups.
    private func suspensionIntervals(_ profiles: [BasalProfile], top: Double) -> [(start: Date, end: Date, height: Double)] {
        let suspensions = state.suspendAndResumeEvents.sorted {
            ($0.timestamp ?? .distantPast) < ($1.timestamp ?? .distantPast)
        }
        let now = Date()
        var intervals = [(start: Date, end: Date, height: Double)]()

        for suspension in suspensions {
            guard suspension.type == EventType.pumpSuspend.rawValue, let suspensionStart = suspension.timestamp else {
                continue
            }
            let suspensionEnd = min(
                suspensions.first(where: {
                    $0.timestamp ?? now > suspensionStart && $0.type == EventType.pumpResume.rawValue
                })?.timestamp ?? now,
                now
            )
            let basalProfileDuringSuspension = profiles.last(where: { $0.startDate <= suspensionStart })
            // Clamp to the explicit y-domain: the fallback height of 1 U/hr can exceed
            // `basalDomainMax` when no profile data is available, and unlike the old
            // auto-scaled (flipped) plot, an explicit domain would clip the mark.
            let height = min(basalProfileDuringSuspension?.amount ?? 1, top)
            intervals.append((suspensionStart, suspensionEnd, height))
        }
        return intervals
    }

    private func drawSuspensions(_ profiles: [BasalProfile], top: Double) -> some ChartContent {
        let visible = suspensionIntervals(profiles, top: top).filter { $0.end >= windowStart && $0.start <= windowEnd }
        return ForEach(visible, id: \.start) { interval in
            RectangleMark(
                xStart: .value("start", interval.start),
                xEnd: .value("end", interval.end),
                yStart: .value("suspend-start", top),
                yEnd: .value("suspend-end", top - interval.height)
            )
            .foregroundStyle(Color.loopGray.opacity(colorScheme == .dark ? 0.3 : 0.8))
        }
    }
}

// MARK: - Calculation

extension MainChartCanvas {
    @MainActor func calculateTempBasals() {
        let now = Self.secondAnchoredNow()
        let pauses = suspensionIntervals(basalProfiles, top: basalDomainMax)

        // Snapshot the managed-object fields once; plain values from here on.
        let events = state.tempBasals.map {
            (
                timestamp: $0.timestamp,
                duration: $0.tempBasal?.duration ?? 0,
                rate: $0.tempBasal?.rate,
                isScheduled: $0.tempBasal?.isScheduledBasal ?? false
            )
        }

        // A scheduled-basal row marks a schedule change, not a delivery change: the pump logs one
        // whenever its schedule is reprogrammed, which Trio itself triggers on saving a basal
        // profile — even mid temp basal. Such a row must neither draw a bar nor clip the temp basal
        // that is actually delivering, so only real delivery events lay out bars. The sweep below
        // paints what no temp basal covered.
        let deliveryEvents = events.filter { !$0.isScheduled }

        var prepared = [PreparedTempBasal]()
        prepared.reserveCapacity(deliveryEvents.count)

        for (index, event) in deliveryEvents.enumerated() {
            let timestamp = event.timestamp ?? now
            let end = timestamp + event.duration.minutes

            // Start of the next later-starting temp basal, which supersedes this one.
            var next = index + 1
            while next < deliveryEvents.count {
                if let nextStart = deliveryEvents[next].timestamp, nextStart > timestamp { break }
                next += 1
            }
            let nextStart = next < deliveryEvents.count ? deliveryEvents[next].timestamp : nil

            // A temp basal ends at its own scheduled end, or earlier where a later one superseded
            // it. Stretching it to the next event would paint the temp rate over a span the pump
            // ran its schedule; that span is swept below instead.
            let barEnd = nextStart.map { min(end, $0) } ?? end

            let rate = Double(truncating: event.rate ?? 0)
            var cursor = timestamp
            for pause in pauses where pause.start < barEnd && pause.end > cursor {
                if pause.start > cursor {
                    prepared.append(PreparedTempBasal(start: cursor, end: pause.start, rate: rate, isScheduled: false))
                }
                let end = min(barEnd, pause.end)
                prepared.append(PreparedTempBasal(start: max(cursor, pause.start), end: end, rate: 0, isScheduled: false))
                cursor = end
            }
            prepared.append(PreparedTempBasal(start: cursor, end: barEnd, rate: rate, isScheduled: false))
        }

        // gaps no event covers ran the pump's schedule; inferred in memory, drawn dimmed
        var timeline = prepared.map {
            ScheduledBasalInference.TimelineEvent(start: $0.start, end: $0.end, kind: .tempBasal)
        }
        // A schedule change covers nothing, but it does tell us the pump was reporting: without it
        // an open-loop window holding only scheduled rows would have no anchor and sweep to nothing.
        timeline += events.filter(\.isScheduled).compactMap { event in
            event.timestamp.map { ScheduledBasalInference.TimelineEvent(start: $0, kind: .tempBasal) }
        }
        timeline += state.suspendAndResumeEvents.compactMap { event -> ScheduledBasalInference.TimelineEvent? in
            guard let timestamp = event.timestamp else { return nil }
            let isSuspend = event.type == PumpEventStored.EventType.pumpSuspend.rawValue
            return ScheduledBasalInference.TimelineEvent(start: timestamp, kind: isSuspend ? .suspend : .resume)
        }
        for segment in ScheduledBasalInference.segments(events: timeline, profile: state.basalProfile, now: now) {
            prepared.append(PreparedTempBasal(
                start: segment.start,
                end: segment.end,
                rate: Double(truncating: segment.rate as NSNumber),
                isScheduled: true
            ))
        }

        // One line series strokes the whole outline: out-of-order bars backtrack across it,
        // and a zero-length bar leaves a stray point it then connects diagonally.
        let updated = prepared
            .filter { $0.end > $0.start }
            .sorted { $0.start < $1.start }

        // Reassigning an identical value would invalidate the body and re-enter this method.
        guard updated != preparedTempBasals else { return }

        preparedTempBasals = updated
        recomputeBasalDomainMax()
    }

    @MainActor func findRegularBasalPoints(
        timeBegin: TimeInterval,
        timeEnd: TimeInterval
    ) -> [BasalProfile] {
        guard timeBegin < timeEnd else { return [] }

        let beginDate = Date(timeIntervalSince1970: timeBegin)
        let startOfDay = Calendar.current.startOfDay(for: beginDate)
        let profile = state.basalProfile
        var basalPoints: [BasalProfile] = []
        var lastEntryBeforeRange: (amount: Double, date: Date)?

        // Iterate over the next three days, multiplying the time intervals
        for dayOffset in 0 ..< 3 {
            let dayTimeOffset = TimeInterval(dayOffset * 24 * 60 * 60) // One Day in seconds
            for entry in profile {
                let basalTime = startOfDay.addingTimeInterval(entry.minutes.minutes.timeInterval + dayTimeOffset)
                let basalTimeInterval = basalTime.timeIntervalSince1970

                if basalTimeInterval < timeBegin {
                    // Track the last profile entry before the visible range
                    if lastEntryBeforeRange == nil || basalTime > lastEntryBeforeRange!.date {
                        lastEntryBeforeRange = (amount: Double(entry.rate), date: basalTime)
                    }
                } else if basalTimeInterval < timeEnd {
                    basalPoints.append(BasalProfile(
                        amount: Double(entry.rate),
                        isOverwritten: false,
                        startDate: basalTime
                    ))
                }
            }
        }

        // Include the active profile entry at timeBegin so the line starts at the chart's left edge
        if let lastBefore = lastEntryBeforeRange {
            basalPoints.append(BasalProfile(
                amount: lastBefore.amount,
                isOverwritten: false,
                startDate: beginDate
            ))
        }

        return basalPoints
    }

    @MainActor func calculateBasals() {
        let dayAgoTime = Self.secondAnchoredNow().addingTimeInterval(-1.days.timeInterval).timeIntervalSince1970
        var regularPoints = findRegularBasalPoints(
            timeBegin: dayAgoTime,
            timeEnd: state.endMarker.timeIntervalSince1970
        )
        regularPoints.sort { $0.startDate < $1.startDate }

        var basals: [BasalProfile] = []

        // No basal data? Then there's nothing to draw
        if regularPoints.isEmpty {
            // basals stays empty; do nothing
        }
        // Exactly one data point?
        else if regularPoints.count == 1 {
            let single = regularPoints[0]
            // Make one BasalProfile that stretches entire marker area
            basals.append(
                BasalProfile(
                    amount: single.amount,
                    isOverwritten: single.isOverwritten,
                    startDate: state.startMarker,
                    endDate: state.endMarker
                )
            )
        }
        // Multiple data points: chain them so each point ends where the next begins
        else {
            for i in 0 ..< (regularPoints.count - 1) {
                basals.append(
                    BasalProfile(
                        amount: regularPoints[i].amount,
                        isOverwritten: regularPoints[i].isOverwritten,
                        startDate: regularPoints[i].startDate,
                        endDate: regularPoints[i + 1].startDate
                    )
                )
            }
            // The last item goes from its start to endMarker
            if let lastItem = regularPoints.last {
                basals.append(
                    BasalProfile(
                        amount: lastItem.amount,
                        isOverwritten: lastItem.isOverwritten,
                        startDate: lastItem.startDate,
                        endDate: state.endMarker
                    )
                )
            }
        }

        guard basals != basalProfiles else { return }
        basalProfiles = basals
        recomputeBasalDomainMax()
    }
}
