//
//  HistoryView+ViewModel.swift
//  Aidoku
//
//  Created by Skitty on 7/31/25.
//

import AidokuRunner
import Combine
import SwiftUI

extension HistoryView {
    @MainActor
    class ViewModel: ObservableObject {
        @Published var filteredHistory: [Int: HistorySection] = [:]
        @Published var sourceCache: [String: AidokuRunner.Source] = [:]
        @Published var mangaCache: [MangaIdentifier: AidokuRunner.Manga] = [:]
        @Published var chapterCache: [ChapterIdentifier: AidokuRunner.Chapter] = [:]

        enum LoadingState {
            case idle  // more available to laod
            case loading  // currently loading more
            case complete  // nothing more to load
        }

        @Published var loadingState: LoadingState = .idle

        private var offset = 0
        private var historyData: [Int: [HistoryEntry]] = [:]
        private var loadTask: Task<Bool, Never>?
        private var historyReloadGeneration = 0

        private var searchQuery: String = ""
        private var searchTask: Task<Void, Never>?

        private var missingMangaQueue: [MangaIdentifier: Set<String>] = [:]  // [mangaKey: Set<chapterId>]
        private var mangaLoadTask: Task<Void, Never>?
        private let maxConcurrentLoads = 3

        private let batchSize = 100

        private var cancellables = Set<AnyCancellable>()

        init() {
            registerNotifications()
        }
    }
}

extension HistoryView.ViewModel {
    private func registerNotifications() {
        NotificationCenter.default.publisher(for: .updateHistory)
            .sink { [weak self] _ in
                // reset all cached history entries
                guard let self else { return }
                Task { @MainActor in
                    _ = await self.loadTask?.value
                    self.historyReloadGeneration += 1
                    self.loadTask = nil
                    self.filteredHistory = [:]
                    self.historyData = [:]
                    self.offset = 0
                    self.loadingState = .idle
                }
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .historyAdded)
            .sink { [weak self] output in
                // fetch new history entries
                guard
                    let self,
                    let chapters = output.object as? [ChapterIdentifier]
                else {
                    return
                }
                Task { @MainActor in
                    var refreshingDays = Set<Int>()
                    if chapters.count == 1, let chapterId = chapters.first {
                        // check if there's existing history to remove first
                        if
                            self.chapterCache[chapterId] != nil
                                || self.missingMangaQueue[chapterId.mangaIdentifier] != nil,
                            let day = self.removeStoredHistory(
                                chapterId: chapterId,
                                updateFilteredHistory: false
                            )
                        {
                            refreshingDays.insert(day)
                        }
                    }
                    await self.fetchNew(count: chapters.count, refreshingDays: refreshingDays)
                }
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .historyRemoved)
            .sink { [weak self] output in
                // remove history entries
                guard let self else { return }
                Task { @MainActor in
                    if let chapters = output.object as? [ChapterIdentifier] {
                        if chapters.count == 1, let chapterId = chapters.first {
                            self.removeStoredHistory(chapterId: chapterId)
                        } else if !chapters.isEmpty {
                            self.removeStoredHistory(chapterIds: Set(chapters))
                        }
                    } else if let mangaId = output.object as? MangaIdentifier {
                        self.removeStoredHistory(mangaId: mangaId)
                    }
                }
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .historySet)
            .sink { [weak self] output in
                // remove existing history entry and add new one
                guard
                    let self,
                    let item = output.object as? (chapterId: ChapterIdentifier, page: Int)
                else {
                    return
                }
                Task { @MainActor in
                    var refreshingDays = Set<Int>()
                    // a history entry might exist already, so remove it
                    if
                        self.chapterCache[item.chapterId] != nil
                            || self.missingMangaQueue[item.chapterId.mangaIdentifier] != nil,
                        let day = self.removeStoredHistory(
                            chapterId: item.chapterId,
                            updateFilteredHistory: false
                        )
                    {
                        refreshingDays.insert(day)
                    }
                    // add new chapter history to the top
                    await self.fetchNew(count: 1, refreshingDays: refreshingDays)
                }
            }
            .store(in: &cancellables)
    }
}

// MARK: Loading
extension HistoryView.ViewModel {
    // fetch a specified number of new history entries (that will be appended to the top)
    func fetchNew(count: Int, refreshingDays: Set<Int> = []) async {
        if let loadTask {
            _ = await loadTask.value
        }

        loadTask = Task.detached {
            // offset needs to be the number of items before today, in case of entries in the future
            let now = Date()
            let offset = await self.historyData.reduce(into: 0) { offset, section in
                switch section.key {
                    case ..<0: // future
                        offset += section.value.count
                    case 0: // today
                        offset += section.value.prefix(while: { $0.date >= now }).count
                    default: // past
                        break
                }
            }
            let newObjectCount = await self.processHistoryObjects(
                limit: count,
                offset: offset,
                refreshingDays: refreshingDays
            )
            await self.increaseOffset(by: newObjectCount)
            return false
        }
        _ = await loadTask?.value
    }

    // load more history entries (called when scrolling to the bottom)
    func loadMore() async {
        guard loadingState == .idle else { return }

        let generation = historyReloadGeneration
        loadingState = .loading

        if loadTask == nil {
            loadTask = Task.detached { [offset] in
                let newObjectCount = await self.processHistoryObjects(limit: self.batchSize, offset: offset)
                await self.increaseOffset(by: newObjectCount)
                return newObjectCount < self.batchSize // if less than the limit, we reached the end
            }
        }
        guard let loadTask else { return }
        let completed = await loadTask.value
        // A refresh may have reset pagination while this task was suspended.
        guard generation == historyReloadGeneration else { return }
        self.loadTask = nil

        loadingState = completed ? .complete : .idle
    }
}

// MARK: Searching
extension HistoryView.ViewModel {
    // start a new search task with an optional delay
    func search(query: String, delay: Bool) async {
        guard searchQuery != query else { return }
        searchTask?.cancel()
        searchTask = Task {
            if delay {
                try? await Task.sleep(nanoseconds: 500_000_000) // wait 0.5s
            }
            guard !Task.isCancelled else { return }
            searchQuery = query
            refilterHistory()
        }
    }

    // refilter all of the existing cached history entries
    private func refilterHistory() {
        for (index, existingSection) in filteredHistory {
            let newSection = HistorySection(
                daysAgo: existingSection.daysAgo,
                entries: filterDay(entries: historyData[existingSection.daysAgo] ?? [])
            )
            filteredHistory[index] = newSection
        }
    }
}

// MARK: Removing
extension HistoryView.ViewModel {
    // remove history linked to an entry
    // if all is true, removes all history for the associated manga
    func removeHistory(entry: HistoryEntry, all: Bool = false) async {
        if all {
            await HistoryManager.shared.removeHistory(mangaId: entry.chapterId.mangaIdentifier)
        } else {
            await HistoryManager.shared.removeHistory(chapterIds: [entry.chapterId])
        }
    }

    // removes all history
    func clearHistory() {
        Task {
            await CoreDataManager.shared.container.performBackgroundTask { context in
                CoreDataManager.shared.clearHistory(context: context)
                try? context.save()
            }
            filteredHistory = [:]
            historyData = [:]
            offset = 0
            loadingState = .idle
        }
    }

    // remove a cached history entry for a chapter
    @discardableResult
    private func removeStoredHistory(chapterId: ChapterIdentifier, updateFilteredHistory: Bool = true) -> Int? {
        for section in historyData {
            for (index, entry) in section.value.enumerated() where entry.chapterId == chapterId {
                historyData[section.key]?.remove(at: index)
                if updateFilteredHistory {
                    filteredHistory[section.key] = HistorySection(
                        daysAgo: section.key,
                        entries: filterDay(entries: historyData[section.key] ?? [])
                    )
                }
                offset -= 1
                return section.key
            }
        }
        return nil
    }

    // remove multiple cached history entries in a single pass
    private func removeStoredHistory(chapterIds: Set<ChapterIdentifier>) {
        var modifiedDays = Set<Int>()
        for (day, entries) in historyData {
            var updated = entries
            let oldCount = updated.count
            updated.removeAll { chapterIds.contains($0.chapterId) }
            let removedCount = oldCount - updated.count
            if removedCount > 0 {
                historyData[day] = updated
                offset -= removedCount
                modifiedDays.insert(day)
            }
        }
        for day in modifiedDays {
            filteredHistory[day] = HistorySection(
                daysAgo: day,
                entries: filterDay(entries: historyData[day] ?? [])
            )
        }
    }

    // remove all cached history entries for a manga
    private func removeStoredHistory(mangaId: MangaIdentifier) {
        var modifiedDays = Set<Int>()
        for (day, entries) in historyData {
            var updated = entries
            let oldCount = updated.count
            updated.removeAll { $0.chapterId.mangaIdentifier == mangaId }
            let removedCount = oldCount - updated.count
            if removedCount > 0 {
                historyData[day] = updated
                offset -= removedCount
                modifiedDays.insert(day)
            }
        }

        for day in modifiedDays {
            filteredHistory[day] = HistorySection(
                daysAgo: day,
                entries: filterDay(entries: historyData[day] ?? [])
            )
        }
    }
}

// MARK: Queue
extension HistoryView.ViewModel {
    private func startMissingMangaQueueIfNeeded() {
        if mangaLoadTask == nil || mangaLoadTask?.isCancelled == true {
            mangaLoadTask = Task { await self.processMissingMangaQueue() }
        }
    }

    // add a chapter (missing from coredata) to the queue for loading
    private func addToQueue(mangaId: MangaIdentifier, chapterKey: String) {
        if missingMangaQueue[mangaId] == nil {
            missingMangaQueue[mangaId] = []
        }
        missingMangaQueue[mangaId]?.insert(chapterKey)
    }

    // loader for manga/chapters missing from coredata
    private func processMissingMangaQueue() async {
        while !missingMangaQueue.isEmpty {
            let mangaIds = Array(missingMangaQueue.keys.prefix(maxConcurrentLoads))
            await withTaskGroup(of: Void.self) { group in
                for mangaId in mangaIds {
                    guard let chapterIds = missingMangaQueue[mangaId] else { continue }
                    group.addTask {
                        await self.loadMangaAndChapters(mangaId: mangaId, chapterIds: chapterIds)
                    }
                }
                await group.waitForAll()
            }
            // remove processed manga from queue
            for mangaId in mangaIds {
                missingMangaQueue.removeValue(forKey: mangaId)
            }
        }
        mangaLoadTask = nil
    }

    // load manga and chapter data from source into cache
    private func loadMangaAndChapters(mangaId: MangaIdentifier, chapterIds: Set<String>) async {
        var source = sourceCache[mangaId.sourceKey]
        if source == nil {
            source = await SourceManager.shared.source(for: mangaId.sourceKey)
            sourceCache[mangaId.sourceKey] = source
        }
        guard let source else { return }

        let tempManga = AidokuRunner.Manga(sourceKey: mangaId.sourceKey, key: mangaId.mangaKey, title: "")
        let needsManga = mangaCache[mangaId] == nil

        if let newManga = try? await source.getMangaUpdate(
            manga: tempManga,
            needsDetails: needsManga,
            needsChapters: true
        ) {
            await MainActor.run {
                if needsManga {
                    self.mangaCache[mangaId] = newManga
                }
                if let chapters = newManga.chapters {
                    for chapter in chapters where chapterIds.contains(chapter.key) {
                        let key = ChapterIdentifier(sourceKey: mangaId.sourceKey, mangaKey: mangaId.mangaKey, chapterKey: chapter.key)
                        self.chapterCache[key] = chapter
                    }
                }
            }
        }
    }
}

// MARK: Processing
extension HistoryView.ViewModel {
    private struct HistoryInfo {
        let chapterId: ChapterIdentifier
        let dateRead: Date?
        let progress: Int16
        let total: Int16
        let completed: Bool
    }

    // fetch history objects from core data and process them into history entries
    // returns the number of history objects found (if less than limit then the end was reached)
    private nonisolated func processHistoryObjects(
        limit: Int,
        offset: Int,
        refreshingDays: Set<Int> = []
    ) async -> Int {
        let batchResult: (
            historyItems: [HistoryInfo],
            mangaItems: [MangaIdentifier: AidokuRunner.Manga],
            chapterItems: [ChapterIdentifier: AidokuRunner.Chapter]
        ) = await CoreDataManager.shared.container.performBackgroundTask { @Sendable context in
            let objects = CoreDataManager.shared.getRecentHistory(limit: limit, offset: offset, context: context)
            guard !objects.isEmpty else { return ([], [:], [:]) }

            var historyItems: [HistoryInfo] = []
            historyItems.reserveCapacity(objects.count)
            var mangaItems: [MangaIdentifier: AidokuRunner.Manga] = [:]
            var chapterItems: [ChapterIdentifier: AidokuRunner.Chapter] = [:]
            var missingMangaBySource: [String: Set<String>] = [:]
            var missingChaptersByManga: [MangaIdentifier: Set<String>] = [:]

            for obj in objects {
                let chapterId = ChapterIdentifier(sourceKey: obj.sourceId, mangaKey: obj.mangaId, chapterKey: obj.chapterId)
                let mangaId = chapterId.mangaIdentifier
                historyItems.append(HistoryInfo(
                    chapterId: chapterId,
                    dateRead: obj.dateRead,
                    progress: obj.progress,
                    total: obj.total,
                    completed: obj.completed
                ))

                if let chapterObj = obj.chapter,
                   chapterObj.sourceId == chapterId.sourceKey,
                   chapterObj.mangaId == chapterId.mangaKey,
                   chapterObj.id == chapterId.chapterKey
                {
                    if chapterItems[chapterId] == nil {
                        chapterItems[chapterId] = chapterObj.toNewChapter()
                    }
                    if let mangaObj = chapterObj.manga,
                       mangaObj.sourceId == mangaId.sourceKey,
                       mangaObj.id == mangaId.mangaKey
                    {
                        if mangaItems[mangaId] == nil {
                            mangaItems[mangaId] = mangaObj.toNewManga()
                        }
                    } else if mangaItems[mangaId] == nil {
                        missingMangaBySource[mangaId.sourceKey, default: []].insert(mangaId.mangaKey)
                    }
                } else {
                    if chapterItems[chapterId] == nil {
                        missingChaptersByManga[mangaId, default: []].insert(chapterId.chapterKey)
                    }
                    if mangaItems[mangaId] == nil {
                        missingMangaBySource[mangaId.sourceKey, default: []].insert(mangaId.mangaKey)
                    }
                }
            }

            // Batch-fetch any unlinked MangaObjects (grouped by sourceId)
            for (sourceKey, mangaKeys) in missingMangaBySource {
                let uncachedKeys = mangaKeys.filter { mangaItems[.init(sourceKey: sourceKey, mangaKey: $0)] == nil }
                guard !uncachedKeys.isEmpty else { continue }
                let request = MangaObject.fetchRequest()
                request.predicate = NSPredicate(format: "sourceId == %@ AND id IN %@", sourceKey, Array(uncachedKeys))
                for mangaObj in (try? context.fetch(request)) ?? [] {
                    let id = mangaObj.identifier
                    if mangaItems[id] == nil {
                        mangaItems[id] = mangaObj.toNewManga()
                    }
                }
            }

            // Batch-fetch any unlinked ChapterObjects (grouped by manga)
            for (mangaId, chapterKeys) in missingChaptersByManga {
                let request = ChapterObject.fetchRequest()
                request.predicate = NSPredicate(
                    format: "sourceId == %@ AND mangaId == %@ AND id IN %@",
                    mangaId.sourceKey, mangaId.mangaKey, Array(chapterKeys)
                )
                for chapterObj in (try? context.fetch(request)) ?? [] {
                    let id = chapterObj.identifier
                    if chapterItems[id] == nil {
                        chapterItems[id] = chapterObj.toNewChapter()
                    }
                }
            }

            return (historyItems, mangaItems, chapterItems)
        }

        let historyObj = batchResult.historyItems
        let newMangaCacheItems = batchResult.mangaItems
        let newChapterCacheItems = batchResult.chapterItems

        let calendar = Calendar.autoupdatingCurrent
        let endOfDay = Date.endOfDay()
        let startOfDay = Date.startOfDay()

        var entriesByDay: [Int: [HistoryEntry]] = [:]
        var sourceKeys: Set<String> = []
        var missingItems: [(MangaIdentifier, String)] = []

        for obj in historyObj {
            let readDate = obj.dateRead ?? Date.distantPast
            let endDate = readDate > endOfDay ? startOfDay : endOfDay
            let days = calendar.dateComponents(
                [.day],
                from: readDate,
                to: endDate
            ).day ?? 0

            let chapterId = obj.chapterId
            let mangaId = chapterId.mangaIdentifier

            if newMangaCacheItems[mangaId] == nil || newChapterCacheItems[chapterId] == nil {
                missingItems.append((mangaId, chapterId.chapterKey))
            }

            sourceKeys.insert(chapterId.sourceKey)

            let newEntry = HistoryEntry(
                chapterId: chapterId,
                date: readDate,
                currentPage: obj.completed ? -1 : Int(obj.progress),
                totalPages: Int(obj.total)
            )
            entriesByDay[days, default: []].append(newEntry)
        }

        var fetchedSources: [String: AidokuRunner.Source] = [:]
        for sourceKey in sourceKeys {
            if let source = await SourceManager.shared.source(for: sourceKey) {
                fetchedSources[sourceKey] = source
            }
        }

        await MainActor.run { [fetchedSources, missingItems, entriesByDay] in
            for (sourceKey, source) in fetchedSources {
                sourceCache[sourceKey] = source
            }
            for (key, manga) in newMangaCacheItems {
                mangaCache[key] = manga
            }
            for (key, chapter) in newChapterCacheItems {
                chapterCache[key] = chapter
            }
            for (mangaId, chapterKey) in missingItems {
                addToQueue(mangaId: mangaId, chapterKey: chapterKey)
            }
            startMissingMangaQueueIfNeeded()

            var modifiedDays = refreshingDays
            for (day, newEntries) in entriesByDay {
                historyData[day, default: []].append(contentsOf: newEntries)
                modifiedDays.insert(day)
            }

            // re-sort in case we appended "new" history at the bottom, and update filtered sections once
            for day in modifiedDays {
                historyData[day]?.sort { $0.date > $1.date }
                filteredHistory[day] = HistorySection(
                    daysAgo: day,
                    entries: filterDay(entries: historyData[day] ?? [])
                )
            }
        }

        return historyObj.count
    }

    // filter a day's worth of history entries based on the search query
    // also deduplicates entries by manga, only showing the most recent entry for each manga (with additional count)
    private func filterDay(entries: [HistoryEntry]) -> [HistoryEntry] {
        var newEntries: [HistoryEntry] = []
        newEntries.reserveCapacity(entries.count)

        var counts: [MangaIdentifier: Int] = Dictionary(minimumCapacity: entries.count)
        let query = searchQuery.isEmpty ? nil : searchQuery.lowercased()

        for entry in entries {
            let mangaId = entry.chapterId.mangaIdentifier
            if let existingCount = counts[mangaId] {
                counts[mangaId] = existingCount + 1
                continue
            }
            if let query {
                let manga = mangaCache[mangaId]
                if let manga, manga.title.lowercased().contains(query) {
                    newEntries.append(entry)
                }
            } else {
                newEntries.append(entry)
            }
            counts[mangaId] = 0
        }

        for (i, entry) in newEntries.enumerated() {
            if let additionalCount = counts[entry.chapterId.mangaIdentifier], additionalCount > 0 {
                newEntries[i].additionalEntryCount = additionalCount
            } else {
                newEntries[i].additionalEntryCount = nil
            }
        }

        return newEntries
    }
}

// MARK: Setters
extension HistoryView.ViewModel {
    private func increaseOffset(by value: Int) {
        offset += value
    }

    private func addMangaCacheItems(_ newItems: [MangaIdentifier: AidokuRunner.Manga]) {
        for (key, manga) in newItems {
            mangaCache[key] = manga
        }
    }

    private func addChapterCacheItems(_ newItems: [ChapterIdentifier: AidokuRunner.Chapter]) {
        for (key, chapter) in newItems {
            chapterCache[key] = chapter
        }
    }

    private func setHistoryData(_ newHistoryData: [Int: [HistoryEntry]]) {
        historyData = newHistoryData
    }

    private func setFilteredHistory(_ newFilteredHistory: [Int: HistorySection]) {
        filteredHistory = newFilteredHistory
    }
}
