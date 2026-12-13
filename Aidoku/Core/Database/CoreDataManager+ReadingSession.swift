//
//  CoreDataManager+ReadingSession.swift
//  Aidoku
//
//  Created by Skitty on 12/16/25.
//

import CoreData
import Foundation

extension CoreDataManager {
    /// Remove all reading session objects.
    func clearSessions(context: NSManagedObjectContext) {
        clear(request: ReadingSessionObject.fetchRequest(), context: context)
    }

    /// Gets all reading session objects.
    func getSessions(context: NSManagedObjectContext) -> [ReadingSessionObject] {
        let request = ReadingSessionObject.fetchRequest()
        request.relationshipKeyPathsForPrefetching = ["history"]
        return (try? context.fetch(request)) ?? []
    }

    func createSession(
        chapterId: ChapterIdentifier,
        data: HistoryManager.ReadingSessionData,
        context: NSManagedObjectContext
    ) {
        let historyObject = self.getOrCreateHistory(chapterId: chapterId, context: context)
        if historyObject.dateRead == .distantPast {
            // if history object was just created, populate it with info we have
            historyObject.dateRead = data.endDate
        }
        let session = ReadingSessionObject(context: context)
        session.startDate = data.startDate
        session.endDate = data.endDate
        session.pagesRead = Int16(data.pagesRead)
        session.history = historyObject
    }

    // get longest and current count of consecutive days with reading sessions
    func getStreakLengths(context: NSManagedObjectContext) -> (current: Int, longest: Int) {

        let fetchRequest = NSFetchRequest<NSDictionary>(entityName: "ReadingSession")
        fetchRequest.resultType = .dictionaryResultType
        fetchRequest.propertiesToFetch = ["endDate"]
        let results = try? context.fetch(fetchRequest)
        guard let results else { return (0, 0) }

        // get all unique days with a reading session
        let calendar = Calendar.current
        let daysSet = Set(results.compactMap { dict in
            (dict["endDate"] as? Date).map { calendar.startOfDay(for: $0) }
        })
        let days = Array(daysSet).sorted()

        // need at least two days to constitute a streak
        guard days.count >= 2 else { return (0, 0) }
        var current = 1
        var longest = 1

        for i in 1..<days.count {
            let prev = days[i - 1]
            let curr = days[i]
            let diff = calendar.dateComponents([.day], from: prev, to: curr).day ?? 0
            if diff == 1 {
                current += 1
                longest = max(longest, current)
            } else {
                current = 1
            }
        }

        // ensure current streak last day is today or yesterday
        let today = calendar.startOfDay(for: Date.now)
        let lastDay = days.last!
        let diff = calendar.dateComponents([.day], from: lastDay, to: today).day ?? 0
        let isCurrent = (diff == 0 || diff == 1) && longest >= 2

        return (
            current: isCurrent ? current : 0,
            longest: longest >= 2 ? longest : 0
        )
    }

    struct BasicStats {
        var pagesTotal: Int = 0
        var pagesMonth: Int = 0
        var pagesYear: Int = 0
        var seriesTotal: Int = 0
        var seriesMonth: Int = 0
        var seriesYear: Int = 0
        var hoursTotal: Int = 0
        var hoursMonth: Int = 0
        var hoursYear: Int = 0
    }

    // get page, series, and hour read counts (total, current month, and current year)
    func getBasicStats(context: NSManagedObjectContext) -> BasicStats {
        let fetchRequest = NSFetchRequest<NSDictionary>(entityName: "ReadingSession")
        fetchRequest.resultType = .dictionaryResultType
        fetchRequest.propertiesToFetch = [
            "pagesRead", "startDate", "endDate",
            "history.sourceId",
            "history.mangaId"
        ]

        guard let results = try? context.fetch(fetchRequest) else {
            return .init()
        }

        let calendar = Calendar.current
        let now = Date()
        let currentYear = calendar.component(.year, from: now)
        let currentMonth = calendar.component(.month, from: now)

        var pagesTotal = 0, pagesMonth = 0, pagesYear = 0
        var durationTotal: Double = 0, durationMonth: Double = 0, durationYear: Double = 0

        var seriesTotalSet = Set<MangaIdentifier>()
        var seriesMonthSet = Set<MangaIdentifier>()
        var seriesYearSet = Set<MangaIdentifier>()

        for dict in results {
            guard
                let pagesRead = dict["pagesRead"] as? Int,
                let startDate = dict["startDate"] as? Date,
                let endDate = dict["endDate"] as? Date,
                let sourceId = dict["history.sourceId"] as? String,
                let mangaId = dict["history.mangaId"] as? String
            else { continue }

            let duration = endDate.timeIntervalSince(startDate)
            let year = calendar.component(.year, from: endDate)
            let month = calendar.component(.month, from: endDate)
            let seriesKey = MangaIdentifier(sourceKey: sourceId, mangaKey: mangaId)

            pagesTotal += pagesRead
            durationTotal += duration
            seriesTotalSet.insert(seriesKey)

            if year == currentYear {
                pagesYear += pagesRead
                durationYear += duration
                seriesYearSet.insert(seriesKey)

                if month == currentMonth {
                    pagesMonth += pagesRead
                    durationMonth += duration
                    seriesMonthSet.insert(seriesKey)
                }
            }
        }

        return BasicStats(
            pagesTotal: pagesTotal,
            pagesMonth: pagesMonth,
            pagesYear: pagesYear,
            seriesTotal: seriesTotalSet.count,
            seriesMonth: seriesMonthSet.count,
            seriesYear: seriesYearSet.count,
            hoursTotal: Int(durationTotal / 3600),
            hoursMonth: Int(durationMonth / 3600),
            hoursYear: Int(durationYear / 3600)
        )
    }

    func getChapterYearlyReadingData(context: NSManagedObjectContext) -> [YearlyMonthData] {
        let fetchRequest = NSFetchRequest<NSDictionary>(entityName: "ReadingSession")
        fetchRequest.resultType = .dictionaryResultType
        fetchRequest.propertiesToFetch = [
            "endDate",
            "pagesRead",
            "history.sourceId",
            "history.mangaId",
            "history.chapterId",
            "history.total",
            "history.completed"
        ]

        guard let results = try? context.fetch(fetchRequest) else { return [] }

        // group reading sessions by chapter, year, and month
        struct ChapterMonthKey: Hashable {
            let chapterId: ChapterIdentifier
            let year: Int
            let month: Int
            let totalPageCount: Int?
            let isCompleted: Bool
        }

        var chapterMonthSessions: [ChapterMonthKey: Int] = [:] // sum of pagesRead
        let calendar = Calendar.current

        for dict in results {
            guard
                let endDate = dict["endDate"] as? Date,
                let sourceId = dict["history.sourceId"] as? String,
                let mangaId = dict["history.mangaId"] as? String,
                let chapterId = dict["history.chapterId"] as? String,
                let pagesRead = dict["pagesRead"] as? Int
            else { continue }

            let comps = calendar.dateComponents([.year, .month], from: endDate)
            guard let year = comps.year, let month = comps.month else { continue }

            let totalPageCount = dict["history.total"] as? Int
            let isCompleted = dict["history.completed"] as? Bool ?? false

            let key = ChapterMonthKey(
                chapterId: .init(sourceKey: sourceId, mangaKey: mangaId, chapterKey: chapterId),
                year: year,
                month: month,
                totalPageCount: totalPageCount,
                isCompleted: isCompleted
            )
            chapterMonthSessions[key, default: 0] += pagesRead
        }

        // determine chapter read counts per month and year
        var yearlyMonthChapters: [Int: [Int: Int]] = [:] // [year: [month: readCount]]

        for (key, totalPagesRead) in chapterMonthSessions {
            let isRead: Bool
            if let totalPageCount = key.totalPageCount {
                // if history has total page count, check that we've read enough pages to complete the chapter
                isRead = totalPagesRead >= totalPageCount
            } else {
                // fallback: if history is marked completed, consider read
                isRead = key.isCompleted
            }
            if isRead {
                yearlyMonthChapters[key.year, default: [:]][key.month, default: 0] += 1
            }
        }

        let sortedYears = yearlyMonthChapters.keys.sorted()
        var result: [YearlyMonthData] = []

        for year in sortedYears {
            let data = MonthData(
                january: yearlyMonthChapters[year]?[1] ?? 0,
                february: yearlyMonthChapters[year]?[2] ?? 0,
                march: yearlyMonthChapters[year]?[3] ?? 0,
                april: yearlyMonthChapters[year]?[4] ?? 0,
                may: yearlyMonthChapters[year]?[5] ?? 0,
                june: yearlyMonthChapters[year]?[6] ?? 0,
                july: yearlyMonthChapters[year]?[7] ?? 0,
                august: yearlyMonthChapters[year]?[8] ?? 0,
                september: yearlyMonthChapters[year]?[9] ?? 0,
                october: yearlyMonthChapters[year]?[10] ?? 0,
                november: yearlyMonthChapters[year]?[11] ?? 0,
                december: yearlyMonthChapters[year]?[12] ?? 0
            )
            result.append(.init(year: year, data: data))
        }

        return result
    }

    // get the number of history items with at least one reading session per day for the last year
    func getReadingHeatmapData(context: NSManagedObjectContext) -> HeatmapData {
        let calendar = Calendar.current
        let startOfTomorrow = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: Date.now))!
        let (totalDays, startDate) = HeatmapData.getDaysAndStartDate()

        let fetchRequest = NSFetchRequest<NSDictionary>(entityName: "ReadingSession")
        fetchRequest.resultType = .dictionaryResultType
        fetchRequest.predicate = NSPredicate(format: "endDate >= %@ AND endDate <= %@", startDate as NSDate, startOfTomorrow as NSDate)
        fetchRequest.propertiesToFetch = [
            "endDate",
            "history.sourceId",
            "history.mangaId",
            "history.chapterId"
        ]
        guard let results = try? context.fetch(fetchRequest) else {
            return .empty()
        }

        var dayToHistorySet: [Date: Set<ChapterIdentifier>] = [:]
        for dict in results {
            guard
                let endDate = dict["endDate"] as? Date,
                let sourceId = dict["history.sourceId"] as? String,
                let mangaId = dict["history.mangaId"] as? String,
                let chapterId = dict["history.chapterId"] as? String
            else { continue }

            let day = calendar.startOfDay(for: endDate)
            dayToHistorySet[day, default: []].insert(.init(sourceKey: sourceId, mangaKey: mangaId, chapterKey: chapterId))
        }

        return .init(
            startDate: startDate,
            values: (0..<totalDays).map { offset in
                let date = calendar.date(byAdding: .day, value: offset, to: startDate)!
                return dayToHistorySet[date]?.count ?? 0
            }
        )
    }

    /// Compute all insights metrics (streaks, basic stats, yearly chapters, and heatmap) in a single table scan.
    func getInsightsData(context: NSManagedObjectContext) -> InsightsData {
        let fetchRequest = NSFetchRequest<NSDictionary>(entityName: "ReadingSession")
        fetchRequest.resultType = .dictionaryResultType
        fetchRequest.propertiesToFetch = [
            "startDate",
            "endDate",
            "pagesRead",
            "history.sourceId",
            "history.mangaId",
            "history.chapterId",
            "history.total",
            "history.completed"
        ]

        guard let results = try? context.fetch(fetchRequest) else {
            return InsightsData()
        }

        let calendar = Calendar.current
        let now = Date()
        let todayStart = calendar.startOfDay(for: now)
        let startOfTomorrow = calendar.date(byAdding: .day, value: 1, to: todayStart)!
        let (totalHeatmapDays, heatmapStartDate) = HeatmapData.getDaysAndStartDate()

        let nowComps = calendar.dateComponents([.year, .month], from: now)
        let currentYear = nowComps.year ?? 0
        let currentMonth = nowComps.month ?? 0

        // Single-pass accumulators
        var dayStartCache: [Int: Date] = [:]
        var streakDaysSet = Set<Date>()

        var pagesTotal = 0, pagesMonth = 0, pagesYear = 0
        var durationTotal: Double = 0, durationMonth: Double = 0, durationYear: Double = 0
        var seriesTotalSet = Set<MangaIdentifier>()
        var seriesMonthSet = Set<MangaIdentifier>()
        var seriesYearSet = Set<MangaIdentifier>()

        struct ChapterMonthKey: Hashable {
            let chapterId: ChapterIdentifier
            let year: Int
            let month: Int
            let totalPageCount: Int?
            let isCompleted: Bool
        }
        var chapterMonthSessions: [ChapterMonthKey: Int] = [:]
        var dayToHistorySet: [Date: Set<ChapterIdentifier>] = [:]

        for dict in results {
            guard let endDate = dict["endDate"] as? Date else { continue }

            let comps = calendar.dateComponents([.year, .month, .day], from: endDate)
            guard let year = comps.year, let month = comps.month, let dayNum = comps.day else { continue }

            let dayKey = year * 10000 + month * 100 + dayNum
            let dayStart: Date
            if let cached = dayStartCache[dayKey] {
                dayStart = cached
            } else {
                let computed = calendar.startOfDay(for: endDate)
                dayStartCache[dayKey] = computed
                dayStart = computed
            }

            // Streaks include all sessions with an endDate, even if history is nil.
            streakDaysSet.insert(dayStart)

            guard
                let sourceId = dict["history.sourceId"] as? String,
                let mangaId = dict["history.mangaId"] as? String
            else { continue }

            let pagesRead = dict["pagesRead"] as? Int
            if let pagesRead, let startDate = dict["startDate"] as? Date {
                let duration = endDate.timeIntervalSince(startDate)
                let seriesKey = MangaIdentifier(sourceKey: sourceId, mangaKey: mangaId)

                pagesTotal += pagesRead
                durationTotal += duration
                seriesTotalSet.insert(seriesKey)

                if year == currentYear {
                    pagesYear += pagesRead
                    durationYear += duration
                    seriesYearSet.insert(seriesKey)

                    if month == currentMonth {
                        pagesMonth += pagesRead
                        durationMonth += duration
                        seriesMonthSet.insert(seriesKey)
                    }
                }
            }

            if let chapterId = dict["history.chapterId"] as? String {
                let chapterIdentifier = ChapterIdentifier(
                    sourceKey: sourceId,
                    mangaKey: mangaId,
                    chapterKey: chapterId
                )

                if let pagesRead {
                    let key = ChapterMonthKey(
                        chapterId: chapterIdentifier,
                        year: year,
                        month: month,
                        totalPageCount: dict["history.total"] as? Int,
                        isCompleted: dict["history.completed"] as? Bool ?? false
                    )
                    chapterMonthSessions[key, default: 0] += pagesRead
                }

                if endDate >= heatmapStartDate && endDate <= startOfTomorrow {
                    dayToHistorySet[dayStart, default: []].insert(chapterIdentifier)
                }
            }
        }

        // Compute streaks
        var currentStreak = 0
        var longestStreak = 0
        if streakDaysSet.count >= 2 {
            let days = streakDaysSet.sorted()
            var current = 1
            var longest = 1
            for i in 1..<days.count {
                let diff = calendar.dateComponents([.day], from: days[i - 1], to: days[i]).day ?? 0
                if diff == 1 {
                    current += 1
                    longest = max(longest, current)
                } else {
                    current = 1
                }
            }
            let diff = calendar.dateComponents([.day], from: days.last!, to: todayStart).day ?? 0
            let isCurrent = (diff == 0 || diff == 1) && longest >= 2
            currentStreak = isCurrent ? current : 0
            longestStreak = longest >= 2 ? longest : 0
        }

        // Compute yearly chapter counts
        var yearlyMonthChapters: [Int: [Int: Int]] = [:]
        for (key, totalPagesRead) in chapterMonthSessions {
            let isRead: Bool
            if let totalPageCount = key.totalPageCount {
                isRead = totalPagesRead >= totalPageCount
            } else {
                isRead = key.isCompleted
            }
            if isRead {
                yearlyMonthChapters[key.year, default: [:]][key.month, default: 0] += 1
            }
        }
        let sortedYears = yearlyMonthChapters.keys.sorted()
        var chartData: [YearlyMonthData] = []
        chartData.reserveCapacity(sortedYears.count)
        for year in sortedYears {
            let months = yearlyMonthChapters[year]
            chartData.append(.init(
                year: year,
                data: MonthData(
                    january: months?[1] ?? 0,
                    february: months?[2] ?? 0,
                    march: months?[3] ?? 0,
                    april: months?[4] ?? 0,
                    may: months?[5] ?? 0,
                    june: months?[6] ?? 0,
                    july: months?[7] ?? 0,
                    august: months?[8] ?? 0,
                    september: months?[9] ?? 0,
                    october: months?[10] ?? 0,
                    november: months?[11] ?? 0,
                    december: months?[12] ?? 0
                )
            ))
        }

        // Compute heatmap values
        let heatmapData = HeatmapData(
            startDate: heatmapStartDate,
            values: (0..<totalHeatmapDays).map { offset in
                let date = calendar.date(byAdding: .day, value: offset, to: heatmapStartDate)!
                return dayToHistorySet[date]?.count ?? 0
            }
        )

        return InsightsData(
            currentStreak: currentStreak,
            longestStreak: longestStreak,
            heatmapData: heatmapData,
            chartData: chartData,
            pagesTotal: pagesTotal,
            pagesMonth: pagesMonth,
            pagesYear: pagesYear,
            seriesTotal: seriesTotalSet.count,
            seriesMonth: seriesMonthSet.count,
            seriesYear: seriesYearSet.count,
            hoursTotal: Int(durationTotal / 3600),
            hoursMonth: Int(durationMonth / 3600),
            hoursYear: Int(durationYear / 3600)
        )
    }
}
