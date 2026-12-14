//
//  DownloadManager.swift
//  Aidoku
//
//  Created by Skitty on 5/2/22.
//

import AidokuRunner
import Foundation
import ZIPFoundation

/*
 File Structure:
   Downloads/
     sourceId/
       mangaId/
         chapterId/
           .metadata.json     Chapter info stored here     (title, chapter number, volume number, source order)
           001.png
           002.png
           ...
 */

// global class to manage downloads
actor DownloadManager {
    static let shared = DownloadManager()

    static let directory = FileManager.default.documentDirectory.appendingPathComponent("Downloads", isDirectory: true)

    @MainActor
    private let cache: DownloadCache = .init()
    private let queue: DownloadQueue

    // for UI
    private var downloadedMangaCache: [DownloadedMangaInfo] = []
    private var lastCacheUpdate: Date = .distantPast
    private let cacheValidityDuration: TimeInterval = 60 // 1 minute

    init() {
        self.queue = DownloadQueue(cache: cache)
        if !Self.directory.exists {
            Self.directory.createDirectory()
        }
        Task {
            await self.queue.setOnCompletion { @Sendable in
                Task { @MainActor in
                    await self.invalidateDownloadedMangaCache()
                }
            }
        }
    }

    func loadQueueState() async {
        await queue.loadQueueState()

        // fetch loaded downloads to notify ui about
        let downloads = await queue.queue.flatMap(\.value)
        if !downloads.isEmpty {
            NotificationCenter.default.post(name: .downloadsQueued, object: downloads)
        }
    }

    func getDownloadedPages(for chapter: ChapterIdentifier) async -> [AidokuRunner.Page] {
        let directory = cache.directory(for: chapter)

        let archiveURL = directory.appendingPathExtension("cbz")
        if archiveURL.exists {
            return LocalFileManager.shared.readPages(from: archiveURL)
        } else {
            var descriptionFiles: [URL] = []

            var pages = directory.contents
                .sorted {
                    $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
                }
                .compactMap { url -> AidokuRunner.Page? in
                    guard !url.lastPathComponent.hasPrefix(".") else {
                        return nil
                    }
                    if LocalFileManager.allowedTextExtensions.contains(url.pathExtension) {
                        // add description file to list
                        if url.lastPathComponent.hasSuffix("desc.txt") {
                            descriptionFiles.append(url)
                            return nil
                        }
                        // otherwise, load file as text
                        let text: String? = try? String(contentsOf: url)
                        guard let text else { return nil }
                        return AidokuRunner.Page(content: .text(text))
                    } else if LocalFileManager.allowedImageExtensions.contains(url.pathExtension) {
                        // load file as image
                        return AidokuRunner.Page(content: .url(url: url, context: nil))
                    } else {
                        return nil
                    }
                }

            // load descriptions from files
            for descriptionFile in descriptionFiles {
                guard
                    let index = descriptionFile
                        .deletingPathExtension()
                        .lastPathComponent
                        .split(separator: ".", maxSplits: 1)
                        .first
                        .flatMap({ Int($0) }),
                    index > 0,
                    index <= pages.count
                else { break }
                pages[index - 1].hasDescription = true
                pages[index - 1].description = try? String(contentsOf: descriptionFile)
            }

            return pages
        }
    }

    @MainActor
    func isChapterDownloaded(chapter: ChapterIdentifier) -> Bool {
        cache.isChapterDownloaded(identifier: chapter)
    }

    @MainActor
    func hasDownloadedChapter(from identifier: MangaIdentifier) -> Bool {
        cache.hasDownloadedChapter(from: identifier)
    }

    func downloadsCount(for identifier: MangaIdentifier) -> Int {
        cache.directory(for: identifier)
            .contents
            .filter { ($0.isDirectory || $0.pathExtension == "cbz") && !$0.lastPathComponent.hasPrefix(".tmp") }
            .count
    }

    /// Batch-compute download counts for multiple manga in a single filesystem pass,
    /// only visiting source/manga directories that actually exist on disk.
    func downloadsCounts(for identifiers: [MangaIdentifier]) -> [MangaIdentifier: Int] {
        guard !identifiers.isEmpty, Self.directory.exists else { return [:] }

        var requestedBySource: [String: [String: [MangaIdentifier]]] = [:]
        for identifier in identifiers {
            requestedBySource[identifier.sourceKey.directoryName, default: [:]][
                identifier.mangaKey.directoryName,
                default: []
            ].append(identifier)
        }

        var counts: [MangaIdentifier: Int] = [:]
        for sourceDirectory in Self.directory.contents where sourceDirectory.isDirectory {
            guard let mangaMap = requestedBySource[sourceDirectory.lastPathComponent] else { continue }
            for mangaDirectory in sourceDirectory.contents where mangaDirectory.isDirectory {
                guard let matchingIds = mangaMap[mangaDirectory.lastPathComponent] else { continue }
                var count = 0
                for entry in mangaDirectory.contents
                where (entry.isDirectory || entry.pathExtension == "cbz") && !entry.lastPathComponent.hasPrefix(".tmp") {
                    count += 1
                }
                for id in matchingIds {
                    counts[id] = count
                }
            }
        }
        return counts
    }

    func hasQueuedDownloads() async -> Bool {
        await queue.hasQueuedDownloads()
    }

    nonisolated func getDownloadStatus(for chapter: ChapterIdentifier) -> DownloadStatus {
        let chapterDirectory = cache.directory(for: chapter)
        if chapterDirectory.exists || chapterDirectory.appendingPathExtension("cbz").exists {
            return .finished
        } else {
            let tmpDirectory = cache.tmpDirectory(for: chapter)
            if tmpDirectory.exists {
                return cache.hasFailureMarker(inTmpDirectory: tmpDirectory) ? .failed : .queued
            } else {
                return .none
            }
        }
    }

    nonisolated func getMangaDirectoryUrl(identifier: MangaIdentifier) -> URL? {
        let path = cache.directory(for: identifier).path
        return URL(string: "shareddocuments://\(path)")
    }

    func getCompressedFile(for chapter: ChapterIdentifier) -> URL? {
        let chapterDirectory = cache.directory(for: chapter)
        let chapterFile = chapterDirectory.appendingPathExtension("cbz")
        if chapterFile.exists {
            return chapterFile
        }
        // otherwise we can compress it ourselves
        let tmpFile = FileManager.default.temporaryDirectory.appendingPathComponent(chapterFile.lastPathComponent)
        do {
            try FileManager.default.zipItem(at: chapterDirectory, to: tmpFile, shouldKeepParent: false)
            return tmpFile
        } catch {
            return nil
        }
    }
}

// MARK: File Management

extension DownloadManager {
    private func chapters(for manga: AidokuRunner.Manga) async -> [AidokuRunner.Chapter] {
        if let chapters = manga.chapters {
            return chapters
        }
        return await CoreDataManager.shared.getChapters(mangaId: manga.identifier).map { $0.toNew() }
    }

    /// Download all chapters for a manga.
    func downloadAll(manga: AidokuRunner.Manga) async {
        let allChapters = await chapters(for: manga)
        let downloadedKeys = await cache.downloadedChapterKeys(for: manga.identifier)

        var chaptersToDownload: [AidokuRunner.Chapter] = []
        chaptersToDownload.reserveCapacity(allChapters.count)

        for chapter in allChapters {
            guard !chapter.locked else { continue }
            if !downloadedKeys.contains(chapter.key.directoryName) {
                chaptersToDownload.append(chapter)
            }
        }

        await download(manga: manga, chapters: chaptersToDownload.reversed())
    }

    /// Download unread chapters for a manga.
    func downloadUnread(manga: AidokuRunner.Manga, limit: Int? = nil) async {
        if let limit, limit <= 0 { return }

        let readingHistory = await CoreDataManager.shared.getReadingHistory(mangaId: manga.identifier)
        let allChapters = await chapters(for: manga)
        let queuedDownloads = await queue.queue[manga.sourceKey] ?? []
        let queuedChapters = Set(queuedDownloads.map(\.chapterIdentifier))
        let downloadedKeys = await cache.downloadedChapterKeys(for: manga.identifier)

        var chaptersToDownload: [AidokuRunner.Chapter] = []

        for chapter in allChapters.reversed() {
            guard !chapter.locked else { continue }
            let isUnread = readingHistory[chapter.key] == nil || readingHistory[chapter.key]?.page != -1
            guard isUnread else { continue }
            let identifier = ChapterIdentifier(sourceKey: manga.sourceKey, mangaKey: manga.key, chapterKey: chapter.key)
            guard !queuedChapters.contains(identifier) else { continue }
            if !downloadedKeys.contains(chapter.key.directoryName) {
                chaptersToDownload.append(chapter)
                if let limit, chaptersToDownload.count >= limit { break }
            }
        }

        await download(manga: manga, chapters: chaptersToDownload)
    }

    /// Download given chapters from a manga.
    func download(manga: AidokuRunner.Manga, chapters: [AidokuRunner.Chapter]) async {
        let downloads = await queue.add(chapters: chapters, manga: manga, autoStart: true)
        NotificationCenter.default.post(
            name: .downloadsQueued,
            object: downloads
        )
        // Invalidate cache since new downloads may affect the list
        invalidateDownloadedMangaCache()
    }

    /// Remove downloads for specified chapters.
    func delete(chapters: [ChapterIdentifier]) async {
        var removedByManga: [MangaIdentifier: [ChapterIdentifier]] = [:]
        var allRemoved: [ChapterIdentifier] = []
        allRemoved.reserveCapacity(chapters.count)

        for chapter in chapters {
            let directory = cache.directory(for: chapter)
            let archiveURL = directory.appendingPathExtension("cbz")
            let tmpDirectory = cache.tmpDirectory(for: chapter)

            if directory.exists || archiveURL.exists || tmpDirectory.exists {
                directory.removeItem()
                archiveURL.removeItem()
                tmpDirectory.removeItem()
                allRemoved.append(chapter)
                removedByManga[chapter.mangaIdentifier, default: []].append(chapter)
            }
        }

        if !allRemoved.isEmpty {
            await cache.remove(chapters: allRemoved)
        }

        for (manga, removedChapters) in removedByManga {
            // check once per manga if all chapters have been removed (then remove manga directory)
            let hasRemainingChapters = cache.directory(for: manga)
                .contentsIncludingHidden
                .contains {
                    guard $0.isDirectory || $0.pathExtension == "cbz" else { return false }
                    guard $0.lastPathComponent.hasPrefix(DownloadCache.tmpDirectoryPrefix) else { return true }
                    // a failed download counts as remaining
                    return cache.hasFailureMarker(inTmpDirectory: $0)
                }
            if !hasRemainingChapters {
                await deleteChapters(for: manga)
            } else {
                for chapter in removedChapters {
                    NotificationCenter.default.post(name: .downloadRemoved, object: chapter)
                }
            }
        }
        // Invalidate cache for UI
        invalidateDownloadedMangaCache()
    }

    /// Remove all downloads from a manga.
    func deleteChapters(for manga: MangaIdentifier) async {
        await queue.cancelDownloads(for: manga)
        cache.directory(for: manga).removeItem()
        await cache.remove(manga: manga)

        // remove source directory if there are no more manga folders
        let sourceDirectory = cache.directory(sourceKey: manga.sourceKey)
        let hasRemainingManga = !sourceDirectory.contents.isEmpty
        if !hasRemainingManga {
            sourceDirectory.removeItem()
        }

        NotificationCenter.default.post(name: .downloadsRemoved, object: manga)
        // Invalidate cache for UI
        invalidateDownloadedMangaCache()
    }

    /// Remove all downloads.
    func deleteAll() async {
        await queue.cancelAll()
        await cache.removeAll()
        NotificationCenter.default.post(name: .downloadsRemoved, object: nil)
        invalidateDownloadedMangaCache()
    }
}

// MARK: Queue Control

extension DownloadManager {
    func isQueuePaused() async -> Bool {
        !(await queue.isRunning())
    }

    func getDownloadQueue() async -> [String: [Download]] {
        await queue.queue
    }

    func pauseDownloads() async {
        await queue.pause()
        NotificationCenter.default.post(name: .downloadsPaused, object: nil)
        // Invalidate cache since paused state may affect display
        invalidateDownloadedMangaCache()
    }

    func resumeDownloads() async {
        await queue.resume()
        NotificationCenter.default.post(name: .downloadsResumed, object: nil)
        // Invalidate cache since resumed state may affect display
        invalidateDownloadedMangaCache()
    }

    func cancelDownload(for chapter: ChapterIdentifier) async {
        await queue.cancelDownload(for: chapter)
        // Invalidate cache since cancelled downloads may affect display
        invalidateDownloadedMangaCache()
    }

    func cancelDownloads(for chapters: [ChapterIdentifier] = []) async {
        if chapters.isEmpty {
            await queue.cancelAll()
        } else {
            await queue.cancelDownloads(for: chapters)
        }
        // Invalidate cache since cancelled downloads may affect display
        invalidateDownloadedMangaCache()
    }

    func onProgress(for chapter: ChapterIdentifier, block: @Sendable @escaping (Int, Int) -> Void) async {
        await queue.onProgress(for: chapter, block: block)
    }

    func removeProgressBlock(for chapter: ChapterIdentifier) async {
        await queue.removeProgressBlock(for: chapter)
    }
}

// MARK: - Downloads UI Support
extension DownloadManager {
    /// Get all downloaded manga with metadata from CoreData if available
    func getAllDownloadedManga() async -> [DownloadedMangaInfo] {
        // Return cached result if still valid
        let now = Date()
        if now.timeIntervalSince(lastCacheUpdate) < cacheValidityDuration {
            return downloadedMangaCache
        }

        var downloadedManga: [DownloadedMangaInfo] = []

        // Ensure downloads directory exists
        guard Self.directory.exists else {
            downloadedMangaCache = []
            lastCacheUpdate = now
            return []
        }

        struct ScannedManga {
            let sourceId: String
            let mangaId: String
            let mangaDirectory: URL
            let totalSize: Int64
            let chapterCount: Int
            let comicInfo: ComicInfo?
            let extraMangaKey: String?
        }

        var scanned: [ScannedManga] = []
        var fallbackSourceIds: Set<String> = []

        // Scan source directories
        let sourceDirectories = Self.directory.contents.filter { $0.isDirectory }

        for sourceDirectory in sourceDirectories {
            let sourceId = sourceDirectory.lastPathComponent
            let mangaDirectories = sourceDirectory.contents.filter { $0.isDirectory }

            for mangaDirectory in mangaDirectories {
                let mangaId = mangaDirectory.lastPathComponent

                // Count chapters and calculate total size, including from failed downloads
                let chapterDirectories = mangaDirectory.contentsIncludingHidden.filter {
                    guard $0.isDirectory || $0.pathExtension == "cbz" else { return false }
                    guard $0.lastPathComponent.hasPrefix(DownloadCache.tmpDirectoryPrefix) else { return true }
                    return cache.hasFailureMarker(inTmpDirectory: $0)
                }

                guard !chapterDirectories.isEmpty else { continue }

                let totalSize = await calculateDirectorySize(mangaDirectory, includingHidden: true)
                let chapterCount = chapterDirectories.count

                // Try to load metadata from the already-scanned chapter entries first
                let firstComicInfo = findComicInfo(in: chapterDirectories)
                let extraData = firstComicInfo?.extraData()
                if firstComicInfo == nil {
                    fallbackSourceIds.insert(sourceId)
                }

                scanned.append(ScannedManga(
                    sourceId: sourceId,
                    mangaId: mangaId,
                    mangaDirectory: mangaDirectory,
                    totalSize: totalSize,
                    chapterCount: chapterCount,
                    comicInfo: firstComicInfo,
                    extraMangaKey: extraData?.mangaKey
                ))
            }
        }

        // Resolve library membership and fallback Core Data metadata in a single background context
        if !scanned.isEmpty {
            let scannedItems = scanned
            let fallbackSources = Array(fallbackSourceIds)
            let resolved: [DownloadedMangaInfo] = await CoreDataManager.shared.container.performBackgroundTask { context in
                let libraryIds = CoreDataManager.shared.getLibraryMangaIds(context: context)

                var mangaById: [MangaIdentifier: MangaObject] = [:]
                var mangaByDirName: [String: [String: MangaObject]] = [:]
                if !fallbackSources.isEmpty {
                    let request = MangaObject.fetchRequest()
                    request.predicate = NSPredicate(format: "sourceId IN %@", fallbackSources)
                    if let objects = try? context.fetch(request) {
                        mangaById.reserveCapacity(objects.count)
                        for obj in objects {
                            mangaById[obj.identifier] = obj
                            let dirName = obj.id.directoryName
                            if mangaByDirName[obj.sourceId]?[dirName] == nil {
                                mangaByDirName[obj.sourceId, default: [:]][dirName] = obj
                            }
                        }
                    }
                }

                return scannedItems.map { item in
                    if let firstComicInfo = item.comicInfo {
                        let actualMangaId = item.extraMangaKey ?? item.mangaId
                        let id = MangaIdentifier(sourceKey: item.sourceId, mangaKey: actualMangaId)
                        return DownloadedMangaInfo(
                            sourceId: item.sourceId,
                            mangaId: actualMangaId,
                            directoryMangaId: item.mangaId,
                            title: firstComicInfo.series,
                            coverUrl: item.mangaDirectory.appendingPathComponent("cover.png").absoluteString,
                            totalSize: item.totalSize,
                            chapterCount: item.chapterCount,
                            isInLibrary: libraryIds.contains(id)
                        )
                    } else {
                        let lookupKey = item.extraMangaKey ?? item.mangaId
                        let directId = MangaIdentifier(sourceKey: item.sourceId, mangaKey: lookupKey)
                        let mangaObject = mangaById[directId] ?? mangaByDirName[item.sourceId]?[item.mangaId]
                        let actualMangaId = mangaObject?.id ?? item.mangaId
                        let actualId = MangaIdentifier(sourceKey: item.sourceId, mangaKey: actualMangaId)
                        return DownloadedMangaInfo(
                            sourceId: item.sourceId,
                            mangaId: actualMangaId,
                            directoryMangaId: item.mangaId,
                            title: mangaObject?.title,
                            coverUrl: mangaObject?.cover,
                            totalSize: item.totalSize,
                            chapterCount: item.chapterCount,
                            isInLibrary: libraryIds.contains(actualId)
                        )
                    }
                }
            }
            downloadedManga = resolved
        }

        // Sort by source ID, then by title/manga ID
        downloadedManga.sort { lhs, rhs in
            if lhs.sourceId != rhs.sourceId {
                return lhs.sourceId < rhs.sourceId
            }
            return lhs.displayTitle.localizedCaseInsensitiveCompare(rhs.displayTitle) == .orderedAscending
        }

        // Cache the result
        downloadedMangaCache = downloadedManga
        lastCacheUpdate = now

        return downloadedManga
    }

    /// Single-pass directory scan returning download statuses for known chapters
    /// plus any extra downloaded chapters not in `knownChapterKeys`, without
    /// computing directory sizes or reading ComicInfo.xml for already-known chapters.
    func getDownloadSummary(
        for identifier: MangaIdentifier,
        knownChapterKeys: [String]
    ) -> (statuses: [String: DownloadStatus], extraDownloadedChapters: [AidokuRunner.Chapter]) {
        let mangaDirectory = cache.directory(for: identifier)
        let resourceKeys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .creationDateKey]
        guard let allEntries = try? FileManager.default.contentsOfDirectory(
            at: mangaDirectory,
            includingPropertiesForKeys: Array(resourceKeys),
            options: []
        ) else {
            return ([:], [])
        }

        struct CandidateExtraEntry {
            let url: URL
            let dirName: String
            let failed: Bool
            let creationDate: Date?
        }

        var finishedDirNames = Set<String>()
        var tmpStatusByDirName: [String: DownloadStatus] = [:]
        var candidateExtraEntries: [CandidateExtraEntry] = []

        for entry in allEntries {
            let name = entry.lastPathComponent
            let values = try? entry.resourceValues(forKeys: resourceKeys)
            let isDir = values?.isDirectory == true
            let isRegularCbz = values?.isRegularFile == true && entry.pathExtension == "cbz"
            if name.hasPrefix(DownloadCache.tmpDirectoryPrefix) {
                if isDir {
                    let dirName = String(name.dropFirst(DownloadCache.tmpDirectoryPrefix.count))
                    let isFailed = cache.hasFailureMarker(inTmpDirectory: entry)
                    tmpStatusByDirName[dirName] = isFailed ? .failed : .queued
                    if isFailed {
                        candidateExtraEntries.append(.init(url: entry, dirName: dirName, failed: true, creationDate: values?.creationDate))
                    }
                }
            } else if !name.hasPrefix(".") && (isDir || isRegularCbz) {
                let dirName = isRegularCbz
                    ? entry.deletingPathExtension().lastPathComponent
                    : name
                finishedDirNames.insert(dirName)
                candidateExtraEntries.append(.init(url: entry, dirName: dirName, failed: false, creationDate: values?.creationDate))
            }
        }

        var statuses: [String: DownloadStatus] = [:]
        var knownDirNames = Set<String>()
        knownDirNames.reserveCapacity(knownChapterKeys.count)

        for key in knownChapterKeys {
            let dirName = key.directoryName
            knownDirNames.insert(dirName)
            if finishedDirNames.contains(dirName) {
                statuses[key] = .finished
            } else if let tmpStatus = tmpStatusByDirName[dirName] {
                statuses[key] = tmpStatus
            }
        }

        var extraChapters: [AidokuRunner.Chapter] = []
        for entry in candidateExtraEntries {
            guard !knownDirNames.contains(entry.dirName) && !knownDirNames.contains(entry.dirName.directoryName) else {
                continue
            }
            let metadata = getComicInfo(in: entry.url)
            let chapter = metadata?.toChapter() ?? AidokuRunner.Chapter(
                key: entry.dirName,
                title: metadata?.title,
                chapterNumber: metadata?.number.flatMap { Float($0) },
                volumeNumber: metadata?.volume.flatMap { Float($0) },
                dateUploaded: entry.creationDate
            )
            extraChapters.append(chapter)
            let chapterDirName = chapter.key.directoryName
            if finishedDirNames.contains(chapterDirName) || finishedDirNames.contains(entry.dirName) {
                statuses[chapter.key] = .finished
            } else {
                statuses[chapter.key] = entry.failed ? .failed : .queued
            }
        }

        return (statuses, extraChapters)
    }

    /// Get downloaded chapters for a specific manga
    func getDownloadedChapters(for identifier: MangaIdentifier) async -> [DownloadedChapterInfo] {
        let mangaDirectory = cache.directory(for: identifier)
        let resourceKeys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .creationDateKey, .fileSizeKey]
        guard let allEntries = try? FileManager.default.contentsOfDirectory(
            at: mangaDirectory,
            includingPropertiesForKeys: Array(resourceKeys),
            options: []
        ) else {
            return []
        }

        struct ScannedChapterEntry {
            let url: URL
            let failed: Bool
            let creationDate: Date?
            let fileSize: Int64?
        }

        var entries: [ScannedChapterEntry] = []
        entries.reserveCapacity(allEntries.count)
        for entry in allEntries {
            let name = entry.lastPathComponent
            let values = try? entry.resourceValues(forKeys: resourceKeys)
            let isDir = values?.isDirectory == true
            if name.hasPrefix(DownloadCache.tmpDirectoryPrefix) {
                if isDir && cache.hasFailureMarker(inTmpDirectory: entry) {
                    entries.append(.init(url: entry, failed: true, creationDate: values?.creationDate, fileSize: nil))
                }
            } else if !name.hasPrefix(".") && (isDir || entry.pathExtension == "cbz") {
                let size = values?.isRegularFile == true ? values?.fileSize.map(Int64.init) : nil
                entries.append(.init(url: entry, failed: false, creationDate: values?.creationDate, fileSize: size))
            }
        }

        var chapters: [DownloadedChapterInfo] = []
        chapters.reserveCapacity(entries.count)

        for entry in entries {
            let chapterId = if entry.failed {
                String(entry.url.lastPathComponent.dropFirst(DownloadCache.tmpDirectoryPrefix.count))
            } else {
                entry.url.deletingPathExtension().lastPathComponent
            }
            let size: Int64 = if let fileSize = entry.fileSize {
                fileSize
            } else {
                await calculateDirectorySize(entry.url)
            }

            // Try to load metadata from the chapter directory
            let metadata = getComicInfo(in: entry.url)

            let chapterInfo = DownloadedChapterInfo(
                chapterId: chapterId,
                title: metadata?.title,
                chapterNumber: metadata?.number.flatMap { Float($0) },
                volumeNumber: metadata?.volume.flatMap { Float($0) },
                size: size,
                downloadDate: entry.creationDate,
                failed: entry.failed,
                chapter: metadata?.toChapter()
            )

            chapters.append(chapterInfo)
        }

        // Sort chapters by ID
        return chapters.sorted { lhs, rhs in
            // Try to sort numerically if possible, otherwise alphabetically
            if let lhsNum = Double(lhs.chapterId), let rhsNum = Double(rhs.chapterId) {
                return lhsNum < rhsNum
            }
            return lhs.chapterId.localizedStandardCompare(rhs.chapterId) == .orderedAscending
        }
    }

    /// Save chapter metadata to ComicInfo.xml.
    func saveChapterMetadata(manga: AidokuRunner.Manga, chapter: AidokuRunner.Chapter, to directory: URL) {
        let xml = ComicInfo.load(manga: manga, chapter: chapter).export()
        guard let data = xml.data(using: .utf8) else { return }
        do {
            let metadataURL = directory.appendingPathComponent("ComicInfo.xml")
            try data.write(to: metadataURL)
        } catch {
            LogManager.logger.error("Failed to save chapter metadata: \(error)")
        }
    }

    /// Load chapter metadata from chapter directory.
    private func getComicInfo(in directory: URL) -> ComicInfo? {
        do {
            if directory.pathExtension == "cbz" {
                return ComicInfo.load(from: directory)
            }

            guard directory.isDirectory else { return nil }

            let xmlURL = directory.appendingPathComponent("ComicInfo.xml")
            if xmlURL.exists {
                let data = try Data(contentsOf: xmlURL)
                if
                    let string = String(data: data, encoding: .utf8),
                    let comicInfo = ComicInfo.load(xmlString: string)
                {
                    return comicInfo
                }
            }

            return nil
        } catch {
            LogManager.logger.error("Failed to load chapter metadata: \(error)")
            return nil
        }
    }

    /// Load metadata from scanned chapter entries.
    private func findComicInfo(in chapterEntries: [URL]) -> ComicInfo? {
        for entry in chapterEntries where entry.isDirectory || entry.pathExtension == "cbz" {
            do {
                if entry.pathExtension == "cbz" {
                    if let comicInfo = ComicInfo.load(from: entry) {
                        return comicInfo
                    }
                } else {
                    let xmlURL = entry.appendingPathComponent("ComicInfo.xml")
                    if xmlURL.exists {
                        let data = try Data(contentsOf: xmlURL)
                        if
                            let string = String(data: data, encoding: .utf8),
                            let comicInfo = ComicInfo.load(xmlString: string)
                        {
                            return comicInfo
                        }
                    }
                }
            } catch {
                LogManager.logger.error("Failed to load manga metadata from ComicInfo.xml: \(error)")
            }
        }

        return nil
    }

    /// Calculate the total size of a directory in bytes.
    private func calculateDirectorySize(_ directory: URL, includingHidden: Bool = false) async -> Int64 {
        guard directory.exists else { return 0 }

        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                var totalSize: Int64 = 0

                if directory.isDirectory {
                    if let enumerator = FileManager.default.enumerator(
                        at: directory,
                        includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
                        options: includingHidden ? [] : [.skipsHiddenFiles]
                    ) {
                        for case let fileURL as URL in enumerator {
                            do {
                                let resourceValues = try fileURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
                                if resourceValues.isRegularFile == true {
                                    totalSize += Int64(resourceValues.fileSize ?? 0)
                                }
                            } catch {
                                // Skip files that can't be accessed
                                continue
                            }
                        }
                    }
                } else {
                    let resourceValues = try? directory.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
                    if let resourceValues, resourceValues.isRegularFile == true {
                        totalSize = Int64(resourceValues.fileSize ?? 0)
                    }
                }

                continuation.resume(returning: totalSize)
            }
        }
    }

    /// Get formatted total download size string
    func getFormattedTotalDownloadedSize() async -> String {
        let totalSize = if Self.directory.exists {
            await calculateDirectorySize(Self.directory, includingHidden: true)
        } else {
            Int64(0)
        }
        return ByteCountFormatter.string(fromByteCount: totalSize, countStyle: .file)
    }

    /// Invalidate the downloaded manga cache (call when downloads are added/removed)
    private func invalidateDownloadedMangaCache() {
        lastCacheUpdate = .distantPast
    }
}

extension DownloadManager {
    /// Check if there is any old metadata files that need migration.
    func checkForOldMetadata() -> Bool {
        for sourceDirectory in Self.directory.contents where sourceDirectory.isDirectory {
            for mangaDirectory in sourceDirectory.contents where mangaDirectory.isDirectory {
                if mangaDirectory.appendingPathComponent(".manga_metadata.json").exists {
                    return true
                }
                for chapterDirectory in mangaDirectory.contents where chapterDirectory.isDirectory {
                    if chapterDirectory.appendingPathComponent(".metadata.json").exists {
                        return true
                    }
                }
            }
        }
        return false
    }

    /// Migrate old metadata files to new format.
    func migrateOldMetadata() {
        for sourceDirectory in Self.directory.contents where sourceDirectory.isDirectory {
            for mangaDirectory in sourceDirectory.contents where mangaDirectory.isDirectory {
                let mangaMetadataUrl = mangaDirectory.appendingPathComponent(".manga_metadata.json")
                var seriesTitle: String?
                if mangaMetadataUrl.exists {
                    if
                        let data = try? Data(contentsOf: mangaMetadataUrl),
                        let metadata = try? JSONDecoder().decode(MangaMetadata.self, from: data)
                    {
                        // save series title for chapter ComicInfo
                        seriesTitle = metadata.title
                        // save cover image data as cover.png
                        if
                            let thumbnailBase64 = metadata.thumbnailBase64,
                            let imageData = Data(base64Encoded: thumbnailBase64)
                        {
                            try? imageData.write(to: mangaDirectory.appendingPathComponent("cover.png"))
                        }
                    }
                    mangaMetadataUrl.removeItem()
                }
                for chapterDirectory in mangaDirectory.contents where chapterDirectory.isDirectory {
                    let chapterMetadataUrl = chapterDirectory.appendingPathComponent(".metadata.json")
                    if chapterMetadataUrl.exists {
                        if
                            let data = try? Data(contentsOf: chapterMetadataUrl),
                            let metadata = try? JSONDecoder().decode(ChapterMetadata.self, from: data)
                        {
                            let xml = ComicInfo(
                                title: metadata.title,
                                series: seriesTitle,
                                number: metadata.chapterNumber.flatMap { String($0) },
                                volume: metadata.volumeNumber.flatMap { Int(floor($0)) }
                            ).export()
                            guard let data = xml.data(using: .utf8) else { continue }
                            try? data.write(to: chapterDirectory.appendingPathComponent("ComicInfo.xml"))
                        }
                        chapterMetadataUrl.removeItem()
                    }
                }
            }
        }
        invalidateDownloadedMangaCache()
    }

    private struct ChapterMetadata: Codable {
        let title: String?
        let chapterNumber: Float?
        let volumeNumber: Float?
        var chapter: AidokuRunner.Chapter?
    }

    private struct MangaMetadata: Codable {
        let mangaId: String?
        let title: String?
        let cover: String?
        let thumbnailBase64: String?
        let description: String?
    }
}
