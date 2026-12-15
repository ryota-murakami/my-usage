import SwiftUI

extension SpendSeriesColor {
    /// SwiftUI colour resolved for one spend series.
    var color: Color {
        switch self {
        case .blue: return .blue
        case .teal: return .teal
        case .green: return .green
        case .purple: return .purple
        case .orange: return .orange
        case .pink: return .pink
        case .indigo: return .indigo
        case .yellow: return .yellow
        }
    }
}

/// Auto-scaled daily spend bar-and-line chart (棒線グラフ) rendered inside provider cards.
///
/// Used for Vercel Marketplace (which has no quota upper bound), Vercel Pro daily usage, and Vercel AI Gateway
/// colored spend history. Renders stacked vertical bars per day with a connecting trend line and interactive
/// hover/click/keyboard day readout matching ``DailyActivityView``.
struct SpendBarLineChartView: View {
    let chart: SpendChart
    var dimmed: Bool = false
    /// Incremented on every popover visit so stale hover selections always reset to the peak spend day.
    var visitID: Int = 0

    @State private var selectedDate: String?
    @State private var lastHoverLocation = NSEvent.mouseLocation
    @FocusState private var graphFocused: Bool
    @Environment(\.colorScheme) private var colorScheme

    private var days: [SpendDay] { chart.days }
    private var selection: SpendDay? { chart.selectedDay(for: selectedDate) }
    private var maxSpend: Double { days.map { Self.positiveTotal(of: $0) }.max() ?? 0 }
    private var ceiling: Double { SpendChart.niceCeiling(for: maxSpend) }

    /// Sum of positive spend slices for stacked-bar and trend-line height (refunds stay signed in the day readout).
    private static func positiveTotal(of day: SpendDay) -> Double {
        day.segments.reduce(0) { $0 + max(0, $1.amount) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            // Period subtitle on the left, cycle total in tabular digits on the right.
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(chart.periodLabel)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(chart.totalLabel)
                    .font(.system(size: 11.5, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(.primary)
            }
            if let empty = chart.emptyMessage {
                Text(empty)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 7).padding(.horizontal, 10)
                    .background(Color.popoverWell, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(Color.popoverWellRim(for: colorScheme), lineWidth: 1)
                    )
            } else {
                plot
                if !chart.legend.isEmpty {
                    legendRow
                }
                if let day = selection {
                    readout(for: day)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .onAppear {
            selectedDate = nil
            lastHoverLocation = NSEvent.mouseLocation
        }
        .onChange(of: visitID) {
            selectedDate = nil
            lastHoverLocation = NSEvent.mouseLocation
        }
        .onDisappear {
            selectedDate = nil
            lastHoverLocation = NSEvent.mouseLocation
        }
    }

    /// Resolves neutral system gray for the folded tail bucket (`Other`) so it never collides with primary series colors.
    private func displayColor(for segment: SpendSegment) -> Color {
        segment.isTail == true ? Color(nsColor: .systemGray) : segment.color.color
    }

    private func displayColor(for item: SpendLegendItem) -> Color {
        item.seriesID == "tail:__other__" ? Color(nsColor: .systemGray) : item.color.color
    }

    /// Bar + trend line plot with auto-scaled dollar Y-axis ticks and keyboard/hover day selection.
    private var plot: some View {
        let scale = ceiling
        let buckets = days
        let highlightedDate = selection?.date
        let dateLabels = DailyActivityView.dateLabelIndices(dayCount: buckets.count)
        let ticks: [Double] = [0, scale / 2, scale]
        let lineTint = chart.lineColor.color

        return GeometryReader { geometry in
            let left: CGFloat = 38
            let topInset: CGFloat = 4
            let plotHeight = max(1, geometry.size.height - 16 - topInset)
            let plotWidth = max(1, geometry.size.width - left)
            let column = plotWidth / CGFloat(max(buckets.count, 1))
            let barWidth = min(column, 18, max(2.5, column * 0.56))

            ZStack(alignment: .topLeading) {
                // Horizontal Y-axis gridlines and currency labels.
                ForEach(Array(ticks.enumerated()), id: \.offset) { index, tick in
                    let y = topInset + plotHeight * (1 - CGFloat(tick / scale))
                    Text(verbatim: SpendChart.axisLabel(tick, currency: chart.currency))
                        .font(.system(size: 9))
                        .monospacedDigit()
                        .lineLimit(1)
                        .fixedSize()
                        .foregroundStyle(.secondary)
                        .frame(width: left - 5, alignment: .trailing)
                        .position(x: (left - 5) / 2, y: y)
                    Path { path in
                        path.move(to: CGPoint(x: left, y: y))
                        path.addLine(to: CGPoint(x: geometry.size.width, y: y))
                    }
                    .stroke(
                        Color.primary.opacity(index == 0 ? 0.16 : 0.10),
                        style: StrokeStyle(lineWidth: 0.6, dash: index == 0 ? [] : [3, 2])
                    )
                }
                .accessibilityHidden(true)

                // Stacked vertical bars per day with rounded top corners.
                ForEach(Array(buckets.enumerated()), id: \.element.date) { index, day in
                    dayColumn(
                        day,
                        selected: day.date == highlightedDate,
                        height: plotHeight,
                        width: column,
                        barWidth: barWidth,
                        scale: scale,
                        showLabel: dateLabels.contains(index)
                    )
                    .offset(x: left + CGFloat(index) * column, y: topInset)
                }

                // Connecting trend line + points overlay (the line half of 棒線グラフ).
                if buckets.count > 1 {
                    Path { path in
                        for (index, day) in buckets.enumerated() {
                            let x = left + (CGFloat(index) + 0.5) * column
                            let ratio = min(1, max(0, Self.positiveTotal(of: day) / scale))
                            let y = topInset + plotHeight * (1 - CGFloat(ratio))
                            if index == 0 {
                                path.move(to: CGPoint(x: x, y: y))
                            } else {
                                path.addLine(to: CGPoint(x: x, y: y))
                            }
                        }
                    }
                    .stroke(
                        lineTint.opacity(dimmed ? 0.55 : 0.9),
                        style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round)
                    )
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }

                // Crisp point markers on non-zero and selected days.
                ForEach(Array(buckets.enumerated()), id: \.element.date) { index, day in
                    let isSelected = day.date == highlightedDate
                    let barValue = Self.positiveTotal(of: day)
                    if barValue > 0 || isSelected {
                        let x = left + (CGFloat(index) + 0.5) * column
                        let ratio = min(1, max(0, barValue / scale))
                        let y = topInset + plotHeight * (1 - CGFloat(ratio))
                        let size: CGFloat = isSelected ? 5.5 : 3.2
                        Circle()
                            .fill(lineTint)
                            .frame(width: size, height: size)
                            .overlay(
                                Circle()
                                    .strokeBorder(
                                        colorScheme == .dark ? Color.black.opacity(0.65) : Color.white.opacity(0.95),
                                        lineWidth: isSelected ? 1.2 : 0.7
                                    )
                            )
                            .position(x: x, y: y)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                // Plot-level hover prevents per-column `.ended` exits from undoing a visit reset.
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                let screenPoint = NSEvent.mouseLocation
                switch phase {
                case .active(let point):
                    // Preserve the peak-spend default if the popover opens under a stationary pointer.
                    guard screenPoint != lastHoverLocation else { return }
                    lastHoverLocation = screenPoint
                    guard point.x >= left, column > 0 else { return }
                    let index = Int(floor((point.x - left) / column))
                    if buckets.indices.contains(index) {
                        selectedDate = buckets[index].date
                    }
                case .ended:
                    lastHoverLocation = screenPoint
                }
            }
            .focusable().focused($graphFocused)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Daily spend chart, \(chart.totalLabel)")
            .accessibilityHint("Use the left and right arrow keys to inspect a day.")
            .onKeyPress(.home) { selectedDate = buckets.first?.date; return .handled }
            .onKeyPress(.end) { selectedDate = buckets.last?.date; return .handled }
            .onMoveCommand { direction in
                guard let current = buckets.firstIndex(where: { $0.date == selection?.date }) else { return }
                switch direction {
                case .left: selectedDate = buckets[max(0, current - 1)].date
                case .right: selectedDate = buckets[min(buckets.count - 1, current + 1)].date
                default: break
                }
            }
        }
        .frame(height: 88)
        .padding(.top, 4)
    }

    private func dayColumn(
        _ day: SpendDay,
        selected: Bool,
        height: CGFloat,
        width: CGFloat,
        barWidth: CGFloat,
        scale: Double,
        showLabel: Bool
    ) -> some View {
        let positiveSegments = day.segments.filter { $0.amount > 0 }
        let barTotal = positiveSegments.reduce(0) { $0 + $1.amount }
        let totalHeight = barTotal > 0 ? max(2, height * CGFloat(min(1, barTotal / scale))) : 0
        return VStack(spacing: 2) {
            ZStack(alignment: .bottom) {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(selected ? Color.accentColor.opacity(0.11) : .clear)
                if totalHeight > 0 {
                    VStack(spacing: 0) {
                        ForEach(Array(positiveSegments.reversed().enumerated()), id: \.offset) { _, segment in
                            let share = barTotal > 0 ? segment.amount / barTotal : 0
                            // Allocate strictly proportional heights so stacked slices never exceed `totalHeight`.
                            Rectangle()
                                .fill(displayColor(for: segment).opacity(selected ? 0.95 : 0.72))
                                .frame(height: totalHeight * CGFloat(share))
                        }
                    }
                    .frame(width: barWidth, height: totalHeight)
                    .clipShape(
                        UnevenRoundedRectangle(
                            topLeadingRadius: 2.5, bottomLeadingRadius: 0,
                            bottomTrailingRadius: 0, topTrailingRadius: 2.5,
                            style: .continuous
                        )
                    )
                    .opacity(dimmed ? 0.6 : 1)
                }
            }
            .frame(height: height)
            Text(verbatim: showLabel ? dayTick(day.date) : "")
                .font(.system(size: 9, weight: selected ? .bold : .regular))
                .monospacedDigit()
                .foregroundStyle(selected ? .primary : .secondary)
                .lineLimit(1).fixedSize().frame(height: 12)
        }
        .frame(width: width)
        .contentShape(Rectangle())
        .onTapGesture { selectedDate = day.date; graphFocused = true }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(dateName(day.date, includeYear: true)), \(SpendChart.formatMoney(day.total, currency: chart.currency))")
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { selectedDate = day.date }
    }

    private var legendRow: some View {
        // Flow items at natural width so multi-word Vercel Pro names fit without rigid half-width truncation.
        SpendLegendFlowLayout(horizontalSpacing: 12, verticalSpacing: 4) {
            ForEach(chart.legend) { item in
                let money = SpendChart.formatMoney(item.total, currency: chart.currency)
                HStack(spacing: 4) {
                    Circle()
                        .fill(displayColor(for: item))
                        .frame(width: 6.5, height: 6.5)
                    Text(item.label)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Text(money)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .fixedSize()
                }
                .font(.system(size: 10))
                .help("\(item.label) · \(money)")
                .accessibilityElement(children: .combine)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Orders a day's spend breakdown by absolute magnitude descending while keeping the folded tail bucket last.
    static func orderedReadoutSegments(for day: SpendDay) -> [SpendSegment] {
        day.segments.sorted { lhs, rhs in
            let lhsTail = lhs.isTail == true
            let rhsTail = rhs.isTail == true
            if lhsTail != rhsTail { return !lhsTail }
            if abs(lhs.amount) != abs(rhs.amount) { return abs(lhs.amount) > abs(rhs.amount) }
            return lhs.label < rhs.label
        }
    }

    private func readout(for day: SpendDay) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(dateName(day.date)) · \(SpendChart.formatMoney(day.total, currency: chart.currency))")
                .fontWeight(.semibold)
            let ordered = Self.orderedReadoutSegments(for: day)
            if !ordered.isEmpty {
                let parts = ordered.map {
                    "\($0.label) \(SpendChart.formatMoney($0.amount, currency: chart.currency))"
                }
                Text(parts.joined(separator: " · "))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.system(size: 10.5))
        .monospacedDigit()
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 6).padding(.horizontal, 9)
        .background(Color.popoverWell, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.popoverWellRim(for: colorScheme), lineWidth: 1)
        )
        .opacity(dimmed ? 0.6 : 1)
        .accessibilityElement(children: .combine)
    }

    private func calendarDate(_ raw: String) -> Date? {
        let values = raw.split(separator: "-").compactMap { Int($0) }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        guard values.count == 3 else { return nil }
        return calendar.date(from: DateComponents(year: values[0], month: values[1], day: values[2]))
    }

    private func dateName(_ raw: String, includeYear: Bool = false) -> String {
        guard let date = calendarDate(raw) else { return raw }
        let style = Date.FormatStyle(locale: Locale(identifier: "en_US"), timeZone: .gmt).month(.abbreviated).day()
        return date.formatted(includeYear ? style.year() : style)
    }

    private func dayTick(_ raw: String) -> String {
        guard let date = calendarDate(raw) else { return raw }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return "\(calendar.component(.day, from: date))"
    }
}

/// Natural-width horizontal wrapping layout for spend chart legend items.
private struct SpendLegendFlowLayout: Layout {
    var horizontalSpacing: CGFloat = 12
    var verticalSpacing: CGFloat = 4

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        let sizes = subviews.map { $0.sizeThatFits(ProposedViewSize(width: maxWidth.isFinite ? maxWidth : nil, height: nil)) }
        var rowWidth: CGFloat = 0
        var rowHeight: CGFloat = 0
        var totalWidth: CGFloat = 0
        var totalHeight: CGFloat = 0

        for size in sizes {
            let itemWidth = min(size.width, maxWidth)
            if rowWidth > 0, rowWidth + horizontalSpacing + itemWidth > maxWidth + 0.5 {
                totalWidth = max(totalWidth, rowWidth)
                totalHeight += rowHeight + verticalSpacing
                rowWidth = itemWidth
                rowHeight = size.height
            } else {
                rowWidth = rowWidth > 0 ? rowWidth + horizontalSpacing + itemWidth : itemWidth
                rowHeight = max(rowHeight, size.height)
            }
        }
        totalWidth = max(totalWidth, rowWidth)
        totalHeight += rowHeight
        let resolvedWidth = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? totalWidth
        return CGSize(width: resolvedWidth, height: totalHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let maxWidth = bounds.width
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(ProposedViewSize(width: maxWidth, height: nil))
            let itemWidth = min(size.width, maxWidth)
            if x > bounds.minX, x + itemWidth > bounds.maxX + 0.5 {
                x = bounds.minX
                y += rowHeight + verticalSpacing
                rowHeight = 0
            }
            subview.place(
                at: CGPoint(x: x, y: y),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: itemWidth, height: size.height)
            )
            x += itemWidth + horizontalSpacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}
