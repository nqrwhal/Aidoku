//
//  DownloadTask.swift
//  Aidoku
//
//  Created by Skitty on 5/14/22.
//

import AidokuRunner
import Foundation
import Nuke
import UniformTypeIdentifiers
import ZIPFoundation

protocol DownloadTaskDelegate: AnyObject, Sendable {
    func taskCancelled(task: DownloadTask) async
    func taskPaused(task: DownloadTask) async
    func taskFinished(task: DownloadTask) async
    func downloadProgressChanged(download: Download) async
    func downloadFinished(download: Download) async
    func downloadFailed(download: Download) async
    func downloadCancelled(download: Download) async
}

// performs the actual download operations
actor DownloadTask: Identifiable {
    let id: String

    private let cache: DownloadCache
    private var downloads: [Download]
    private weak var delegate: DownloadTaskDelegate?

    private struct ActiveChapterOperation {
        let id: UUID
        let downloadId: UUID
        let chapter: ChapterIdentifier
        let task: Task<Void, Never>
    }

    private var currentPage: Int = 0
    private var failedPages: Int = 0
    private var failedPageNumbers: [Int] = []
    private var pages: [Page] = []

    private(set) var running: Bool = false
    private var finished: Bool = false

    private var workerTask: Task<Void, Never>?
    private var workerTaskId: UUID?
    private var activeOperation: ActiveChapterOperation?

    private static let maxConcurrentPageTasks = 5

    private static let maxPageRetries = 3
    private static let retryBaseDelay: TimeInterval = 1
    private static let maxRetryDelay: TimeInterval = 60

    enum DownloadError: Error {
        case pageProcessorFailed
    }

    init(
        id: String,
        cache: DownloadCache,
        downloads: [Download],
        delegate: DownloadTaskDelegate? = nil
    ) {
        self.id = id
        self.cache = cache
        self.downloads = downloads
        self.delegate = delegate
    }

    func setDelegate(delegate: DownloadTaskDelegate?) {
        self.delegate = delegate
    }

    func resume() {
        guard !running, !finished else { return }
        running = true
        if
            let activeDownloadId = activeOperation?.downloadId,
            let index = downloads.firstIndex(where: { $0.uuid == activeDownloadId }),
            downloads[index].status == .paused
        {
            downloads[index].status = .downloading
        }
        ensureWorkerRunning()
    }

    func pause() async {
        running = false
        for (i, download) in downloads.enumerated() where download.status == .queued || download.status == .downloading {
            downloads[i].status = .paused
        }
        Task {
            await delegate?.taskPaused(task: self)
        }
    }

    func cancel(
        manga: MangaIdentifier? = nil,
        chapter: ChapterIdentifier? = nil,
        requestIds: Set<UUID>? = nil
    ) async {
        if let chapter {
            let matches: (Download) -> Bool = { download in
                if let requestIds {
                    requestIds.contains(download.uuid)
                } else {
                    download.chapterIdentifier == chapter
                }
            }
            guard let index = downloads.firstIndex(where: matches) else { return }
            var download = downloads.remove(at: index)
            download.status = .cancelled
            let shouldInvalidate: Bool = if let active = activeOperation {
                requestIds?.contains(active.downloadId) ?? (active.chapter == chapter)
            } else {
                false
            }
            let operationToDrain = shouldInvalidate ? invalidateActiveOperation() : nil
            if !downloads.contains(where: { $0.chapterIdentifier == chapter }) {
                cache.tmpDirectory(for: chapter).removeItem()
            }
            await operationToDrain?.value
            await delegate?.downloadCancelled(download: download)
            await finishIfDrained()
        } else if let manga {
            var cancelledDownloads: [Download] = []
            downloads.removeAll { download in
                let matched = if let requestIds {
                    requestIds.contains(download.uuid)
                } else {
                    download.mangaIdentifier == manga
                }
                guard matched else { return false }
                var cancelled = download
                cancelled.status = .cancelled
                cancelledDownloads.append(cancelled)
                return true
            }
            let shouldInvalidate: Bool = if let active = activeOperation {
                requestIds?.contains(active.downloadId) ?? (active.chapter.mangaIdentifier == manga)
            } else {
                false
            }
            let operationToDrain = shouldInvalidate ? invalidateActiveOperation() : nil
            let remainingChapters = Set(downloads.map(\.chapterIdentifier))
            if requestIds != nil {
                for cancelled in cancelledDownloads where !remainingChapters.contains(cancelled.chapterIdentifier) {
                    cache.tmpDirectory(for: cancelled.chapterIdentifier).removeItem()
                }
            } else {
                cache.directory(for: manga)
                    .contentsIncludingHidden
                    .filter {
                        $0.lastPathComponent.hasPrefix(DownloadCache.tmpDirectoryPrefix)
                            && !cache.hasFailureMarker(inTmpDirectory: $0)
                    }
                    .forEach { $0.removeItem() }
            }
            await operationToDrain?.value
            for download in cancelledDownloads {
                await delegate?.downloadCancelled(download: download)
            }
            await finishIfDrained()
        } else {
            // cancel all downloads in task
            running = false
            finished = true
            var mangas: Set<MangaIdentifier> = []
            for download in downloads {
                mangas.insert(download.mangaIdentifier)
            }
            if let activeManga = activeOperation?.chapter.mangaIdentifier {
                mangas.insert(activeManga)
            }
            downloads.removeAll()
            let operationToDrain = invalidateActiveOperation()
            let workerToDrain = workerTask
            resetCurrentChapterState()
            workerTask?.cancel()
            // remove cached tmp directories
            for manga in mangas {
                cache.directory(for: manga)
                    .contentsIncludingHidden
                    .filter {
                        $0.lastPathComponent.hasPrefix(DownloadCache.tmpDirectoryPrefix)
                            && !cache.hasFailureMarker(inTmpDirectory: $0)
                    }
                    .forEach { $0.removeItem() }
            }
            await operationToDrain?.value
            await workerToDrain?.value
            await delegate?.taskCancelled(task: self)
        }
    }

    func cancel(chapters: [ChapterIdentifier], requestIds: Set<UUID>? = nil) async {
        let chapterSet = Set(chapters)
        guard !chapterSet.isEmpty else { return }
        var cancelledDownloads: [Download] = []
        downloads.removeAll { download in
            let matched = if let requestIds {
                requestIds.contains(download.uuid)
            } else {
                chapterSet.contains(download.chapterIdentifier)
            }
            guard matched else { return false }
            var cancelled = download
            cancelled.status = .cancelled
            cancelledDownloads.append(cancelled)
            return true
        }
        let shouldInvalidate: Bool = if let active = activeOperation {
            requestIds?.contains(active.downloadId) ?? chapterSet.contains(active.chapter)
        } else {
            false
        }
        let operationToDrain = shouldInvalidate ? invalidateActiveOperation() : nil
        let remainingChapters = Set(downloads.map(\.chapterIdentifier))
        for chapter in chapterSet where !remainingChapters.contains(chapter) {
            cache.tmpDirectory(for: chapter).removeItem()
        }
        await operationToDrain?.value
        for download in cancelledDownloads {
            await delegate?.downloadCancelled(download: download)
        }
        await finishIfDrained()
    }

    func add(download: Download) {
        guard !finished, !downloads.contains(where: { $0.chapterIdentifier == download.chapterIdentifier }) else { return }
        downloads.append(download)
    }

    func add(downloads newDownloads: [Download]) {
        guard !finished, !newDownloads.isEmpty else { return }
        var existing = Set(downloads.map(\.chapterIdentifier))
        downloads.reserveCapacity(downloads.count + newDownloads.count)
        for download in newDownloads where existing.insert(download.chapterIdentifier).inserted {
            downloads.append(download)
        }
    }
}

extension DownloadTask {
    private func isCurrentOperation(_ operationId: UUID) -> Bool {
        activeOperation?.id == operationId
    }

    private func resetCurrentChapterState() {
        pages = []
        currentPage = 0
        failedPages = 0
        failedPageNumbers = []
    }

    private func invalidateActiveOperation() -> Task<Void, Never>? {
        guard let operation = activeOperation else { return nil }
        activeOperation = nil
        resetCurrentChapterState()
        operation.task.cancel()
        return operation.task
    }

    private func finishIfDrained() async {
        guard !finished, downloads.isEmpty, activeOperation == nil, workerTask == nil else {
            return
        }
        running = false
        finished = true
        await delegate?.taskFinished(task: self)
    }

    private func ensureWorkerRunning() {
        guard workerTask == nil, running, !finished else { return }
        let workerId = UUID()
        workerTaskId = workerId
        workerTask = Task {
            await self.runLoop(workerId: workerId)
        }
    }

    private func runLoop(workerId: UUID) async {
        defer {
            if workerTaskId == workerId {
                workerTask = nil
                workerTaskId = nil
            }
        }

        while !finished {
            // done with all downloads
            if downloads.isEmpty {
                running = false
                finished = true
                await delegate?.taskFinished(task: self)
                return
            }

            guard running else { return }

            let download = downloads[0]
            let chapterId = download.chapterIdentifier
            let source = await SourceManager.shared.source(for: chapterId.sourceKey)

            guard !finished else { return }
            guard downloads.first == download else { continue }

            guard let source else {
                // source not found, skip this download
                downloads.removeFirst()
                await delegate?.downloadCancelled(download: download)
                continue
            }

            // if chapter already downloaded, skip
            let directory = cache.directory(for: chapterId)
            if directory.exists || directory.appendingPathExtension("cbz").exists {
                downloads.removeFirst()
                await delegate?.downloadFinished(download: download)
                continue
            }

            // download has been cancelled or failed, skip
            let currentDownload = downloads[0]
            if currentDownload.status != .queued && currentDownload.status != .downloading && currentDownload.status != .paused {
                downloads.removeFirst()
                await delegate?.downloadCancelled(download: currentDownload)
                continue
            }

            guard running else { return }

            let operationId = UUID()
            let operationTask = Task {
                await self.download(currentDownload, from: source, operationId: operationId)
            }
            activeOperation = ActiveChapterOperation(
                id: operationId,
                downloadId: currentDownload.uuid,
                chapter: chapterId,
                task: operationTask
            )
            await operationTask.value
            if activeOperation?.id == operationId {
                activeOperation = nil
            }
        }
    }

    struct NetworkPage {
        let url: URL
        let context: PageContext?
        let targetPath: URL
        /// The page's position in the chapter, one-based, which is the number it is stored under.
        let pageNumber: Int
    }

    /// A finished page download, carrying the page it belongs to.
    ///
    /// A concurrent download hands results back in whatever order they finish, so a failure has to
    /// name its page rather than be inferred from how many have completed.
    struct PageDownloadResult {
        let page: NetworkPage
        let data: Data?
        let targetPath: URL?
    }

    // perform download
    private func download(
        _ download: Download,
        from source: AidokuRunner.Source,
        operationId: UUID
    ) async {
        guard
            isCurrentOperation(operationId),
            running,
            !finished,
            downloads.first == download
        else {
            return
        }

        resetCurrentChapterState()
        downloads[0].status = .downloading
        downloads[0].progress = 0

        let tmpDirectory = cache.tmpDirectory(for: download.chapterIdentifier)
        tmpDirectory.removeItem() // remove in case it exists from a previous failed download
        do {
            try FileManager.default.createDirectory(at: tmpDirectory, withIntermediateDirectories: true)
            guard tmpDirectory.isDirectory else {
                await handleStorageFailure(for: download, operationId: operationId)
                return
            }
        } catch {
            LogManager.logger.error("Failed to create temporary download directory (\(tmpDirectory)): \(error)")
            await handleStorageFailure(for: download, operationId: operationId)
            return
        }

        let language = download.chapter.language ?? source.languages.first
        let fetchedPages = ((try? await source.getPageList(
            manga: download.manga,
            chapter: download.chapter
        )) ?? []).map {
            $0.toOld(
                sourceId: source.key,
                chapterId: download.chapterIdentifier.chapterKey,
                language: language
            )
        }
        guard
            isCurrentOperation(operationId),
            running,
            !finished,
            downloads.first == download
        else {
            return
        }
        guard tmpDirectory.isDirectory else {
            await handleStorageFailure(for: download, operationId: operationId)
            return
        }
        pages = fetchedPages
        downloads[0].total = pages.count

        var networkPages: [NetworkPage] = []

        for (i, page) in pages.enumerated() {
            guard isCurrentOperation(operationId) else { return }
            guard tmpDirectory.isDirectory else {
                await handleStorageFailure(for: download, operationId: operationId)
                return
            }
            let pageNumber = String(format: "%03d", i + 1)
            let targetPath = tmpDirectory.appendingPathComponent(pageNumber)

            if let urlString = page.imageURL, let url = URL(string: urlString) {
                // add pages that require network requests to a concurrent queue
                networkPages.append(.init(
                    url: url,
                    context: page.context,
                    targetPath: targetPath,
                    pageNumber: i + 1
                ))
            } else {
                currentPage += 1
                do {
                    if let base64 = page.base64, let data = Data(base64Encoded: base64) {
                        try data.write(to: targetPath.appendingPathExtension("png"))
                    } else if let text = page.text, let data = text.data(using: .utf8) {
                        try data.write(to: targetPath.appendingPathExtension("txt"))
                    } else if let image = page.image {
                        let data = image.pngData()
                        try data?.write(to: targetPath.appendingPathExtension("png"))
                    }
                } catch {
                    failedPages += 1
                    failedPageNumbers.append(i + 1)
                    LogManager.logger.error("Error writing page data: \(error)")
                }
            }

            if page.hasDescription {
                var description = page.description
                if description == nil {
                    description = try? await source.getPageDescription(page: page.toNew())
                    guard isCurrentOperation(operationId) else { return }
                    guard tmpDirectory.isDirectory else {
                        await handleStorageFailure(for: download, operationId: operationId)
                        return
                    }
                }
                if let description {
                    let data = description.data(using: .utf8)
                    try? data?.write(to: targetPath.appendingPathExtension("desc.txt"))
                }
            }
        }

        let completedPages = await downloadNetworkPages(
            networkPages,
            for: download,
            from: source,
            tmpDirectory: tmpDirectory,
            operationId: operationId
        )
        guard completedPages else { return }

        // handle completion of the current download
        guard isCurrentOperation(operationId), currentPage == pages.count else { return }
        await handleChapterDownloadFinish(download: download, operationId: operationId)
    }

    private func downloadNetworkPages(
        _ networkPages: [NetworkPage],
        for download: Download,
        from source: AidokuRunner.Source,
        tmpDirectory: URL,
        operationId: UUID
    ) async -> Bool {
        if AppSettings.downloads.parallel.get() {
            // download pages from the network concurrently using a sliding window
            var cancelled = false
            var storageFailed = false
            await withTaskGroup(of: PageDownloadResult.self) { taskGroup in
                let groupSize = max(1, min(source.config?.maximumParallelRequests ?? Self.maxConcurrentPageTasks, Self.maxConcurrentPageTasks))
                var nextIndex = 0
                let initialCount = min(groupSize, networkPages.count)
                while nextIndex < initialCount {
                    let page = networkPages[nextIndex]
                    nextIndex += 1
                    taskGroup.addTask {
                        await self.downloadPage(page, source: source, tmpDirectory: tmpDirectory)
                    }
                }
                for await result in taskGroup {
                    guard self.isCurrentOperation(operationId) else {
                        cancelled = true
                        taskGroup.cancelAll()
                        break
                    }
                    guard tmpDirectory.isDirectory else {
                        storageFailed = true
                        taskGroup.cancelAll()
                        break
                    }
                    if nextIndex < networkPages.count {
                        let page = networkPages[nextIndex]
                        nextIndex += 1
                        taskGroup.addTask {
                            await self.downloadPage(page, source: source, tmpDirectory: tmpDirectory)
                        }
                    }
                    let pageFailed = !self.writeDownloadedPage(result)
                    self.incrementProgress(
                        for: download.uuid,
                        operationId: operationId,
                        failedPage: pageFailed ? result.page.pageNumber : nil
                    )
                }
            }
            if cancelled {
                return false
            }
            if storageFailed {
                await handleStorageFailure(for: download, operationId: operationId)
                return false
            }
        } else {
            // download pages from the network serially
            for page in networkPages {
                let result = await self.downloadPage(page, source: source, tmpDirectory: tmpDirectory)
                guard self.isCurrentOperation(operationId) else {
                    return false
                }
                guard tmpDirectory.isDirectory else {
                    await self.handleStorageFailure(for: download, operationId: operationId)
                    return false
                }
                let pageFailed = !self.writeDownloadedPage(result)
                self.incrementProgress(
                    for: download.uuid,
                    operationId: operationId,
                    failedPage: pageFailed ? page.pageNumber : nil
                )
            }
        }
        return true
    }

    private func writeDownloadedPage(_ result: PageDownloadResult) -> Bool {
        guard let data = result.data, let path = result.targetPath else {
            return false
        }
        do {
            try data.write(to: path)
            return true
        } catch {
            LogManager.logger.error("Error writing downloaded image: \(error)")
            return false
        }
    }

    // fetch a single page's data
    private func downloadPage(
        _ page: NetworkPage,
        source: AidokuRunner.Source,
        tmpDirectory: URL
    ) async -> PageDownloadResult {
        guard !Task.isCancelled else {
            return .init(page: page, data: nil, targetPath: nil)
        }
        let urlRequest = await source.getModifiedImageRequest(
            url: page.url,
            context: page.context
        )
        guard !Task.isCancelled else {
            return .init(page: page, data: nil, targetPath: nil)
        }

        let result = await self.fetchPageData(for: urlRequest, tmpDirectory: tmpDirectory)
        guard !Task.isCancelled else {
            return .init(page: page, data: nil, targetPath: nil)
        }

        var resultData: Data?
        var resultPath: URL?

        if source.features.processesPages {
            let image = result.flatMap { PlatformImage(data: $0.0) } ?? .mangaPlaceholder
            do {
                let pageInterceptor = PageInterceptorProcessor(source: source, pageContext: page.context)
                let container = ImageContainer(image: image, data: result?.0)
                let request = ImageRequest(
                    urlRequest: urlRequest,
                    userInfo: [.processesKey: true]
                )
                let newImage = try await pageInterceptor.processAsync(
                    container,
                    context: .init(
                        request: request,
                        response: .init(
                            container: container,
                            request: request,
                            urlResponse: result?.1 ?? (request.url ?? request.urlRequest?.url).flatMap {
                                HTTPURLResponse(
                                    url: $0,
                                    statusCode: 404,
                                    httpVersion: nil,
                                    headerFields: nil
                                )
                            }
                        ),
                        isCompleted: true
                    )
                )
                guard let newImage else {
                    throw DownloadError.pageProcessorFailed
                }
                resultData = newImage.pngData()
                resultPath = page.targetPath.appendingPathExtension("png")
            } catch {
                LogManager.logger.error("Error processing image: \(error)")
            }
        } else if let (data, res) = result {
            let fileExtention = self.guessFileExtension(response: res, defaultValue: "png")
            resultData = data
            resultPath = page.targetPath.appendingPathExtension(fileExtention)
        }

        return .init(page: page, data: resultData, targetPath: resultPath)
    }

    // fetch page data, retrying on any non-2xx HTTP response or network error
    private func fetchPageData(for urlRequest: URLRequest, tmpDirectory: URL) async -> (Data, URLResponse)? {
        var attempt = 0
        while true {
            guard !Task.isCancelled, tmpDirectory.exists else { return nil }
            let result = try? await URLSession.shared.data(for: urlRequest)
            guard !Task.isCancelled else { return nil }

            // response was okay, bail out
            if let result, self.isSuccessResponse(result.1) {
                return result
            }

            let statusCode = (result?.1 as? HTTPURLResponse)?.statusCode

            let reason = switch statusCode {
                case 429: "rate limited (HTTP 429)"
                case let statusCode?: "HTTP \(statusCode)"
                case nil: "network error"
            }

            let isRetryable = statusCode.map(self.isRetryableStatus) ?? true

            guard isRetryable, attempt < Self.maxPageRetries else {
                LogManager.logger.error("Failed to download image (\(reason)): \(urlRequest)")
                return nil
            }

            // honor the server's Retry-After when present, otherwise use exponential backoff
            let (delay, waitSource): (TimeInterval, String) = if let retryAfter = self.retryDelay(from: result?.1) {
                (retryAfter, "Retry-After")
            } else {
                (Self.backoffDelay(forAttempt: attempt), "backoff")
            }
            LogManager.logger.warn("Image download \(reason), retrying in \(Int(delay))s via \(waitSource): \(urlRequest)")

            // stop retrying if the download was cancelled
            guard tmpDirectory.exists else { return nil }
            do {
                try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            } catch {
                return nil // task cancelled during backoff
            }
            guard tmpDirectory.exists else { return nil }

            attempt += 1
        }
    }

    private func incrementProgress(
        for downloadId: UUID,
        operationId: UUID,
        failedPage: Int? = nil
    ) {
        guard
            isCurrentOperation(operationId),
            let downloadIndex = downloads.firstIndex(where: { $0.uuid == downloadId })
        else {
            return
        }
        currentPage += 1
        downloads[downloadIndex].progress = currentPage
        let download = downloads[downloadIndex]
        Task {
            await delegate?.downloadProgressChanged(download: download)
        }
        if let failedPage {
            failedPages += 1
            failedPageNumbers.append(failedPage)
        }
    }

    private func handleChapterDownloadFinish(download: Download, operationId: UUID) async {
        guard isCurrentOperation(operationId) else { return }
        let tmpDirectory = cache.tmpDirectory(for: download.chapterIdentifier)

        if failedPages == pages.count {
            // the entire chapter failed to download, skip adding to cache and cancel
            tmpDirectory.removeItem()
            if let downloadIndex = downloads.firstIndex(where: { $0 == download }) {
                downloads[downloadIndex].status = .cancelled
                downloads.remove(at: downloadIndex)
                await delegate?.downloadCancelled(download: download)
            }
            LogManager.logger.error("Chapter failed to download: \(download.chapter.formattedTitle())")
        } else if failedPages > 0 {
            LogManager.logger.error(
                "Chapter downloaded with \(failedPages) failed page\(failedPages == 1 ? "" : "s"): \(download.chapter.formattedTitle())"
            )

            // save metadata for failed download in downloads view
            await DownloadManager.shared.saveChapterMetadata(manga: download.manga, chapter: download.chapter, to: tmpDirectory)
            guard isCurrentOperation(operationId) else { return }
            guard tmpDirectory.isDirectory else {
                await handleStorageFailure(for: download, operationId: operationId)
                return
            }

            markFailed(tmpDirectory: tmpDirectory)

            if let downloadIndex = downloads.firstIndex(where: { $0 == download }) {
                downloads[downloadIndex].status = .failed
                let failed = downloads.remove(at: downloadIndex)
                await delegate?.downloadFailed(download: failed)
            }
        } else {
            // Save chapter metadata after successful download
            await DownloadManager.shared.saveChapterMetadata(manga: download.manga, chapter: download.chapter, to: tmpDirectory)
            guard isCurrentOperation(operationId) else { return }
            guard tmpDirectory.isDirectory else {
                await handleStorageFailure(for: download, operationId: operationId)
                return
            }

            let directory = cache.directory(for: download.chapterIdentifier)
            do {
                try FileManager.default.moveItem(at: tmpDirectory, to: directory)

                if AppSettings.downloads.compress.get() {
                    try FileManager.default.zipItem(at: directory, to: directory.appendingPathExtension("cbz"), shouldKeepParent: false)
                    directory.removeItem()
                }
            } catch {
                LogManager.logger.error("Error moving temporary download directory (\(tmpDirectory)) to final location: \(error)")
                directory.removeItem()
                directory.appendingPathExtension("cbz").removeItem()
                await handleStorageFailure(for: download, operationId: operationId)
                return
            }

            await cache.add(chapter: download.chapterIdentifier)
            guard isCurrentOperation(operationId) else { return }

            // save manga cover if not already present
            let mangaDirectory = cache.directory(for: download.mangaIdentifier)
            let coverPath = mangaDirectory.appendingPathComponent("cover.png")
            if
                !coverPath.exists,
                let coverUrl = download.manga.cover.flatMap({ URL(string: $0) }),
                let source = await SourceManager.shared.source(for: download.chapterIdentifier.sourceKey)
            {
                let request = await source.getModifiedImageRequest(url: coverUrl, context: nil)
                let result = try? await URLSession.shared.data(for: request)
                if !Task.isCancelled, isCurrentOperation(operationId), let data = result?.0, self.isSuccessResponse(result?.1) {
                    try? data.write(to: coverPath)
                }
            }

            guard isCurrentOperation(operationId) else { return }
            if let downloadIndex = downloads.firstIndex(where: { $0 == download }) {
                downloads[downloadIndex].status = .finished
                downloads.remove(at: downloadIndex)
                await delegate?.downloadFinished(download: download)
            }
        }
        if isCurrentOperation(operationId) {
            resetCurrentChapterState()
        }
    }

    private func handleStorageFailure(for download: Download, operationId: UUID) async {
        guard isCurrentOperation(operationId) else { return }
        cache.tmpDirectory(for: download.chapterIdentifier).removeItem()
        resetCurrentChapterState()
        if let downloadIndex = downloads.firstIndex(where: { $0 == download }) {
            var failed = downloads.remove(at: downloadIndex)
            failed.status = .failed
            await delegate?.downloadFailed(download: failed)
        }
    }

    // store file with failed pages in failed download directory
    private func markFailed(tmpDirectory: URL) {
        let marker = cache.failureMarker(inTmpDirectory: tmpDirectory)
        do {
            try JSONEncoder().encode(failedPageNumbers.sorted()).write(to: marker)
        } catch {
            LogManager.logger.error("Error marking failed download (\(tmpDirectory)): \(error)")
        }
    }
}

// MARK: Utility
extension DownloadTask {
    private nonisolated func isSuccessResponse(_ response: URLResponse?) -> Bool {
        guard let httpResponse = response as? HTTPURLResponse else { return true }

        // redirect are followed by URLSession
        return (200..<300).contains(httpResponse.statusCode)
    }

    private nonisolated func isRetryableStatus(_ statusCode: Int) -> Bool {
        statusCode == 429 || (500...599).contains(statusCode)
    }

    // exponential backoff
    private nonisolated static func backoffDelay(forAttempt attempt: Int) -> TimeInterval {
        min(maxRetryDelay, retryBaseDelay * pow(2, Double(attempt)))
    }

    private nonisolated static let retryAfterDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter
    }()

    private nonisolated func retryDelay(from response: URLResponse?) -> TimeInterval? {
        guard
            let httpResponse = response as? HTTPURLResponse,
            let value = httpResponse.value(forHTTPHeaderField: "Retry-After")?
                .trimmingCharacters(in: .whitespaces),
            !value.isEmpty
        else {
            return nil
        }

        // Retry-After: <delay-seconds>
        if let seconds = TimeInterval(value) {
            return min(Self.maxRetryDelay, max(0, seconds))
        }

        // Retry-After: <http-date> (e.g. "Wed, 21 Oct 2015 07:28:00 GMT")
        if let date = Self.retryAfterDateFormatter.date(from: value) {
            return min(Self.maxRetryDelay, max(0, date.timeIntervalSinceNow))
        }

        return nil
    }

    private nonisolated func guessFileExtension(response: URLResponse, defaultValue: String) -> String {
        if
            let suggestedFilename = response.suggestedFilename,
            !suggestedFilename.isEmpty,
            let pathExtension = URL(string: suggestedFilename)?.pathExtension,
            LocalFileManager.allowedImageExtensions.contains(pathExtension.lowercased())
        {
            return pathExtension
        }
        if
            let mimeType = response.mimeType,
            let type = UTType(mimeType: mimeType),
            let pathExtension = type.preferredFilenameExtension,
            LocalFileManager.allowedImageExtensions.contains(pathExtension)
        {
            return pathExtension
        }
        return defaultValue
    }
}
