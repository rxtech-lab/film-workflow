import Charts
import SwiftUI

/// One blue, stepped separately for light and dark. Every chart here has a
/// single series, so its title names it and no legend is needed.
struct ChartInk {
    let line: Color
    let grid: Color
    let surface: Color

    init(_ scheme: ColorScheme) {
        func rgb(_ hex: UInt32) -> Color { Color(red: Double(hex >> 16 & 0xFF) / 255, green: Double(hex >> 8 & 0xFF) / 255, blue: Double(hex & 0xFF) / 255) }
        line = rgb(scheme == .dark ? 0x338CED : 0x257DE0)
        grid = rgb(scheme == .dark ? 0x303030 : 0xE7E7E7)
        surface = rgb(scheme == .dark ? 0x191919 : 0xFFFFFF)
    }
}

struct ChartCard<Content: View>: View {
    let title: LocalizedStringKey
    var note: String?
    @ViewBuilder let content: Content
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline)
            content
            if let note { Text(note).font(.caption).foregroundStyle(.secondary) }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ChartInk(scheme).surface, in: RoundedRectangle(cornerRadius: 12))
        .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.08)) }
    }
}

/// A count over the hours since publication.
struct MetricHistoryChart: View {
    struct Reading: Identifiable, Hashable {
        let date: Date
        let hours: Double
        let value: Int
        var id: Date { date }
    }

    let readings: [Reading]
    /// "views" or "likes", for the tooltip.
    let unit: String
    @State private var hovered: Reading?
    @Environment(\.colorScheme) private var scheme

    static func readings(_ metrics: [PublicationMetrics], published: Date?, value: (PublicationMetrics) -> Int?) -> [Reading] {
        guard let start = published ?? metrics.first?.capturedAt else { return [] }
        return metrics.compactMap { metric in
            value(metric).map { Reading(date: metric.capturedAt, hours: max(0, metric.capturedAt.timeIntervalSince(start) / 3600), value: $0) }
        }
        .sorted { $0.date < $1.date }
    }

    static func nearest(_ readings: [Reading], to hours: Double) -> Reading? {
        readings.min { abs($0.hours - hours) < abs($1.hours - hours) }
    }

    static func elapsed(_ hours: Double) -> String {
        let minutes = Int((hours * 60).rounded())
        let units: Set<Duration.UnitsFormatStyle.Unit> = minutes >= 2880 ? [.days, .hours] : [.hours, .minutes]
        return Duration.seconds(minutes * 60).formatted(.units(allowed: units, width: .abbreviated, maximumUnitCount: 2))
    }

    var body: some View {
        if readings.isEmpty {
            Text("No readings yet. The first numbers usually appear within a few hours.")
                .foregroundStyle(.secondary).frame(maxWidth: .infinity, minHeight: 160)
        } else {
            chart
        }
    }

    private var chart: some View {
        let ink = ChartInk(scheme)
        return Chart {
            ForEach(readings) { reading in
                LineMark(x: .value("Hours", reading.hours), y: .value("Count", reading.value))
                    .foregroundStyle(ink.line).lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round)).interpolationMethod(.monotone)
            }
            // The end is where the eye goes; a dot on every reading would hide the line.
            if let last = readings.last, hovered == nil { marker(last, ink) }
            if let hovered {
                RuleMark(x: .value("Hours", hovered.hours)).foregroundStyle(.secondary.opacity(0.5)).lineStyle(StrokeStyle(lineWidth: 1))
                    .annotation(position: .top, spacing: 6, overflowResolution: .init(x: .fit(to: .chart), y: .fit(to: .chart))) { tooltip(hovered) }
                marker(hovered, ink)
            }
        }
        .chartYScale(domain: 0...max(4, Int(Double(readings.map(\.value).max() ?? 0) * 1.15)))
        .chartXAxisLabel(String(localized: "Hours since publication"), alignment: .center)
        .chartXAxis { AxisMarks { AxisGridLine().foregroundStyle(ink.grid); AxisValueLabel() } }
        .chartYAxis { AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) { AxisGridLine().foregroundStyle(ink.grid); AxisValueLabel(format: IntegerFormatStyle<Int>.number.notation(.compactName)) } }
        .chartOverlay { proxy in
            GeometryReader { geometry in
                Color.clear.contentShape(Rectangle()).onContinuousHover { phase in
                    switch phase {
                    case .active(let point):
                        guard let frame = proxy.plotFrame, let hours: Double = proxy.value(atX: point.x - geometry[frame].origin.x) else { return }
                        hovered = Self.nearest(readings, to: hours)
                    case .ended: hovered = nil
                    }
                }
            }
        }
        .frame(height: 220)
        .accessibilityLabel(Text("\(unit) over time"))
    }

    @ChartContentBuilder
    private func marker(_ reading: Reading, _ ink: ChartInk) -> some ChartContent {
        PointMark(x: .value("Hours", reading.hours), y: .value("Count", reading.value)).symbolSize(150).foregroundStyle(ink.surface)
        PointMark(x: .value("Hours", reading.hours), y: .value("Count", reading.value)).symbolSize(70).foregroundStyle(ink.line)
    }

    private func tooltip(_ reading: Reading) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(reading.value.formatted()) \(unit)").font(.callout.weight(.semibold))
            Text("\(Self.elapsed(reading.hours)) after publication").font(.caption).foregroundStyle(.secondary)
            Text(reading.date.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
        }
        .padding(8)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(.separator) }
    }
}

/// How much of the audience is still there at each moment.
struct RetentionChart: View {
    let points: [RetentionPoint]
    let duration: Double
    let outline: String?
    @State private var hovered: RetentionPoint?
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let ink = ChartInk(scheme)
        VStack(alignment: .leading, spacing: 8) {
            Chart {
                ForEach(points, id: \.ratio) { point in
                    LineMark(x: .value("Time", point.ratio * duration), y: .value("Watching", point.watching))
                        .foregroundStyle(ink.line).lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                }
                if let hovered {
                    RuleMark(x: .value("Time", hovered.ratio * duration)).foregroundStyle(.secondary.opacity(0.5)).lineStyle(StrokeStyle(lineWidth: 1))
                    PointMark(x: .value("Time", hovered.ratio * duration), y: .value("Watching", hovered.watching)).symbolSize(150).foregroundStyle(ink.surface)
                    PointMark(x: .value("Time", hovered.ratio * duration), y: .value("Watching", hovered.watching)).symbolSize(70).foregroundStyle(ink.line)
                }
            }
            .chartXScale(domain: 0...max(1, duration))
            .chartYScale(domain: 0...max(1, points.map(\.watching).max() ?? 1))
            .chartXAxisLabel(String(localized: "Time in the video"), alignment: .center)
            .chartXAxis { AxisMarks { mark in AxisGridLine().foregroundStyle(ink.grid); AxisValueLabel { Text(ReportContent.Suggestion.clock(mark.as(Double.self) ?? 0)) } } }
            .chartYAxis { AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) { AxisGridLine().foregroundStyle(ink.grid); AxisValueLabel(format: FloatingPointFormatStyle<Double>.Percent().precision(.fractionLength(0))) } }
            .chartOverlay { proxy in
                GeometryReader { geometry in
                    Color.clear.contentShape(Rectangle()).onContinuousHover { phase in
                        switch phase {
                        case .active(let location):
                            guard let frame = proxy.plotFrame, let time: Double = proxy.value(atX: location.x - geometry[frame].origin.x) else { return }
                            hovered = points.min { abs($0.ratio * duration - time) < abs($1.ratio * duration - time) }
                        case .ended: hovered = nil
                        }
                    }
                }
            }
            .frame(height: 200)
            Text(caption).font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
    }

    /// What was on screen, so a dip can be read without opening the film.
    private var caption: String {
        guard let hovered else { return String(localized: "Move over the line to see what was playing.") }
        let time = hovered.ratio * duration
        let share = hovered.watching.formatted(.percent.precision(.fractionLength(0)))
        let scene = outline.flatMap { VideoOutline.excerpt($0, around: time, window: 3) }
        return [String(localized: "\(share) watching at \(ReportContent.Suggestion.clock(time))"), scene].compactMap(\.self).joined(separator: " · ")
    }
}

/// Amounts per name, longest first.
struct RankedBarChart: View {
    struct Bar: Identifiable, Hashable { let id: String; let name: String; let value: Int }
    let bars: [Bar]
    var select: ((String) -> Void)?
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let ink = ChartInk(scheme)
        let top = max(1, bars.map(\.value).max() ?? 1)
        VStack(spacing: 10) {
            ForEach(bars) { bar in
                let row = HStack(spacing: 10) {
                    Text(bar.name).lineLimit(1).frame(width: 190, alignment: .leading)
                    GeometryReader { geometry in
                        UnevenRoundedRectangle(bottomTrailingRadius: 4, topTrailingRadius: 4).fill(ink.line)
                            .frame(width: max(2, geometry.size.width * CGFloat(bar.value) / CGFloat(top)))
                    }
                    .frame(height: 14)
                    Text(bar.value.formatted()).monospacedDigit().foregroundStyle(.secondary).frame(width: 70, alignment: .trailing)
                }
                .contentShape(Rectangle())
                .help("\(bar.name): \(bar.value.formatted())")
                .accessibilityElement(children: .combine)
                if let select { Button { select(bar.id) } label: { row }.buttonStyle(.plain) } else { row }
            }
        }
        .font(.callout)
    }
}

struct StatTile: View {
    let title: LocalizedStringKey
    let value: String
    var change: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.title2.weight(.semibold))
            if let change { Text(change).font(.caption).foregroundStyle(.secondary) }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .combine)
    }
}
