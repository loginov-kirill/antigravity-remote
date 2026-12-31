import SwiftUI
import Charts
import UIKit

struct iOSAnalyticsView: View {
    @ObservedObject var client = iOSBridgeClient.shared
    var onOpenChat: ((String) -> Void)? = nil

    private enum DailyMetric: String, CaseIterable, Identifiable {
        case messages = "Messages"
        case chats = "New Chats"
        case steps = "Steps"
        case tokens = "Tokens"
        var id: String { rawValue }
    }

    private enum SenderFilter: String, CaseIterable, Identifiable {
        case both = "Both"
        case you = "You"
        case agent = "Agent"
        var id: String { rawValue }
    }

    private struct StackedDayPoint: Identifiable {
        let id: String
        let date: String
        let sender: String // "You" | "Agent"
        let count: Int
    }

    private struct StackedWeekdayPoint: Identifiable {
        let id: String
        let label: String
        let sender: String
        let count: Int
    }

    private struct StackedHourPoint: Identifiable {
        let id: String
        let hour: Int
        let sender: String
        let count: Int
    }

    private struct IndexedProject: Identifiable {
        let index: Int
        let project: AnalyticsProjectStat
        var id: String { "\(index):\(project.id)" }
    }

    private struct RankedTopChat: Identifiable {
        let rank: Int
        let chat: AnalyticsTopChat
        var id: String { "\(rank):\(chat.id)" }
    }

    @AppStorage("analyticsSelectedMetricV1") private var selectedMetric: DailyMetric = .messages
    @AppStorage("analyticsSenderFilterV1") private var senderFilter: SenderFilter = .both
    @State private var selectedDayKey: String? = nil

    private let rangeOptions: [(days: Int, label: String)] = [
        (7, "7D"),
        (14, "14D"),
        (30, "30D"),
        (90, "90D")
    ]

    // Palette matching AGYTheme
    private let bg = Color(red: 0.055, green: 0.059, blue: 0.071)
    private let surface = Color(red: 0.094, green: 0.102, blue: 0.122)
    private let surfaceElevated = Color(red: 0.122, green: 0.133, blue: 0.157)
    private let border = Color.white.opacity(0.08)
    private let divider = Color.white.opacity(0.06)
    private let textPrimary = Color(red: 0.90, green: 0.91, blue: 0.94)
    private let textSecondary = Color(red: 0.56, green: 0.58, blue: 0.63)
    private let textMuted = Color(red: 0.42, green: 0.44, blue: 0.49)
    private let accent = Color(red: 0.28, green: 0.68, blue: 1.0)     // You (User messages)
    private let purple = Color(red: 0.68, green: 0.46, blue: 1.0)     // Agent (Assistant replies)
    private let green = Color(red: 0.24, green: 0.84, blue: 0.54)     // Tool steps / positive delta
    private let amber = Color(red: 0.98, green: 0.65, blue: 0.20)     // Tokens / streaks / warnings
    private let pink = Color(red: 0.95, green: 0.36, blue: 0.62)
    private let teal = Color(red: 0.20, green: 0.82, blue: 0.84)

    private var projectPalette: [Color] {
        [accent, purple, green, amber, pink, teal, Color(red: 0.95, green: 0.34, blue: 0.34), Color(red: 0.56, green: 0.78, blue: 0.28)]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            rangeSelectorHeader

            if let data = client.analytics {
                if client.analyticsShowingCachedFallback || (data.storage?.isDegraded == true) {
                    statusBanner(
                        text: data.storage?.warning ?? "Showing cached analytics snapshot (reconnecting to MacBook...)"
                    )
                }

                todayPulseCard(data.today)
                dailyActivityChartCard(data)
                senderBalanceCard(data)
                projectsBreakdownCard(data)
                weekdayRhythmCard(data)
                peakHoursCard(data)
                highlightsGrid(data)
                if !data.topChats.isEmpty {
                    topChatsCard(data.topChats)
                }
                allTimeAndStorageFooter(data)
            } else if client.isLoadingAnalytics {
                loadingStateCard
            } else {
                emptyOrErrorCard
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .padding(.bottom, 104)
        .task {
            await client.refreshAnalyticsIfStale(maxAge: 30.0)
        }
    }

    // MARK: - Range Selector Header

    private var rangeSelectorHeader: some View {
        HStack(spacing: 8) {
            HStack(spacing: 4) {
                ForEach(rangeOptions, id: \.days) { option in
                    let isSelected = client.analyticsRangeDays == option.days
                    Button {
                        guard client.analyticsRangeDays != option.days else { return }
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        selectedDayKey = nil
                        Task {
                            await client.fetchAnalytics(days: option.days)
                        }
                    } label: {
                        Text(option.label)
                            .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                            .foregroundStyle(isSelected ? textPrimary : textSecondary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(isSelected ? surfaceElevated : Color.clear)
                            .clipShape(RoundedRectangle(cornerRadius: 7))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(3)
            .background(surface)
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(border, lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 10))

            Spacer()

            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                Task {
                    await client.fetchAnalytics(days: client.analyticsRangeDays, forceRefresh: true)
                }
            } label: {
                HStack(spacing: 5) {
                    if client.isLoadingAnalytics {
                        ProgressView()
                            .scaleEffect(0.7)
                            .tint(accent)
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(textSecondary)
                    }
                }
                .frame(width: 32, height: 32)
                .background(surface)
                .overlay(RoundedRectangle(cornerRadius: 9).stroke(border, lineWidth: 1))
                .clipShape(RoundedRectangle(cornerRadius: 9))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Refresh Analytics")
        }
    }

    private func statusBanner(text: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(amber)
            Text(text)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(textSecondary)
                .lineLimit(2)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 8)
        .background(amber.opacity(0.10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(amber.opacity(0.28), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    // MARK: - Today's Pulse Hero Card (Explicit You vs Agent Split)

    private func todayPulseCard(_ today: AnalyticsTodaySummary) -> some View {
        let todayProjects = today.projects.prefix(5).enumerated().map { IndexedProject(index: $0.offset, project: $0.element) }
        let totalMsgs = today.userMessages + today.assistantMessages
        let userPct = totalMsgs > 0 ? Int((Double(today.userMessages) / Double(totalMsgs) * 100).rounded()) : 0
        let agentPct = totalMsgs > 0 ? max(0, 100 - userPct) : 0

        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(totalMsgs > 0 ? green : textMuted)
                        .frame(width: 7, height: 7)
                    Text("Today's Pulse")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(textPrimary)
                }
                Spacer()
                Text(formatShortDate(today.date))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(textSecondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(surfaceElevated)
                    .clipShape(Capsule())
            }

            // 2x2 Clear Breakdown: Your Messages | Agent Replies | New Chats | Tool Steps
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 9), GridItem(.flexible(), spacing: 9)], spacing: 9) {
                todayMetricTile(
                    title: "Your Messages",
                    value: formatCompactInt(today.userMessages),
                    subtitle: "Prompts sent today",
                    delta: today.deltaUserMessagesVsYesterday,
                    tint: accent,
                    dotColor: accent
                )

                todayMetricTile(
                    title: "Agent Replies",
                    value: formatCompactInt(today.assistantMessages),
                    subtitle: "Visible responses",
                    delta: today.deltaAssistantMessagesVsYesterday,
                    tint: purple,
                    dotColor: purple
                )

                todayMetricTile(
                    title: "New Chats",
                    value: "\(today.newChats)",
                    subtitle: "\(today.activeChats) active today",
                    delta: today.deltaChatsVsYesterday,
                    tint: teal,
                    dotColor: nil
                )

                todayMetricTile(
                    title: "Tool Steps",
                    value: formatCompactInt(today.toolSteps),
                    subtitle: formatCompactTokens(today.inputTokens + today.outputTokens + today.cacheReadTokens),
                    delta: nil,
                    tint: green,
                    dotColor: nil
                )
            }

            // Today You vs Agent Split Bar
            if totalMsgs > 0 {
                VStack(spacing: 5) {
                    GeometryReader { geo in
                        let ratio = CGFloat(today.userMessages) / CGFloat(max(1, totalMsgs))
                        HStack(spacing: 2) {
                            if today.userMessages > 0 {
                                RoundedRectangle(cornerRadius: 3)
                                    .fill(accent)
                                    .frame(width: max(6, geo.size.width * ratio))
                            }
                            if today.assistantMessages > 0 {
                                RoundedRectangle(cornerRadius: 3)
                                    .fill(purple)
                            }
                        }
                    }
                    .frame(height: 6)

                    HStack {
                        HStack(spacing: 5) {
                            Circle().fill(accent).frame(width: 6, height: 6)
                            Text("You \(userPct)%")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(accent)
                        }
                        Text("·")
                            .foregroundStyle(textMuted)
                        HStack(spacing: 5) {
                            Circle().fill(purple).frame(width: 6, height: 6)
                            Text("Agent \(agentPct)%")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(purple)
                        }
                        Spacer()
                        Text("\(formatCompactInt(totalMsgs)) total msgs")
                            .font(.system(size: 10.5, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(textSecondary)
                    }
                }
                .padding(.top, 2)
            }

            if !todayProjects.isEmpty {
                Rectangle()
                    .fill(divider)
                    .frame(height: 1)

                VStack(alignment: .leading, spacing: 8) {
                    Text("TODAY BY PROJECT")
                        .font(.system(size: 10, weight: .bold))
                        .tracking(0.6)
                        .foregroundStyle(textMuted)

                    VStack(spacing: 7) {
                        ForEach(todayProjects) { item in
                            let proj = item.project
                            HStack(spacing: 8) {
                                Circle()
                                    .fill(projectPalette[item.index % projectPalette.count])
                                    .frame(width: 7, height: 7)

                                Text(proj.name)
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(textPrimary)
                                    .lineLimit(1)

                                Spacer(minLength: 4)

                                if proj.newChats > 0 {
                                    Text("+\(proj.newChats)")
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(teal)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1.5)
                                        .background(teal.opacity(0.14))
                                        .clipShape(Capsule())
                                }

                                HStack(spacing: 4) {
                                    Text("\(proj.userMessages) you")
                                        .font(.system(size: 11.5, weight: .semibold))
                                        .monospacedDigit()
                                        .foregroundStyle(accent)
                                    Text("·")
                                        .font(.system(size: 11))
                                        .foregroundStyle(textMuted)
                                    Text("\(proj.assistantMessages) agent")
                                        .font(.system(size: 11.5, weight: .semibold))
                                        .monospacedDigit()
                                        .foregroundStyle(purple)
                                }
                            }
                        }
                    }
                }
            } else {
                HStack(spacing: 6) {
                    Image(systemName: "sparkles")
                        .font(.caption2)
                        .foregroundStyle(textMuted)
                    Text("No messages logged yet today.")
                        .font(.system(size: 12))
                        .foregroundStyle(textMuted)
                }
                .padding(.top, 2)
            }
        }
        .padding(14)
        .background(surface)
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(border, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    private func todayMetricTile(
        title: String,
        value: String,
        subtitle: String,
        delta: Int?,
        tint: Color,
        dotColor: Color?
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                if let dotColor {
                    Circle()
                        .fill(dotColor)
                        .frame(width: 6, height: 6)
                }
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(textSecondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
                if let delta, delta != 0 {
                    Text(delta > 0 ? "+\(delta)" : "\(delta)")
                        .font(.system(size: 9, weight: .bold))
                        .monospacedDigit()
                        .foregroundStyle(delta > 0 ? green : amber)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background((delta > 0 ? green : amber).opacity(0.14))
                        .clipShape(Capsule())
                }
            }

            Text(value)
                .font(.system(size: 22, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(textPrimary)

            Text(subtitle)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(textMuted)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(surfaceElevated.opacity(0.75))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(tint.opacity(0.22), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    // MARK: - Daily Activity Chart Card (Stacked You vs Agent)

    private func dailyActivityChartCard(_ data: AnalyticsResponse) -> some View {
        let selectedBucket = selectedDayKey.flatMap { key in
            data.daily.first(where: { $0.date == key })
        }

        let stackedPoints: [StackedDayPoint] = {
            var pts: [StackedDayPoint] = []
            pts.reserveCapacity(data.daily.count * 2)
            for day in data.daily {
                if senderFilter != .agent {
                    pts.append(StackedDayPoint(id: "\(day.date)-you", date: day.date, sender: "You", count: day.userMessages))
                }
                if senderFilter != .you {
                    pts.append(StackedDayPoint(id: "\(day.date)-agent", date: day.date, sender: "Agent", count: day.assistantMessages))
                }
            }
            return pts
        }()

        return VStack(alignment: .leading, spacing: 11) {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Daily Activity")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(textPrimary)
                    Text("Last \(data.rangeDays) days")
                        .font(.system(size: 11))
                        .foregroundStyle(textSecondary)
                }
                Spacer()
                Text(periodHeadlineValue(data.period))
                    .font(.system(size: 14, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(activeMetricHeadlineTint)
            }

            // Metric selector pills
            HStack(spacing: 6) {
                ForEach(DailyMetric.allCases) { metric in
                    let active = selectedMetric == metric
                    Button {
                        withAnimation(.easeInOut(duration: 0.16)) {
                            selectedMetric = metric
                        }
                        UISelectionFeedbackGenerator().selectionChanged()
                    } label: {
                        Text(metric.rawValue)
                            .font(.system(size: 11, weight: active ? .semibold : .medium))
                            .foregroundStyle(active ? textPrimary : textSecondary)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(active ? metricTint(metric).opacity(0.20) : surfaceElevated.opacity(0.6))
                            .overlay(
                                RoundedRectangle(cornerRadius: 7)
                                    .stroke(active ? metricTint(metric).opacity(0.45) : Color.clear, lineWidth: 1)
                            )
                            .clipShape(RoundedRectangle(cornerRadius: 7))
                    }
                    .buttonStyle(.plain)
                }
            }

            // Sender filter + Legend when viewing Messages
            if selectedMetric == .messages {
                HStack(spacing: 8) {
                    HStack(spacing: 2) {
                        ForEach(SenderFilter.allCases) { filter in
                            let active = senderFilter == filter
                            Button {
                                withAnimation(.easeInOut(duration: 0.15)) {
                                    senderFilter = filter
                                }
                                UISelectionFeedbackGenerator().selectionChanged()
                            } label: {
                                Text(filter.rawValue)
                                    .font(.system(size: 10.5, weight: active ? .semibold : .medium))
                                    .foregroundStyle(active ? textPrimary : textSecondary)
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 4)
                                    .background(active ? senderFilterTint(filter).opacity(0.24) : Color.clear)
                                    .clipShape(RoundedRectangle(cornerRadius: 6))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(2)
                    .background(surfaceElevated.opacity(0.7))
                    .clipShape(RoundedRectangle(cornerRadius: 8))

                    Spacer(minLength: 4)

                    HStack(spacing: 8) {
                        if senderFilter != .agent {
                            HStack(spacing: 4) {
                                Circle().fill(accent).frame(width: 6, height: 6)
                                Text("You \(formatCompactInt(data.period.userMessages))")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .monospacedDigit()
                                    .foregroundStyle(accent)
                            }
                        }
                        if senderFilter != .you {
                            HStack(spacing: 4) {
                                Circle().fill(purple).frame(width: 6, height: 6)
                                Text("Agent \(formatCompactInt(data.period.assistantMessages))")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .monospacedDigit()
                                    .foregroundStyle(purple)
                            }
                        }
                    }
                }
            }

            // Interactive selection callout
            if let bucket = selectedBucket {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text("\(bucket.weekday), \(bucket.dayLabel)")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(textPrimary)
                        Spacer()
                        Text("\(bucket.newChats) chats · \(formatCompactInt(bucket.toolSteps)) steps")
                            .font(.system(size: 10.5, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(textSecondary)
                    }
                    HStack(spacing: 10) {
                        HStack(spacing: 4) {
                            Circle().fill(accent).frame(width: 6, height: 6)
                            Text("You: \(bucket.userMessages)")
                                .font(.system(size: 11, weight: .semibold))
                                .monospacedDigit()
                                .foregroundStyle(accent)
                        }
                        HStack(spacing: 4) {
                            Circle().fill(purple).frame(width: 6, height: 6)
                            Text("Agent: \(bucket.assistantMessages)")
                                .font(.system(size: 11, weight: .semibold))
                                .monospacedDigit()
                                .foregroundStyle(purple)
                        }
                        Spacer()
                        Text("Total \(bucket.totalMessages)")
                            .font(.system(size: 11, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(textPrimary)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(surfaceElevated)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .transition(.opacity)
            }

            Group {
                if selectedMetric == .messages {
                    Chart(stackedPoints) { point in
                        let isSelected = (selectedDayKey == point.date)
                        let isDimmed = (selectedDayKey != nil && !isSelected)
                        BarMark(
                            x: .value("Day", point.date),
                            y: .value("Messages", point.count)
                        )
                        .foregroundStyle(by: .value("Sender", point.sender))
                        .opacity(isDimmed ? 0.30 : 1.0)
                        .cornerRadius(data.rangeDays <= 14 ? 3 : 1.5)
                    }
                    .chartForegroundStyleScale([
                        "You": accent,
                        "Agent": purple
                    ])
                    .chartLegend(.hidden)
                } else {
                    Chart(data.daily) { day in
                        let yVal = metricValue(for: day, metric: selectedMetric)
                        let isSelected = (selectedDayKey == day.date)
                        let isDimmed = (selectedDayKey != nil && !isSelected)

                        BarMark(
                            x: .value("Day", day.date),
                            y: .value(selectedMetric.rawValue, yVal)
                        )
                        .foregroundStyle(
                            LinearGradient(
                                colors: [
                                    metricTint(selectedMetric).opacity(isDimmed ? 0.30 : 1.0),
                                    metricTint(selectedMetric).opacity(isDimmed ? 0.14 : 0.45)
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                        .cornerRadius(data.rangeDays <= 14 ? 5 : 2.5)
                    }
                }
            }
            .id("daily-\(data.rangeDays)-\(selectedMetric.rawValue)-\(senderFilter.rawValue)")
            .chartXSelection(value: $selectedDayKey)
            .chartYAxis {
                AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) { value in
                    AxisGridLine(stroke: StrokeStyle(lineWidth: 0.6, dash: [3, 3]))
                        .foregroundStyle(Color.white.opacity(0.08))
                    AxisValueLabel {
                        if let intVal = value.as(Int.self) {
                            Text(formatAxisNumber(intVal))
                                .font(.system(size: 10))
                                .foregroundStyle(textMuted)
                        }
                    }
                }
            }
            .chartXAxis {
                AxisMarks(values: xAxisLabelDates(data.daily, rangeDays: data.rangeDays)) { value in
                    AxisValueLabel {
                        if let dateKey = value.as(String.self),
                           let bucket = data.daily.first(where: { $0.date == dateKey }) {
                            Text(data.rangeDays <= 7 ? bucket.weekday : bucket.dayLabel)
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(textSecondary)
                        }
                    }
                }
            }
            .frame(height: 175)
        }
        .padding(14)
        .background(surface)
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(border, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    // MARK: - You vs Agent Period Balance Card

    private func senderBalanceCard(_ data: AnalyticsResponse) -> some View {
        let userCount = data.period.userMessages
        let agentCount = data.period.assistantMessages
        let total = max(1, userCount + agentCount)
        let userShare = Double(userCount) / Double(total)
        let userPct = (userCount + agentCount) > 0 ? Int((userShare * 100).rounded()) : 0
        let agentPct = (userCount + agentCount) > 0 ? max(0, 100 - userPct) : 0
        let avgYouDay = data.period.avgUserMessagesPerDay ?? (Double(userCount) / Double(max(1, data.rangeDays)))
        let avgAgentDay = data.period.avgAssistantMessagesPerDay ?? (Double(agentCount) / Double(max(1, data.rangeDays)))
        let ratio = data.period.agentToUserRatio ?? (userCount > 0 ? Double(agentCount) / Double(userCount) : 0)
        let agentTurns = data.period.agentTurns ?? 0

        return VStack(alignment: .leading, spacing: 11) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("You vs Agent")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(textPrimary)
                    Text("Conversation balance over last \(data.rangeDays) days")
                        .font(.system(size: 11))
                        .foregroundStyle(textSecondary)
                }
                Spacer()
                if ratio > 0 {
                    Text(String(format: "%.2fx", ratio))
                        .font(.system(size: 11, weight: .bold, design: .rounded))
                        .foregroundStyle(purple)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(purple.opacity(0.15))
                        .clipShape(Capsule())
                }
            }

            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 5) {
                        Circle().fill(accent).frame(width: 7, height: 7)
                        Text("You")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(accent)
                        Text("(\(userPct)%)")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(textMuted)
                    }
                    Text(formatCompactInt(userCount))
                        .font(.system(size: 22, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(textPrimary)
                    Text(String(format: "%.1f prompts / day", avgYouDay))
                        .font(.system(size: 10.5))
                        .foregroundStyle(textMuted)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(accent.opacity(0.08))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(accent.opacity(0.22), lineWidth: 1))
                .clipShape(RoundedRectangle(cornerRadius: 10))

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 5) {
                        Circle().fill(purple).frame(width: 7, height: 7)
                        Text("Agent")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(purple)
                        Text("(\(agentPct)%)")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(textMuted)
                    }
                    Text(formatCompactInt(agentCount))
                        .font(.system(size: 22, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(textPrimary)
                    Text(String(format: "%.1f replies / day", avgAgentDay))
                        .font(.system(size: 10.5))
                        .foregroundStyle(textMuted)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(purple.opacity(0.08))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(purple.opacity(0.22), lineWidth: 1))
                .clipShape(RoundedRectangle(cornerRadius: 10))
            }

            // Two-tone proportional split bar
            GeometryReader { geo in
                HStack(spacing: 2) {
                    if userCount + agentCount == 0 {
                        RoundedRectangle(cornerRadius: 3.5)
                            .fill(Color.white.opacity(0.08))
                    } else {
                        if userCount > 0 {
                            RoundedRectangle(cornerRadius: 3.5)
                                .fill(accent)
                                .frame(width: max(6, geo.size.width * CGFloat(userShare)))
                        }
                        if agentCount > 0 {
                            RoundedRectangle(cornerRadius: 3.5)
                                .fill(purple)
                        }
                    }
                }
            }
            .frame(height: 7)

            HStack(spacing: 8) {
                Image(systemName: "wrench.and.screwdriver")
                    .font(.system(size: 10))
                    .foregroundStyle(green)
                Text("\(formatCompactInt(data.period.toolSteps)) tool steps")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(textSecondary)
                if agentTurns > 0 {
                    Text("·")
                        .foregroundStyle(textMuted)
                    Text("\(formatCompactInt(agentTurns)) LLM turns")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(textMuted)
                }
                Spacer()
            }
        }
        .padding(14)
        .background(surface)
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(border, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    // MARK: - Projects Breakdown Card (Donut + Ranked List with You vs Agent)

    private func projectsBreakdownCard(_ data: AnalyticsResponse) -> some View {
        let indexedTop = data.projects.prefix(6).enumerated().map { IndexedProject(index: $0.offset, project: $0.element) }

        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Projects Breakdown")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(textPrimary)
                    Text("\(data.projects.count) active project\(data.projects.count == 1 ? "" : "s") in last \(data.rangeDays)d")
                        .font(.system(size: 11))
                        .foregroundStyle(textSecondary)
                }
                Spacer()
            }

            if indexedTop.isEmpty {
                Text("No project activity in this range.")
                    .font(.system(size: 12))
                    .foregroundStyle(textMuted)
                    .padding(.vertical, 8)
            } else {
                HStack(alignment: .center, spacing: 16) {
                    ZStack {
                        Chart(indexedTop) { item in
                            SectorMark(
                                angle: .value("Messages", max(1, item.project.totalMessages)),
                                innerRadius: .ratio(0.62),
                                angularInset: 2
                            )
                            .cornerRadius(4)
                            .foregroundStyle(projectPalette[item.index % projectPalette.count])
                        }
                        .id("donut-\(data.rangeDays)-\(indexedTop.count)")
                        .frame(width: 112, height: 112)

                        VStack(spacing: 1) {
                            Text(formatCompactInt(data.period.totalMessages))
                                .font(.system(size: 16, weight: .bold, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(textPrimary)
                            Text("msgs")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(textMuted)
                        }
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(Array(indexedTop.prefix(4))) { item in
                            let proj = item.project
                            HStack(spacing: 7) {
                                Circle()
                                    .fill(projectPalette[item.index % projectPalette.count])
                                    .frame(width: 8, height: 8)
                                Text(proj.name)
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(textPrimary)
                                    .lineLimit(1)
                                Spacer(minLength: 4)
                                Text("\(Int(proj.sharePercent.rounded()))%")
                                    .font(.system(size: 11, weight: .semibold))
                                    .monospacedDigit()
                                    .foregroundStyle(textSecondary)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity)
                }

                Rectangle()
                    .fill(divider)
                    .frame(height: 1)

                VStack(spacing: 11) {
                    ForEach(indexedTop) { item in
                        let proj = item.project
                        let color = projectPalette[item.index % projectPalette.count]
                        let projTotal = max(1, proj.userMessages + proj.assistantMessages)
                        let projUserFrac = CGFloat(proj.userMessages) / CGFloat(projTotal)

                        VStack(alignment: .leading, spacing: 5) {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(color)
                                    .frame(width: 6, height: 6)
                                Text(proj.name)
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(textPrimary)
                                    .lineLimit(1)
                                Spacer()
                                HStack(spacing: 4) {
                                    Text("\(proj.userMessages) you")
                                        .font(.system(size: 11, weight: .semibold))
                                        .monospacedDigit()
                                        .foregroundStyle(accent)
                                    Text("·")
                                        .font(.system(size: 10))
                                        .foregroundStyle(textMuted)
                                    Text("\(proj.assistantMessages) agent")
                                        .font(.system(size: 11, weight: .semibold))
                                        .monospacedDigit()
                                        .foregroundStyle(purple)
                                    if proj.newChats > 0 {
                                        Text("· \(proj.newChats) new")
                                            .font(.system(size: 10.5, weight: .medium))
                                            .foregroundStyle(textMuted)
                                    }
                                }
                            }

                            GeometryReader { geo in
                                let totalWidth = max(6, geo.size.width * CGFloat(min(100, proj.sharePercent) / 100.0))
                                let userWidth = totalWidth * projUserFrac
                                ZStack(alignment: .leading) {
                                    RoundedRectangle(cornerRadius: 3)
                                        .fill(Color.white.opacity(0.06))
                                    HStack(spacing: 1) {
                                        if proj.userMessages > 0 {
                                            RoundedRectangle(cornerRadius: 3)
                                                .fill(accent)
                                                .frame(width: max(3, userWidth))
                                        }
                                        if proj.assistantMessages > 0 {
                                            RoundedRectangle(cornerRadius: 3)
                                                .fill(purple)
                                                .frame(width: max(3, totalWidth - userWidth))
                                        }
                                    }
                                }
                            }
                            .frame(height: 5)
                        }
                    }
                }
            }
        }
        .padding(14)
        .background(surface)
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(border, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    // MARK: - Weekday Rhythm Card (Mon .. Sun Stacked You vs Agent)

    private func weekdayRhythmCard(_ data: AnalyticsResponse) -> some View {
        let filteredTotals: [Int] = data.weekdayDistribution.map { item in
            switch senderFilter {
            case .both: return item.totalMessages
            case .you: return item.resolvedUserMessages
            case .agent: return item.resolvedAssistantMessages
            }
        }
        let maxWeekdayVal = filteredTotals.max() ?? 0
        let busiestLabel: String = {
            guard maxWeekdayVal > 0,
                  let idx = filteredTotals.firstIndex(of: maxWeekdayVal),
                  idx < data.weekdayDistribution.count else {
                return ""
            }
            return data.weekdayDistribution[idx].label
        }()

        let points: [StackedWeekdayPoint] = {
            var arr: [StackedWeekdayPoint] = []
            for item in data.weekdayDistribution {
                if senderFilter != .agent {
                    arr.append(StackedWeekdayPoint(id: "\(item.weekdayIndex)-you", label: item.label, sender: "You", count: item.resolvedUserMessages))
                }
                if senderFilter != .you {
                    arr.append(StackedWeekdayPoint(id: "\(item.weekdayIndex)-agent", label: item.label, sender: "Agent", count: item.resolvedAssistantMessages))
                }
            }
            return arr
        }()

        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Weekday Rhythm")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(textPrimary)
                    Text("You vs Agent across Monday – Sunday")
                        .font(.system(size: 11))
                        .foregroundStyle(textSecondary)
                }
                Spacer()
                if !busiestLabel.isEmpty {
                    Text("Top: \(busiestLabel)")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(purple)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(purple.opacity(0.15))
                        .clipShape(Capsule())
                }
            }

            Chart(points) { pt in
                BarMark(
                    x: .value("Weekday", pt.label),
                    y: .value("Messages", pt.count)
                )
                .foregroundStyle(by: .value("Sender", pt.sender))
                .cornerRadius(3.5)
            }
            .id("weekday-\(data.rangeDays)-\(senderFilter.rawValue)")
            .chartForegroundStyleScale([
                "You": accent,
                "Agent": purple
            ])
            .chartLegend(.hidden)
            .chartYAxis(.hidden)
            .chartXAxis {
                AxisMarks { value in
                    AxisValueLabel {
                        if let label = value.as(String.self) {
                            Text(label)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(textSecondary)
                        }
                    }
                }
            }
            .frame(height: 128)
        }
        .padding(14)
        .background(surface)
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(border, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    // MARK: - Peak Hours Card (00:00 – 23:00 Stacked You vs Agent)

    private func peakHoursCard(_ data: AnalyticsResponse) -> some View {
        let filteredTotals: [Int] = data.hourlyDistribution.map { bucket in
            switch senderFilter {
            case .both: return bucket.messages
            case .you: return bucket.resolvedUserMessages
            case .agent: return bucket.resolvedAssistantMessages
            }
        }
        let maxHourVal = filteredTotals.max() ?? 0
        let peakHourFormatted: String? = {
            guard maxHourVal > 0,
                  let idx = filteredTotals.firstIndex(of: maxHourVal),
                  idx < data.hourlyDistribution.count else {
                return nil
            }
            return String(format: "%02d:00", data.hourlyDistribution[idx].hour)
        }()

        let points: [StackedHourPoint] = {
            var arr: [StackedHourPoint] = []
            for b in data.hourlyDistribution {
                if senderFilter != .agent {
                    arr.append(StackedHourPoint(id: "\(b.hour)-you", hour: b.hour, sender: "You", count: b.resolvedUserMessages))
                }
                if senderFilter != .you {
                    arr.append(StackedHourPoint(id: "\(b.hour)-agent", hour: b.hour, sender: "Agent", count: b.resolvedAssistantMessages))
                }
            }
            return arr
        }()

        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Hourly Activity")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(textPrimary)
                    Text("When you & agent are most active (\(data.rangeDays)d)")
                        .font(.system(size: 11))
                        .foregroundStyle(textSecondary)
                }
                Spacer()
                if let peak = peakHourFormatted {
                    Text("Peak \(peak)")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(teal)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(teal.opacity(0.15))
                        .clipShape(Capsule())
                }
            }

            Chart(points) { pt in
                BarMark(
                    x: .value("Hour", pt.hour),
                    y: .value("Messages", pt.count)
                )
                .foregroundStyle(by: .value("Sender", pt.sender))
                .cornerRadius(2)
            }
            .id("hourly-\(data.rangeDays)-\(senderFilter.rawValue)")
            .chartForegroundStyleScale([
                "You": accent,
                "Agent": purple
            ])
            .chartLegend(.hidden)
            .chartYAxis(.hidden)
            .chartXAxis {
                AxisMarks(values: [0, 6, 12, 18, 23]) { value in
                    AxisValueLabel {
                        if let h = value.as(Int.self) {
                            Text(String(format: "%02d", h))
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(textMuted)
                        }
                    }
                }
            }
            .frame(height: 98)
        }
        .padding(14)
        .background(surface)
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(border, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    // MARK: - Highlights & Streaks 2x2 Grid

    private func highlightsGrid(_ data: AnalyticsResponse) -> some View {
        let totalPeriodTokens = data.period.inputTokens + data.period.outputTokens + data.period.cacheReadTokens
        let cacheRatio: Int = {
            let denom = data.period.inputTokens + data.period.cacheReadTokens
            guard denom > 0 else { return 0 }
            return Int((Double(data.period.cacheReadTokens) / Double(denom) * 100).rounded())
        }()
        let avgYouDay = data.period.avgUserMessagesPerDay ?? (Double(data.period.userMessages) / Double(max(1, data.rangeDays)))
        let avgAgentDay = data.period.avgAssistantMessagesPerDay ?? (Double(data.period.assistantMessages) / Double(max(1, data.rangeDays)))

        return LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
            highlightTile(
                icon: "flame.fill",
                tint: amber,
                label: "Current Streak",
                value: "\(data.allTime.currentStreakDays)d",
                detail: "Best \(data.allTime.longestStreakDays)d"
            )

            highlightTile(
                icon: "chart.line.uptrend.xyaxis",
                tint: accent,
                label: "Daily Average",
                value: String(format: "%.1f", data.period.avgMessagesPerDay),
                detail: String(format: "%.1f you · %.1f agent", avgYouDay, avgAgentDay)
            )

            highlightTile(
                icon: "bubble.left.and.bubble.right.fill",
                tint: purple,
                label: "Avg Chat Depth",
                value: String(format: "%.1f", data.period.avgMessagesPerChat),
                detail: "\(data.period.activeDays)/\(data.rangeDays) active days"
            )

            highlightTile(
                icon: "cpu",
                tint: green,
                label: "Tokens (\(data.rangeDays)d)",
                value: formatCompactTokens(totalPeriodTokens),
                detail: "\(cacheRatio)% cache hit"
            )
        }
    }

    private func highlightTile(
        icon: String,
        tint: Color,
        label: String,
        value: String,
        detail: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(tint)
                Text(label)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(textSecondary)
                    .lineLimit(1)
            }

            Text(value)
                .font(.system(size: 22, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(textPrimary)

            Text(detail)
                .font(.system(size: 11))
                .foregroundStyle(textMuted)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(surface)
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(border, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    // MARK: - Top Active Chats Card

    private func topChatsCard(_ chats: [AnalyticsTopChat]) -> some View {
        let ranked = chats.enumerated().map { RankedTopChat(rank: $0.offset + 1, chat: $0.element) }

        return VStack(alignment: .leading, spacing: 10) {
            Text("Most Active Chats")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(textPrimary)

            VStack(spacing: 0) {
                ForEach(ranked) { item in
                    let chat = item.chat
                    Button {
                        onOpenChat?(chat.id)
                    } label: {
                        HStack(spacing: 10) {
                            Text("\(item.rank)")
                                .font(.system(size: 11, weight: .bold, design: .rounded))
                                .foregroundStyle(item.rank == 1 ? accent : textMuted)
                                .frame(width: 20, height: 20)
                                .background((item.rank == 1 ? accent : Color.white).opacity(0.10))
                                .clipShape(Circle())

                            VStack(alignment: .leading, spacing: 2) {
                                Text(chat.title)
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(textPrimary)
                                    .lineLimit(1)
                                Text(chat.projectName)
                                    .font(.system(size: 11))
                                    .foregroundStyle(textSecondary)
                                    .lineLimit(1)
                            }

                            Spacer(minLength: 6)

                            VStack(alignment: .trailing, spacing: 2) {
                                HStack(spacing: 3) {
                                    Text("\(chat.userMessages) you")
                                        .font(.system(size: 11, weight: .semibold))
                                        .monospacedDigit()
                                        .foregroundStyle(accent)
                                    Text("·")
                                        .font(.system(size: 10))
                                        .foregroundStyle(textMuted)
                                    Text("\(chat.resolvedAssistantMessages) agent")
                                        .font(.system(size: 11, weight: .semibold))
                                        .monospacedDigit()
                                        .foregroundStyle(purple)
                                }
                                Text("\(formatCompactInt(chat.steps)) steps")
                                    .font(.system(size: 10))
                                    .monospacedDigit()
                                    .foregroundStyle(textMuted)
                            }

                            Image(systemName: "chevron.right")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(textMuted)
                        }
                        .padding(.vertical, 9)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if item.rank < ranked.count {
                        Rectangle()
                            .fill(divider)
                            .frame(height: 1)
                    }
                }
            }
        }
        .padding(14)
        .background(surface)
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(border, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    // MARK: - All-Time & MacBook Storage Footer

    private func allTimeAndStorageFooter(_ data: AnalyticsResponse) -> some View {
        let allTime = data.allTime
        let storage = data.storage

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "infinity")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(textMuted)
                if let uAll = allTime.totalUserMessages, let aAll = allTime.totalAssistantMessages {
                    Text("All-time: \(allTime.totalChats) chats · \(formatCompactInt(uAll)) you · \(formatCompactInt(aAll)) agent")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(textSecondary)
                } else {
                    Text("All-time: \(allTime.totalChats) chats · \(allTime.totalProjects) projects · \(formatCompactInt(allTime.totalSteps)) steps")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(textSecondary)
                }
                Spacer()
            }

            if let storage, storage.persistedOnMac {
                HStack(spacing: 6) {
                    Image(systemName: "externaldrive.fill.badge.checkmark")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(client.analyticsShowingCachedFallback ? amber : green)
                    let daysLabel = storage.trackedDays.map { "\($0) days stored" } ?? "Synced"
                    Text("Saved on MacBook · \(daysLabel)")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(textMuted)
                    Spacer()
                    if let sz = storage.dbSizeBytes, sz > 0 {
                        Text(ByteCountFormatter.string(fromByteCount: sz, countStyle: .file))
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(textMuted)
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(surface.opacity(0.65))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(border, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    // MARK: - Loading & Empty States

    private var loadingStateCard: some View {
        VStack(spacing: 12) {
            ProgressView()
                .tint(accent)
            Text("Analyzing conversations...")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(textSecondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 56)
        .background(surface)
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(border, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    private var emptyOrErrorCard: some View {
        VStack(spacing: 12) {
            Image(systemName: "chart.bar.xaxis")
                .font(.system(size: 28))
                .foregroundStyle(textMuted)
            Text(client.analyticsError ?? "Analytics unavailable")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(textPrimary)
            Text("Connect to your Mac running \(ProductName.notchApp) to view activity insights.")
                .font(.system(size: 12))
                .foregroundStyle(textSecondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 16)
            Button("Retry") {
                Task {
                    await client.fetchAnalytics(days: client.analyticsRangeDays, forceRefresh: true)
                }
            }
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 18)
            .padding(.vertical, 8)
            .background(accent)
            .clipShape(Capsule())
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 44)
        .background(surface)
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(border, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    // MARK: - Helpers

    private var activeMetricHeadlineTint: Color {
        if selectedMetric == .messages {
            return senderFilterTint(senderFilter)
        }
        return metricTint(selectedMetric)
    }

    private func senderFilterTint(_ filter: SenderFilter) -> Color {
        switch filter {
        case .both: return accent
        case .you: return accent
        case .agent: return purple
        }
    }

    private func metricTint(_ metric: DailyMetric) -> Color {
        switch metric {
        case .messages: return accent
        case .chats: return green
        case .steps: return purple
        case .tokens: return amber
        }
    }

    private func metricValue(for day: AnalyticsDayBucket, metric: DailyMetric) -> Int {
        switch metric {
        case .messages:
            switch senderFilter {
            case .both: return day.totalMessages
            case .you: return day.userMessages
            case .agent: return day.assistantMessages
            }
        case .chats: return day.newChats
        case .steps: return day.toolSteps
        case .tokens: return Int(min(Int64(Int.max), day.totalTokens / 1000)) // K tokens
        }
    }

    private func periodHeadlineValue(_ period: AnalyticsPeriodSummary) -> String {
        switch selectedMetric {
        case .messages:
            switch senderFilter {
            case .both: return "\(formatCompactInt(period.totalMessages)) msgs"
            case .you: return "\(formatCompactInt(period.userMessages)) you"
            case .agent: return "\(formatCompactInt(period.assistantMessages)) agent"
            }
        case .chats: return "\(period.newChats) new chats"
        case .steps: return "\(formatCompactInt(period.toolSteps)) steps"
        case .tokens: return formatCompactTokens(period.inputTokens + period.outputTokens + period.cacheReadTokens)
        }
    }

    private func xAxisLabelDates(_ daily: [AnalyticsDayBucket], rangeDays: Int) -> [String] {
        guard !daily.isEmpty else { return [] }
        if rangeDays <= 7 {
            return daily.map(\.date)
        }
        let step = rangeDays <= 14 ? 3 : (rangeDays <= 30 ? 6 : 18)
        var picked: [String] = []
        for idx in stride(from: 0, to: daily.count, by: step) {
            picked.append(daily[idx].date)
        }
        if let last = daily.last?.date, picked.last != last {
            picked.append(last)
        }
        return picked
    }

    private func formatCompactInt(_ val: Int) -> String {
        if val >= 1_000_000 {
            return String(format: "%.1fM", Double(val) / 1_000_000.0)
        }
        if val >= 1_000 {
            return String(format: "%.1fK", Double(val) / 1_000.0)
        }
        return "\(val)"
    }

    private func formatAxisNumber(_ val: Int) -> String {
        if selectedMetric == .tokens {
            if val >= 1000 { return String(format: "%.1fM", Double(val) / 1000.0) }
            return "\(val)K"
        }
        return formatCompactInt(val)
    }

    private func formatCompactTokens(_ val: Int64) -> String {
        if val >= 1_000_000_000 {
            return String(format: "%.1fB tok", Double(val) / 1_000_000_000.0)
        }
        if val >= 1_000_000 {
            return String(format: "%.1fM tok", Double(val) / 1_000_000.0)
        }
        if val >= 1_000 {
            return String(format: "%.0fK tok", Double(val) / 1_000.0)
        }
        return "\(val) tok"
    }

    private func formatShortDate(_ ymd: String) -> String {
        let inFmt = DateFormatter()
        inFmt.locale = Locale(identifier: "en_US_POSIX")
        inFmt.dateFormat = "yyyy-MM-dd"
        guard let d = inFmt.date(from: ymd) else { return ymd }
        let outFmt = DateFormatter()
        outFmt.locale = Locale(identifier: "en_US_POSIX")
        outFmt.dateFormat = "EEE, MMM d"
        return outFmt.string(from: d)
    }
}
