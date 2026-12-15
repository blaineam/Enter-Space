import SwiftUI
import Charts

struct DataUsageChartView: View {
    let dailySeries: [(date: Date, bytes: Int64)]
    let hourlySeries: [(date: Date, bytes: Int64)]
    let todayBytes: Int64
    let last30DaysBytes: Int64

    private var dailyMax: Double {
        Double(dailySeries.map(\.bytes).max() ?? 1)
    }

    private var hourlyMax: Double {
        Double(hourlySeries.map(\.bytes).max() ?? 1)
    }

    private var dailyTickValues: [Double] {
        niceTickValues(max: dailyMax, count: 4)
    }

    private var hourlyTickValues: [Double] {
        niceTickValues(max: hourlyMax, count: 4)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Chart {
                ForEach(dailySeries, id: \.date) { point in
                    LineMark(
                        x: .value("Position", normalizedDailyX(point.date)),
                        y: .value("Normalized", safeNormalize(Double(point.bytes), max: dailyMax)),
                        series: .value("Series", "30 Days")
                    )
                    .foregroundStyle(Color.accentColor.opacity(0.45))
                    .lineStyle(StrokeStyle(lineWidth: 1.5))
                    .interpolationMethod(.catmullRom)
                }

                ForEach(hourlySeries, id: \.date) { point in
                    LineMark(
                        x: .value("Position", normalizedHourlyX(point.date)),
                        y: .value("Normalized", safeNormalize(Double(point.bytes), max: hourlyMax)),
                        series: .value("Series", "Today")
                    )
                    .foregroundStyle(Color.accentColor)
                    .lineStyle(StrokeStyle(lineWidth: 2))
                    .interpolationMethod(.catmullRom)
                }
            }
            .chartXScale(domain: 0...1)
            .chartYScale(domain: 0...1.05)
            .chartXAxis(.hidden)
            .chartYAxis {
                AxisMarks(position: .leading, values: hourlyTickValues.map { safeNormalize($0, max: hourlyMax) }) { value in
                    AxisGridLine(stroke: StrokeStyle(lineWidth: 0.3))
                    AxisValueLabel(anchor: .trailing) {
                        if let norm = value.as(Double.self) {
                            Text(humanReadableBytes(Int64(norm * hourlyMax)))
                                .font(.caption2)
                                .foregroundColor(.accentColor)
                        }
                    }
                }

                AxisMarks(position: .trailing, values: dailyTickValues.map { safeNormalize($0, max: dailyMax) }) { value in
                    AxisValueLabel(anchor: .leading) {
                        if let norm = value.as(Double.self) {
                            Text(humanReadableBytes(Int64(norm * dailyMax)))
                                .font(.caption2)
                                .foregroundColor(.accentColor.opacity(0.45))
                        }
                    }
                }
            }
            .chartLegend(.hidden)
            .frame(height: 140)

            HStack {
                Label {
                    HStack(spacing: 2) {
                        Text("Today:")
                            .foregroundColor(.secondary)
                        Text(verbatim: localizedByteCount(todayBytes))
                    }
                } icon: {
                    RoundedRectangle(cornerRadius: 1)
                        .fill(Color.accentColor)
                        .frame(width: 12, height: 3)
                }
                .font(.caption)

                Spacer()

                Label {
                    HStack(spacing: 2) {
                        Text("Last 30 Days:")
                            .foregroundColor(.secondary)
                        Text(verbatim: localizedByteCount(last30DaysBytes))
                    }
                } icon: {
                    RoundedRectangle(cornerRadius: 1)
                        .fill(Color.accentColor.opacity(0.45))
                        .frame(width: 12, height: 3)
                }
                .font(.caption)
            }
        }
    }

    private func normalizedDailyX(_ date: Date) -> Double {
        guard dailySeries.count > 1,
              let first = dailySeries.first?.date,
              let last = dailySeries.last?.date else { return 0.5 }
        let range = last.timeIntervalSince(first)
        guard range > 0 else { return 0.5 }
        return date.timeIntervalSince(first) / range
    }

    private func normalizedHourlyX(_ date: Date) -> Double {
        guard hourlySeries.count > 1,
              let first = hourlySeries.first?.date,
              let last = hourlySeries.last?.date else { return 0.5 }
        let range = last.timeIntervalSince(first)
        guard range > 0 else { return 0.5 }
        return date.timeIntervalSince(first) / range
    }

    private func safeNormalize(_ value: Double, max: Double) -> Double {
        guard max > 0 else { return 0 }
        return value / max
    }

    private func niceTickValues(max: Double, count: Int) -> [Double] {
        guard max > 0 else { return [0] }
        let rough = max / Double(count)
        let magnitude = pow(10, floor(log10(rough)))
        let residual = rough / magnitude
        let nice: Double
        if residual <= 1.5 { nice = magnitude }
        else if residual <= 3.5 { nice = 2 * magnitude }
        else if residual <= 7.5 { nice = 5 * magnitude }
        else { nice = 10 * magnitude }

        var ticks: [Double] = []
        var v = 0.0
        while v <= max {
            ticks.append(v)
            v += nice
        }
        return ticks
    }

    /// Compact chart units from the string catalog so forced app locales
    /// (e.g. -AppleLanguages zh-Hans) don't leave English KB/MB on the axis.
    private func localizedUnit(_ key: String, fallback: String) -> String {
        NSLocalizedString(key, tableName: "Localizable", bundle: .main, value: fallback, comment: "")
    }

    private func localizedByteCount(_ bytes: Int64) -> String {
        humanReadableBytes(bytes)
    }

    private func humanReadableBytes(_ bytes: Int64) -> String {
        let b = localizedUnit("unit.B", fallback: "B")
        let kb = localizedUnit("unit.KB", fallback: "KB")
        let mb = localizedUnit("unit.MB", fallback: "MB")
        let gb = localizedUnit("unit.GB", fallback: "GB")
        let tb = localizedUnit("unit.TB", fallback: "TB")
        if bytes == 0 { return "0 \(b)" }
        if bytes < 1_000 { return "\(bytes) \(b)" }
        if bytes < 1_000_000 {
            return String(format: "%.0f \(kb)", Double(bytes) / 1_000)
        }
        if bytes < 1_000_000_000 {
            return String(format: "%.1f \(mb)", Double(bytes) / 1_000_000)
        }
        if bytes < 1_000_000_000_000 {
            return String(format: "%.1f \(gb)", Double(bytes) / 1_000_000_000)
        }
        return String(format: "%.1f \(tb)", Double(bytes) / 1_000_000_000_000)
    }
}
