//
//  HeatmapView.swift
//  Aidoku
//
//  Created by Skitty on 12/17/25.
//

import SwiftUI

struct HeatmapView: View, Equatable {
    let data: HeatmapData
    private let themeColor: Color

    @Environment(\.colorScheme) private var colorScheme

    private let weekCount: Int
    private let colorForValue: (Int) -> Color
    private let calendar = Calendar.current
    private let monthHeaders: [(index: Int, label: String)]

    private let cellSize: CGFloat = 16
    private let cellSpacing: CGFloat = 2
    private let headerHeight: CGFloat = 16
    private let headerSpacing: CGFloat = 4
    private let sidebarWidth: CGFloat = 32

    private static let emptyCellColor = Color(uiColor: .init(dynamicProvider: { traitCollection in
        if traitCollection.userInterfaceStyle == .dark {
            .tertiarySystemGroupedBackground
        } else {
            .systemGray6
        }
    }))

    static func == (lhs: HeatmapView, rhs: HeatmapView) -> Bool {
        lhs.data == rhs.data && lhs.themeColor == rhs.themeColor
    }

    init(data: HeatmapData, themeColor: Color? = nil) {
        self.data = data
        let resolvedThemeColor = themeColor ?? .accentColor
        self.themeColor = resolvedThemeColor
        self.weekCount = (data.values.count + 6) / 7 // round result up instead of truncating

        // do "quantile bucketing" to determine heatmap colors
        self.colorForValue = Self.makeColorMapper(
            values: data.values,
            themeColor: resolvedThemeColor,
            noColor: Self.emptyCellColor
        )

        var result: [(Int, String)] = []
        var lastMonth: Int?
        let shortMonths = calendar.shortMonthSymbols
        for i in 0..<weekCount {
            let offset = i * 7
            let firstDay = calendar.date(byAdding: .day, value: offset, to: data.startDate)!
            let month = calendar.component(.month, from: firstDay)
            if month != lastMonth {
                // if two month headers are right next to each other, remove the first one
                if !result.isEmpty && i == result[result.count - 1].0 + 1 {
                    result.removeLast()
                }
                let label = (month >= 1 && month <= shortMonths.count) ? shortMonths[month - 1] : ""
                result.append((i, label))
                lastMonth = month
            }
        }
        self.monthHeaders = result
    }

    var body: some View {
        ScrollViewReader { proxy in
            let height = 7 * (cellSize + cellSpacing) + headerHeight + headerSpacing * 2
            let gridWidth = CGFloat(weekCount) * (cellSize + cellSpacing) - (weekCount > 0 ? cellSpacing : 0)
            let gridHeight = 7 * (cellSize + cellSpacing) - cellSpacing
            ScrollView(.horizontal, showsIndicators: false) {
                let topPadding = headerHeight + headerSpacing
                let leadingPadding: CGFloat = sidebarWidth

                ZStack(alignment: .topLeading) {
                    // days of week labels
                    let daysOfWeek = calendar.shortStandaloneWeekdaySymbols
                    let startIndex = calendar.firstWeekday - 1
                    ForEach(daysOfWeek.indices, id: \.self) { index in
                        Text(daysOfWeek[(index + startIndex) % daysOfWeek.count])
                            .font(.system(.caption2, design: .rounded).weight(.medium))
                            .foregroundColor(.primary)
                            .offset(y: topPadding + CGFloat(index) * (cellSize + cellSpacing))
                            .frame(height: cellSize)
                    }

                    // month headers
                    ForEach(monthHeaders, id: \.index) { header in
                        Text(header.label)
                            .font(.system(.caption2, design: .rounded).weight(.medium))
                            .foregroundColor(.primary)
                            .fixedSize(horizontal: true, vertical: false)
                            .frame(height: headerHeight, alignment: .leading)
                            .offset(x: leadingPadding + CGFloat(header.index) * (cellSize + cellSpacing))
                    }

                    // heatmap cells rendered in a single Canvas pass
                    Canvas { context, _ in
                        _ = colorScheme // ensure redraw on light/dark transition
                        let stride = cellSize + cellSpacing
                        let borderShading = GraphicsContext.Shading.color(Color.gray.opacity(0.1))
                        let values = data.values
                        let count = values.count
                        for weekIndex in 0..<weekCount {
                            let x = CGFloat(weekIndex) * stride
                            let baseOffset = weekIndex * 7
                            for dayIndex in 0..<7 {
                                let offset = baseOffset + dayIndex
                                guard offset < count else { break }
                                let rect = CGRect(
                                    x: x,
                                    y: CGFloat(dayIndex) * stride,
                                    width: cellSize,
                                    height: cellSize
                                )
                                let path = Path(roundedRect: rect, cornerRadius: 3)
                                context.fill(path, with: .color(colorForValue(values[offset])))
                                context.stroke(path, with: borderShading, lineWidth: 0.5)
                            }
                        }
                    }
                    .frame(width: max(0, gridWidth), height: gridHeight)
                    .accessibilityChildren {
                        HStack(alignment: .top, spacing: cellSpacing) {
                            ForEach(0..<weekCount, id: \.self) { weekIndex in
                                VStack(spacing: cellSpacing) {
                                    ForEach(0..<7, id: \.self) { dayIndex in
                                        let offset = weekIndex * 7 + dayIndex
                                        if
                                            data.values.indices.contains(offset),
                                            let date = calendar.date(byAdding: .day, value: offset, to: data.startDate)
                                        {
                                            let value = data.values[offset]
                                            Color.clear
                                                .frame(width: cellSize, height: cellSize)
                                                .accessibilityElement(children: .ignore)
                                                .accessibilityLabel(Text("\(date): \(value)"))
                                        }
                                    }
                                }
                            }
                        }
                        .frame(width: max(0, gridWidth), height: gridHeight, alignment: .topLeading)
                    }
                    .padding(.top, topPadding)
                    .padding(.leading, leadingPadding)

                    // trailing scroll anchor for ScrollViewReader
                    if weekCount > 0 {
                        Color.clear
                            .frame(width: cellSize, height: gridHeight)
                            .offset(
                                x: leadingPadding + CGFloat(weekCount - 1) * (cellSize + cellSpacing),
                                y: topPadding
                            )
                            .id("lastWeek")
                    }
                }
                .frame(
                    width: leadingPadding + CGFloat(weekCount) * (cellSize + cellSpacing),
                    height: height
                )
            }
            .frame(height: height)
            .onAppear {
                proxy.scrollTo("lastWeek")
            }
            .onChange(of: data) { _ in
                proxy.scrollTo("lastWeek", anchor: .trailing)
            }
        }
        .centerScrollAnchorPlease()
        .scrollClipDisabledPlease()
    }

    // do "quantile bucketing" to determine heatmap colors
    private static func makeColorMapper(
        values: [Int],
        themeColor: Color,
        noColor: Color
    ) -> (Int) -> Color {
        let colors = [
            themeColor.opacity(0.3),
            themeColor.opacity(0.4),
            themeColor.opacity(0.55),
            themeColor.opacity(0.75),
            themeColor
        ]

        let nonZero = values.filter { $0 > 0 }.sorted()
        guard !nonZero.isEmpty else { return { _ in noColor } }

        func percentile(_ p: Double, in values: [Int]) -> Int {
            let index = Int((Double(values.count - 1) * p).rounded(.down))
            return values[max(0, min(index, values.count - 1))]
        }

        let cap = percentile(0.95, in: nonZero)
        let clipped = nonZero.map { min($0, cap) }

        let thresholds = [
            percentile(0.3, in: clipped),
            percentile(0.4, in: clipped),
            percentile(0.6, in: clipped),
            percentile(0.8, in: clipped),
            percentile(1, in: clipped)
        ]

        return { value in
            guard value > 0 else { return noColor }
            let clippedValue = min(value, cap)
            let bucket = thresholds.firstIndex { clippedValue <= $0 } ?? (colors.count - 1)
            return colors[bucket]
        }
    }
}

#Preview {
    HeatmapView(data: .demo(), themeColor: .green)
        .padding()
}
