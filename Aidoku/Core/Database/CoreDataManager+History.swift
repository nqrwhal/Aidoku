//
//  CoreDataManager+History.swift
//  Aidoku (iOS)
//
//  Created by Skitty on 8/14/22.
//

import CoreData

extension CoreDataManager {
    /// Remove all history objects.
    func clearHistory(context: NSManagedObjectContext) {
        clear(request: HistoryObject.fetchRequest(), context: context)
    }

    /// Remove all history objects from manga not in library
    func clearHistoryExcludingLibrary(context: NSManagedObjectContext) {
        let request = HistoryObject.fetchRequest()

        var mangaIdsBySource: [String: [String]] = [:]
        for mangaObj in self.getLibraryManga(context: context) {
            guard
                let mangaId = mangaObj.manga?.id,
                let sourceId = mangaObj.manga?.sourceId
            else {
                continue
            }
            mangaIdsBySource[sourceId, default: []].append(mangaId)
        }

        let excludePredicate: NSPredicate
        if mangaIdsBySource.isEmpty {
            // if nothing in library, don't exclude anything
            excludePredicate = NSPredicate(value: true)
        } else {
            let sourcePredicates = mangaIdsBySource.map { sourceId, mangaIds in
                NSPredicate(format: "sourceId == %@ AND mangaId IN %@", sourceId, mangaIds)
            }
            let orPredicate = NSCompoundPredicate(orPredicateWithSubpredicates: sourcePredicates)
            excludePredicate = NSCompoundPredicate(notPredicateWithSubpredicate: orPredicate)
        }

        request.predicate = excludePredicate
        clear(request: request, context: context)
    }

    /// Gets all history objects.
    func getHistory(context: NSManagedObjectContext) -> [HistoryObject] {
        (try? context.fetch(HistoryObject.fetchRequest())) ?? []
    }

    /// Get history objects for a source.
    func getHistory(
        sourceKey: String,
        context: NSManagedObjectContext
    ) -> [HistoryObject] {
        let request = HistoryObject.fetchRequest()
        request.predicate = NSPredicate(format: "sourceId == %@", sourceKey)
        return (try? context.fetch(request)) ?? []
    }

    /// Get a particular history object.
    func getHistory(
        chapterId: ChapterIdentifier,
        context: NSManagedObjectContext
    ) -> HistoryObject? {
        let request = HistoryObject.fetchRequest()
        request.predicate = NSPredicate(
            format: "chapterId == %@ AND mangaId == %@ AND sourceId == %@",
            chapterId.chapterKey, chapterId.mangaKey, chapterId.sourceKey
        )
        request.fetchLimit = 1
        return (try? context.fetch(request))?.first
    }

    /// Gets sorted history objects.
    func getRecentHistory(limit: Int, offset: Int, context: NSManagedObjectContext) -> [HistoryObject] {
        let request = HistoryObject.fetchRequest()
        request.sortDescriptors = [
            NSSortDescriptor(key: "dateRead", ascending: false),
            NSSortDescriptor(key: "chapter.chapter", ascending: false)
        ]
        request.relationshipKeyPathsForPrefetching = ["chapter", "chapter.manga"]
        request.fetchLimit = limit
        request.fetchOffset = offset
        return (try? context.fetch(request)) ?? []
    }

    /// Check if history exists for a chapter.
    func hasHistory(
        chapterId: ChapterIdentifier,
        context: NSManagedObjectContext
    ) -> Bool {
        let request = HistoryObject.fetchRequest()
        request.predicate = NSPredicate(
            format: "chapterId == %@ AND mangaId == %@ AND sourceId == %@",
            chapterId.chapterKey, chapterId.mangaKey, chapterId.sourceKey
        )
        request.fetchLimit = 1
        return (try? context.count(for: request)) ?? 0 > 0
    }

    /// Check if history exists for a manga.
    func hasHistory(
        mangaId: MangaIdentifier,
        context: NSManagedObjectContext
    ) -> Bool {
        let request = HistoryObject.fetchRequest()
        request.predicate = NSPredicate(
            format: "mangaId == %@ AND sourceId == %@",
            mangaId.mangaKey, mangaId.sourceKey
        )
        request.fetchLimit = 1
        return (try? context.count(for: request)) ?? 0 > 0
    }

    /// Returns the set of all manga identifiers that have at least one history entry.
    func getStartedMangaIds(context: NSManagedObjectContext) -> Set<MangaIdentifier> {
        let request = NSFetchRequest<NSDictionary>(entityName: "History")
        request.resultType = .dictionaryResultType
        request.returnsDistinctResults = true
        request.propertiesToFetch = ["sourceId", "mangaId"]
        guard let rows = try? context.fetch(request) else { return [] }
        var ids = Set<MangaIdentifier>(minimumCapacity: rows.count)
        for row in rows {
            if let sourceId = row["sourceId"] as? String, let mangaId = row["mangaId"] as? String {
                ids.insert(MangaIdentifier(sourceKey: sourceId, mangaKey: mangaId))
            }
        }
        return ids
    }

    /// Removes history for manga.
    func removeHistory(mangaId: MangaIdentifier, context: NSManagedObjectContext) {
        let history = getHistoryForManga(mangaId: mangaId, context: context)
        for item in history {
            context.delete(item)
        }
    }

    func removeHistory(chapterIds: [ChapterIdentifier]) async {
        guard !chapterIds.isEmpty else { return }
        await container.performBackgroundTask { context in
            do {
                if chapterIds.count == 1, let chapterId = chapterIds.first {
                    if let object = self.getHistory(chapterId: chapterId, context: context) {
                        context.delete(object)
                    }
                } else {
                    var keysByManga: [MangaIdentifier: [String]] = [:]
                    for chapterId in chapterIds {
                        keysByManga[chapterId.mangaIdentifier, default: []].append(chapterId.chapterKey)
                    }
                    let chunkSize = 500
                    for (mangaId, chapterKeys) in keysByManga {
                        for start in stride(from: 0, to: chapterKeys.count, by: chunkSize) {
                            let chunk = Array(chapterKeys[start..<min(start + chunkSize, chapterKeys.count)])
                            let request = HistoryObject.fetchRequest()
                            request.predicate = NSPredicate(
                                format: "sourceId == %@ AND mangaId == %@ AND chapterId IN %@",
                                mangaId.sourceKey, mangaId.mangaKey, chunk
                            )
                            for object in (try? context.fetch(request)) ?? [] {
                                context.delete(object)
                            }
                        }
                    }
                }
                try context.save()
            } catch {
                LogManager.logger.error("CoreDataManager.removeHistory(sourceId:mangaId:chapterIds:): \(error.localizedDescription)")
            }
        }
    }

    func getOrCreateHistory(
        chapterId: ChapterIdentifier,
        context: NSManagedObjectContext
    ) -> HistoryObject {
        if let historyObject = getHistory(
            chapterId: chapterId,
            context: context
        ) {
            return historyObject
        }
        let historyObject = HistoryObject(context: context)
        historyObject.sourceId = chapterId.sourceKey
        historyObject.mangaId = chapterId.mangaKey
        historyObject.chapterId = chapterId.chapterKey
        if let chapterObject = self.getChapter(chapterId: chapterId, context: context) {
            historyObject.chapter = chapterObject
        }
        return historyObject
    }

    /// Get history objects for a manga.
    func getHistoryForManga(
        mangaId: MangaIdentifier,
        context: NSManagedObjectContext
    ) -> [HistoryObject] {
        let request = HistoryObject.fetchRequest()
        request.predicate = NSPredicate(
            format: "mangaId == %@ AND sourceId == %@",
            mangaId.mangaKey, mangaId.sourceKey
        )
        return (try? context.fetch(request)) ?? []
    }

    // format: [chapterId: (page (-1 if completed), read date)]
    func getReadingHistory(mangaId: MangaIdentifier) async -> [String: (page: Int, date: Int)] {
        await container.performBackgroundTask { context in
            self.getReadingHistory(mangaId: mangaId, context: context)
        }
    }

    func getReadingHistory(
        mangaId: MangaIdentifier,
        context: NSManagedObjectContext
    ) -> [String: (page: Int, date: Int)] {
        let objects = self.getHistoryForManga(mangaId: mangaId, context: context)

        var needsSave = false
        var historyDict: [String: (page: Int, date: Int)] = Dictionary(minimumCapacity: objects.count)
        var unlinked: [HistoryObject] = []

        let inLibrary = self.hasLibraryManga(mangaId: mangaId, context: context)

        for history in objects {
            // remove duplicate read history objects for the same chapter
            if historyDict[history.chapterId] != nil {
                needsSave = true
                context.delete(history)
                continue
            }
            if inLibrary && history.chapter == nil {
                unlinked.append(history)
            }
            historyDict[history.chapterId] = (
                history.completed ? -1 : Int(history.progress),
                Int(history.dateRead?.timeIntervalSince1970 ?? -1)
            )
        }

        // batch-link any unlinked history entries to their chapters in 1 query per 500 items
        if !unlinked.isEmpty {
            var chaptersById: [String: ChapterObject] = [:]
            let unlinkedIds = unlinked.map(\.chapterId)
            let chunkSize = 500
            for start in stride(from: 0, to: unlinkedIds.count, by: chunkSize) {
                let chunk = Array(unlinkedIds[start..<min(start + chunkSize, unlinkedIds.count)])
                let request = ChapterObject.fetchRequest()
                request.predicate = NSPredicate(
                    format: "sourceId == %@ AND mangaId == %@ AND id IN %@",
                    mangaId.sourceKey, mangaId.mangaKey, chunk
                )
                for chapter in (try? context.fetch(request)) ?? [] where chaptersById[chapter.id] == nil {
                    chaptersById[chapter.id] = chapter
                }
            }
            for history in unlinked {
                if let chapter = chaptersById[history.chapterId] {
                    history.chapter = chapter
                    needsSave = true
                }
            }
        }

        if needsSave {
            try? context.save()
        }

        return historyDict
    }

    @MainActor
    func getProgress(chapterId: ChapterIdentifier) -> (completed: Bool, progress: Int?) {
        getProgress(chapterId: chapterId, context: context)
    }

    /// Get current completion status and page progress for chapter
    func getProgress(
        chapterId: ChapterIdentifier,
        context: NSManagedObjectContext
    ) -> (completed: Bool, progress: Int?) {
        let historyObject = getHistory(chapterId: chapterId, context: context)
        return (historyObject?.completed ?? false, (historyObject?.progress).flatMap(Int.init))
    }

    /// Set page progress for a chapter and creates a history object if it doesn't already exist.
    func setProgress(
        _ progress: Int,
        chapterId: ChapterIdentifier,
        totalPages: Int? = nil,
        scrollPosition: Double? = nil,
        dateRead: Date? = nil,
        completed: Bool? = nil,
        context: NSManagedObjectContext
    ) {
        let historyObject = self.getOrCreateHistory(
            chapterId: chapterId,
            context: context
        )
        historyObject.progress = Int16(progress)
        historyObject.dateRead = dateRead ?? Date()
        if let totalPages {
            historyObject.total = Int16(totalPages)
        }
        if let scrollPosition {
            historyObject.scrollPosition = NSNumber(value: scrollPosition)
        }
        if let completed {
            historyObject.completed = completed
        }
    }

    /// Marks chapters as completed.
    @discardableResult
    func setCompleted(
        chapterIds: [ChapterIdentifier],
        date: Date = Date(),
        context: NSManagedObjectContext
    ) -> Bool {
        guard !chapterIds.isEmpty else { return false }

        if chapterIds.count == 1, let chapterId = chapterIds.first {
            let historyObject = self.getOrCreateHistory(
                chapterId: chapterId,
                context: context
            )
            guard !historyObject.completed else { return false }
            historyObject.completed = true
            historyObject.dateRead = date
            return true
        }

        var keysByManga: [MangaIdentifier: [String]] = [:]
        var seen = Set<ChapterIdentifier>(minimumCapacity: chapterIds.count)
        for chapterId in chapterIds where seen.insert(chapterId).inserted {
            keysByManga[chapterId.mangaIdentifier, default: []].append(chapterId.chapterKey)
        }

        var success = false
        let chunkSize = 500
        for (mangaId, chapterKeys) in keysByManga {
            var existingByChapterId: [String: HistoryObject] = Dictionary(minimumCapacity: chapterKeys.count)
            for start in stride(from: 0, to: chapterKeys.count, by: chunkSize) {
                let chunk = Array(chapterKeys[start..<min(start + chunkSize, chapterKeys.count)])
                let request = HistoryObject.fetchRequest()
                request.predicate = NSPredicate(
                    format: "sourceId == %@ AND mangaId == %@ AND chapterId IN %@",
                    mangaId.sourceKey, mangaId.mangaKey, chunk
                )
                for history in (try? context.fetch(request)) ?? [] where existingByChapterId[history.chapterId] == nil {
                    existingByChapterId[history.chapterId] = history
                }
            }

            var missingKeys: [String] = []
            for key in chapterKeys {
                if let history = existingByChapterId[key] {
                    guard !history.completed else { continue }
                    history.completed = true
                    history.dateRead = date
                    success = true
                } else {
                    missingKeys.append(key)
                }
            }

            if !missingKeys.isEmpty {
                var chaptersById: [String: ChapterObject] = [:]
                for start in stride(from: 0, to: missingKeys.count, by: chunkSize) {
                    let chunk = Array(missingKeys[start..<min(start + chunkSize, missingKeys.count)])
                    let request = ChapterObject.fetchRequest()
                    request.predicate = NSPredicate(
                        format: "sourceId == %@ AND mangaId == %@ AND id IN %@",
                        mangaId.sourceKey, mangaId.mangaKey, chunk
                    )
                    for chapter in (try? context.fetch(request)) ?? [] where chaptersById[chapter.id] == nil {
                        chaptersById[chapter.id] = chapter
                    }
                }
                for key in missingKeys {
                    let historyObject = HistoryObject(context: context)
                    historyObject.sourceId = mangaId.sourceKey
                    historyObject.mangaId = mangaId.mangaKey
                    historyObject.chapterId = key
                    historyObject.chapter = chaptersById[key]
                    historyObject.completed = true
                    historyObject.dateRead = date
                    success = true
                }
            }
        }
        return success
    }

    /// Check if history exists for a manga.
    func getEarliestReadDate(mangaId: MangaIdentifier, context: NSManagedObjectContext) -> Date? {
        let request = HistoryObject.fetchRequest()
        request.predicate = NSPredicate(
            format: "mangaId == %@ AND sourceId == %@ AND completed == true",
            mangaId.mangaKey, mangaId.sourceKey
        )
        request.fetchLimit = 1
        request.sortDescriptors = [NSSortDescriptor(key: "dateRead", ascending: true)]
        let result = (try? context.fetch(request))?.first
        return result?.dateRead
    }

    /// Get the highest read number (chapter or volume) based on forced mode for a manga.
    func getHighestReadNumber(
        mangaId: MangaIdentifier,
        context: NSManagedObjectContext
    ) -> Float? {
        let request = HistoryObject.fetchRequest()
        request.predicate = NSPredicate(
            format: "mangaId == %@ AND sourceId == %@ AND completed == true",
            mangaId.mangaKey, mangaId.sourceKey
        )
        request.fetchLimit = 1

        let key = "Manga.chapterDisplayMode.\(mangaId.description)"
        let displayMode: ChapterTitleDisplayMode = if mangaId.sourceKey.hasPrefix(KomgaSourceRunner.sourceKeyPrefix) {
            UserDefaults.standard.bool(forKey: "\(mangaId.sourceKey).useChapters") ? .chapter : .volume
        } else {
            .init(rawValue: UserDefaults.standard.integer(forKey: key)) ?? .default
        }
        switch displayMode {
            case .default:
                // Default mode: return highest chapter number
                request.sortDescriptors = [NSSortDescriptor(key: "chapter.chapter", ascending: false)]
                let result = (try? context.fetch(request))?.first
                return result?.chapter?.chapter?.floatValue
            case .chapter:
                // Forced chapter mode: return highest chapter number, fallback to volume as chapter
                request.sortDescriptors = [NSSortDescriptor(key: "chapter.chapter", ascending: false)]
                let result = (try? context.fetch(request))?.first
                if let chapter = result?.chapter?.chapter?.floatValue, chapter > 0 {
                    return chapter
                } else if let volume = result?.chapter?.volume?.floatValue {
                    return volume // Use volume number as chapter
                }
            case .volume:
                // Forced volume mode: return highest volume number, fallback to chapter as volume
                request.sortDescriptors = [NSSortDescriptor(key: "chapter.volume", ascending: false)]
                let result = (try? context.fetch(request))?.first
                if let volume = result?.chapter?.volume?.floatValue, volume > 0 {
                    return volume
                } else if let chapter = result?.chapter?.chapter?.floatValue {
                    return chapter // Use chapter number as volume
                }
        }

        return nil
    }
}
