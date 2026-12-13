//
//  CoreDataManager+Chapter.swift
//  Aidoku (iOS)
//
//  Created by Skitty on 8/13/22.
//

import CoreData
import AidokuRunner

extension CoreDataManager {
    /// Remove all chapter objects.
    func clearChapters(context: NSManagedObjectContext) {
        clear(request: ChapterObject.fetchRequest(), context: context)
    }

    /// Gets all chapter objects.
    func getChapters(context: NSManagedObjectContext) -> [ChapterObject] {
        (try? context.fetch(ChapterObject.fetchRequest())) ?? []
    }

    /// Gets all chapter objects for a source.
    func getChapters(sourceKey: String, context: NSManagedObjectContext) -> [ChapterObject] {
        let request = ChapterObject.fetchRequest()
        request.predicate = NSPredicate(format: "sourceId == %@", sourceKey)
        return (try? context.fetch(request)) ?? []
    }

    /// Get a particular chapter object.
    func getChapter(chapterId: ChapterIdentifier, context: NSManagedObjectContext) -> ChapterObject? {
        let request = ChapterObject.fetchRequest()
        request.predicate = NSPredicate(
            format: "id == %@ AND mangaId == %@ AND sourceId == %@ ",
            chapterId.chapterKey, chapterId.mangaKey, chapterId.sourceKey
        )
        request.fetchLimit = 1
        return (try? context.fetch(request))?.first
    }

    /// Get the chapter objects for a manga.
    func getChapters(mangaId: MangaIdentifier, context: NSManagedObjectContext) -> [ChapterObject] {
        let request = ChapterObject.fetchRequest()
        request.predicate = NSPredicate(
            format: "mangaId == %@ AND sourceId == %@",
            mangaId.mangaKey, mangaId.sourceKey
        )
        request.sortDescriptors = [NSSortDescriptor(key: "sourceOrder", ascending: true)]
        return (try? context.fetch(request)) ?? []
    }

    func getChapters(mangaId: MangaIdentifier) async -> [Chapter] {
        await container.performBackgroundTask { context in
            let objects = self.getChapters(mangaId: mangaId, context: context)
            return objects.map { $0.toChapter() }
        }
    }

    /// Create a chapter object.
    @discardableResult
    func createChapter(
        _ chapter: AidokuRunner.Chapter,
        mangaId: MangaIdentifier,
        sourceOrder: Int,
        mangaObject: MangaObject? = nil,
        historyObject: HistoryObject? = nil,
        skipHistoryLookup: Bool = false,
        context: NSManagedObjectContext
    ) -> ChapterObject? {
        guard let mangaObject = mangaObject ?? getManga(
            mangaId: mangaId,
            context: context
        ) else {
            return nil
        }
        let object = ChapterObject(context: context)
        object.load(
            from: chapter,
            mangaId: mangaId,
            sourceOrder: sourceOrder
        )
        object.manga = mangaObject
        if skipHistoryLookup {
            object.history = historyObject
        } else {
            object.history = historyObject ?? getHistory(
                chapterId: .init(
                    sourceKey: mangaId.sourceKey,
                    mangaKey: mangaId.mangaKey,
                    chapterKey: chapter.id
                ),
                context: context
            )
        }
        return object
    }

    /// Check if a chapter exists in the data store.
    func hasChapter(chapterId: ChapterIdentifier, context: NSManagedObjectContext) -> Bool {
        let request = ChapterObject.fetchRequest()
        request.predicate = NSPredicate(
            format: "id == %@ AND mangaId == %@ AND sourceId == %@ ",
            chapterId.chapterKey, chapterId.mangaKey, chapterId.sourceKey
        )
        request.fetchLimit = 1
        return (try? context.count(for: request)) ?? 0 > 0
    }

    /// Removes chapters for manga.
    func removeChapters(mangaId: MangaIdentifier, context: NSManagedObjectContext) {
        let chapters = getChapters(mangaId: mangaId, context: context)
        for chapter in chapters where chapter.fileInfo == nil {
            context.delete(chapter)
        }
    }

    /// Set a list of chapters for a manga.
    /// - Returns: New created chapters
    @discardableResult
    func setChapters(
        _ chapters: [AidokuRunner.Chapter],
        mangaId: MangaIdentifier,
        context: NSManagedObjectContext
    ) -> [ChapterObject] {
        guard let manga = getManga(mangaId: mangaId, context: context) else { return [] }

        var incomingById: [String: (offset: Int, chapter: AidokuRunner.Chapter)] = Dictionary(minimumCapacity: chapters.count)
        for (offset, chapter) in chapters.enumerated() where incomingById[chapter.id] == nil {
            incomingById[chapter.id] = (offset, chapter)
        }

        // update existing chapter objects in O(N)
        let chapterObjects = getChapters(mangaId: mangaId, context: context)
        var seenExistingIds = Set<String>(minimumCapacity: chapterObjects.count)
        var keptIds = Set<String>(minimumCapacity: chapterObjects.count)
        for object in chapterObjects {
            if let newChapter = incomingById[object.id] {
                if !seenExistingIds.insert(object.id).inserted {
                    context.delete(object) // remove duplicates
                    continue
                }
                let becameUnlocked = object.locked && !newChapter.chapter.locked
                if becameUnlocked {
                    context.delete(object) // treat unlocked chapters as new ones
                } else {
                    object.load(
                        from: newChapter.chapter,
                        mangaId: mangaId,
                        sourceOrder: newChapter.offset
                    )
                    if object.manga !== manga {
                        object.manga = manga
                    }
                    keptIds.insert(object.id)
                }
            } else {
                context.delete(object)
            }
        }

        // collect new (or newly unlocked) chapters in original order
        var chaptersToCreate: [(offset: Int, chapter: AidokuRunner.Chapter)] = []
        var createdIds = keptIds
        for (offset, chapter) in chapters.enumerated() where createdIds.insert(chapter.id).inserted {
            chaptersToCreate.append((offset, chapter))
        }
        guard !chaptersToCreate.isEmpty else { return [] }

        // batch-fetch matching history objects instead of 1 query per new chapter
        var historyByChapterId: [String: HistoryObject] = [:]
        if chaptersToCreate.count == 1, let only = chaptersToCreate.first {
            let chapterId = ChapterIdentifier(
                sourceKey: mangaId.sourceKey,
                mangaKey: mangaId.mangaKey,
                chapterKey: only.chapter.id
            )
            if let history = getHistory(chapterId: chapterId, context: context) {
                historyByChapterId[only.chapter.id] = history
            }
        } else {
            let ids = chaptersToCreate.map(\.chapter.id)
            let chunkSize = 500
            for start in stride(from: 0, to: ids.count, by: chunkSize) {
                let chunk = Array(ids[start..<min(start + chunkSize, ids.count)])
                let request = HistoryObject.fetchRequest()
                request.predicate = NSPredicate(
                    format: "sourceId == %@ AND mangaId == %@ AND chapterId IN %@",
                    mangaId.sourceKey, mangaId.mangaKey, chunk
                )
                for history in (try? context.fetch(request)) ?? [] where historyByChapterId[history.chapterId] == nil {
                    historyByChapterId[history.chapterId] = history
                }
            }
        }

        // create new chapter objects
        var newChaptersCreated: [ChapterObject] = []
        newChaptersCreated.reserveCapacity(chaptersToCreate.count)
        for (offset, chapter) in chaptersToCreate {
            if let chapterObject = createChapter(
                chapter,
                mangaId: mangaId,
                sourceOrder: offset,
                mangaObject: manga,
                historyObject: historyByChapterId[chapter.id],
                skipHistoryLookup: true,
                context: context
            ) {
                newChaptersCreated.append(chapterObject)
            }
        }
        return newChaptersCreated
    }

    /// Get the number of unread chapters for a manga.
    func unreadCount(
        mangaId: MangaIdentifier,
        lang: String?,
        scanlators: [String]?,
        context: NSManagedObjectContext
    ) -> Int {
        let scanlators: [String]? = if scanlators?.isEmpty ?? true {
            nil
        } else {
            scanlators
        }
        let request = ChapterObject.fetchRequest()
        if let scanlators, let lang {
            request.predicate = NSPredicate(
                format: """
                sourceId == %@
                AND mangaId == %@
                AND lang == %@
                AND ((scanlator IN %@) OR (scanlator == nil AND %@ CONTAINS ''))
                AND (history == nil OR history.completed == false)
                AND locked == false
                """,
                mangaId.sourceKey, mangaId.mangaKey, lang, scanlators, scanlators
            )
        } else if let scanlators {
            request.predicate = NSPredicate(
                format: """
                sourceId == %@
                AND mangaId == %@
                AND ((scanlator IN %@) OR (scanlator == nil AND %@ CONTAINS ''))
                AND (history == nil OR history.completed == false)
                AND locked == false
                """,
                mangaId.sourceKey, mangaId.mangaKey, scanlators, scanlators
            )
        } else if let lang {
            request.predicate = NSPredicate(
                format: """
                sourceId == %@
                AND mangaId == %@
                AND lang == %@
                AND (history == nil OR history.completed == false)
                AND locked == false
                """,
                mangaId.sourceKey, mangaId.mangaKey, lang
            )
        } else {
            request.predicate = NSPredicate(
                format: """
                sourceId == %@
                AND mangaId == %@
                AND (history == nil OR history.completed == false)
                AND locked == false
                """,
                mangaId.sourceKey, mangaId.mangaKey
            )
        }
        return (try? context.count(for: request)) ?? 0
    }

    /// Batch-compute unread chapter counts for a set of manga using a single grouped query.
    func unreadCounts(
        for mangaIds: [MangaIdentifier],
        filtersByManga: [MangaIdentifier: (lang: String?, scanlators: [String]?)]? = nil,
        context: NSManagedObjectContext
    ) -> [MangaIdentifier: Int] {
        guard !mangaIds.isEmpty else { return [:] }

        let targetSet = Set(mangaIds)

        // Small batches are faster with indexed per-manga count queries than grouping all chapters.
        if targetSet.count <= 5 {
            var counts: [MangaIdentifier: Int] = Dictionary(minimumCapacity: targetSet.count)
            for mangaId in targetSet {
                let filters: (lang: String?, scanlators: [String]?)
                if let provided = filtersByManga?[mangaId] {
                    filters = provided
                } else {
                    let fetched = getMangaChapterFilters(mangaId: mangaId, context: context)
                    filters = (fetched.language, fetched.scanlators)
                }
                counts[mangaId] = unreadCount(
                    mangaId: mangaId,
                    lang: filters.lang,
                    scanlators: filters.scanlators,
                    context: context
                )
            }
            return counts
        }

        let resolvedFilters: [MangaIdentifier: (lang: String?, scanlators: Set<String>?)]
        if let filtersByManga {
            var map: [MangaIdentifier: (lang: String?, scanlators: Set<String>?)] = [:]
            for (id, filter) in filtersByManga {
                let scanlatorSet = (filter.scanlators?.isEmpty ?? true) ? nil : Set(filter.scanlators!)
                if filter.lang != nil || scanlatorSet != nil {
                    map[id] = (filter.lang, scanlatorSet)
                }
            }
            resolvedFilters = map
        } else {
            resolvedFilters = getMangaChapterFiltersBatch(for: targetSet, context: context)
        }

        let countExpression = NSExpressionDescription()
        countExpression.name = "unreadCount"
        countExpression.expression = NSExpression(
            forFunction: "count:",
            arguments: [NSExpression(forKeyPath: "id")]
        )
        countExpression.expressionResultType = .integer64AttributeType

        let request = NSFetchRequest<NSDictionary>(entityName: "Chapter")
        request.resultType = .dictionaryResultType
        request.predicate = NSPredicate(
            format: "(history == nil OR history.completed == false) AND locked == false"
        )
        request.propertiesToGroupBy = ["sourceId", "mangaId", "lang", "scanlator"]
        request.propertiesToFetch = ["sourceId", "mangaId", "lang", "scanlator", countExpression]

        var counts: [MangaIdentifier: Int] = Dictionary(minimumCapacity: targetSet.count)
        guard let rows = try? context.fetch(request) else { return counts }

        for row in rows {
            guard
                let sourceId = row["sourceId"] as? String,
                let mangaId = row["mangaId"] as? String,
                let count = (row["unreadCount"] as? NSNumber)?.intValue
            else { continue }
            let identifier = MangaIdentifier(sourceKey: sourceId, mangaKey: mangaId)
            guard targetSet.contains(identifier) else { continue }

            if let filter = resolvedFilters[identifier] {
                if let lang = filter.lang, (row["lang"] as? String) != lang {
                    continue
                }
                if let scanlators = filter.scanlators {
                    if let scanlator = row["scanlator"] as? String {
                        guard scanlators.contains(scanlator) else { continue }
                    } else {
                        guard scanlators.contains("") else { continue }
                    }
                }
            }
            counts[identifier, default: 0] += count
        }

        return counts
    }

    /// Get the number of read chapters for a manga.
    func readCount(
        mangaId: MangaIdentifier,
        lang: String?,
        scanlators: [String]?,
        context: NSManagedObjectContext
    ) -> Int {
        let request = ChapterObject.fetchRequest()
        if let scanlators, let lang {
            request.predicate = NSPredicate(
                format: """
                sourceId == %@
                AND mangaId == %@
                AND lang == %@
                AND ((scanlator IN %@) OR (scanlator == nil AND %@ CONTAINS ''))
                AND history.completed == true
                """,
                mangaId.sourceKey, mangaId.mangaKey, lang, scanlators, scanlators
            )
        } else if let scanlators {
            request.predicate = NSPredicate(
                format: """
                sourceId == %@
                AND mangaId == %@
                AND ((scanlator IN %@) OR (scanlator == nil AND %@ CONTAINS ''))
                AND history.completed == true
                """,
                mangaId.sourceKey, mangaId.mangaKey, scanlators, scanlators
            )
        } else if let lang {
            request.predicate = NSPredicate(
                format: "sourceId == %@ AND mangaId == %@ AND history != nil AND lang == %@ AND history.completed == true",
                mangaId.sourceKey, mangaId.mangaKey, lang
            )
        } else {
            request.predicate = NSPredicate(
                format: "sourceId == %@ AND mangaId == %@ AND history != nil AND history.completed == true",
                mangaId.sourceKey, mangaId.mangaKey
            )
        }
        return (try? context.count(for: request)) ?? 0
    }

    /// Batch-compute read chapter counts for a set of manga using a single grouped query.
    func readCounts(
        for mangaIds: [MangaIdentifier],
        filtersByManga: [MangaIdentifier: (lang: String?, scanlators: [String]?)]? = nil,
        context: NSManagedObjectContext
    ) -> [MangaIdentifier: Int] {
        guard !mangaIds.isEmpty else { return [:] }

        let targetSet = Set(mangaIds)

        if targetSet.count <= 5 {
            var counts: [MangaIdentifier: Int] = Dictionary(minimumCapacity: targetSet.count)
            for mangaId in targetSet {
                let filters: (lang: String?, scanlators: [String]?)
                if let provided = filtersByManga?[mangaId] {
                    filters = provided
                } else {
                    let fetched = getMangaChapterFilters(mangaId: mangaId, context: context)
                    filters = (fetched.language, fetched.scanlators)
                }
                counts[mangaId] = readCount(
                    mangaId: mangaId,
                    lang: filters.lang,
                    scanlators: filters.scanlators,
                    context: context
                )
            }
            return counts
        }

        let resolvedFilters: [MangaIdentifier: (lang: String?, scanlators: Set<String>?)]
        if let filtersByManga {
            var map: [MangaIdentifier: (lang: String?, scanlators: Set<String>?)] = [:]
            for (id, filter) in filtersByManga where filter.lang != nil || filter.scanlators != nil {
                map[id] = (filter.lang, filter.scanlators.map(Set.init))
            }
            resolvedFilters = map
        } else {
            resolvedFilters = getMangaChapterFiltersBatch(for: targetSet, context: context)
        }

        let countExpression = NSExpressionDescription()
        countExpression.name = "readCount"
        countExpression.expression = NSExpression(
            forFunction: "count:",
            arguments: [NSExpression(forKeyPath: "id")]
        )
        countExpression.expressionResultType = .integer64AttributeType

        let request = NSFetchRequest<NSDictionary>(entityName: "Chapter")
        request.resultType = .dictionaryResultType
        request.predicate = NSPredicate(format: "history != nil AND history.completed == true")
        request.propertiesToGroupBy = ["sourceId", "mangaId", "lang", "scanlator"]
        request.propertiesToFetch = ["sourceId", "mangaId", "lang", "scanlator", countExpression]

        var counts: [MangaIdentifier: Int] = Dictionary(minimumCapacity: targetSet.count)
        guard let rows = try? context.fetch(request) else { return counts }

        for row in rows {
            guard
                let sourceId = row["sourceId"] as? String,
                let mangaId = row["mangaId"] as? String,
                let count = (row["readCount"] as? NSNumber)?.intValue
            else { continue }
            let identifier = MangaIdentifier(sourceKey: sourceId, mangaKey: mangaId)
            guard targetSet.contains(identifier) else { continue }

            if let filter = resolvedFilters[identifier] {
                if let lang = filter.lang, (row["lang"] as? String) != lang {
                    continue
                }
                if let scanlators = filter.scanlators {
                    if let scanlator = row["scanlator"] as? String {
                        guard scanlators.contains(scanlator) else { continue }
                    } else {
                        guard scanlators.contains("") else { continue }
                    }
                }
            }
            counts[identifier, default: 0] += count
        }

        return counts
    }
}
