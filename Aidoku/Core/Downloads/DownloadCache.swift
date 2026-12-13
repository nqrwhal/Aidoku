//
//  DownloadCache.swift
//  Aidoku
//
//  Created by Skitty on 5/13/22.
//

import Foundation

// cache of downloads directory contents on the filesystem
// TODO: should probably be reloaded every once in a while so we can recheck filesystem for user modifications
@MainActor
class DownloadCache {
    struct Directory {
        var url: URL
        var subdirectories: [String: Directory] = [:]
    }

    private var rootDirectory = Directory(url: DownloadManager.directory)
    private var loaded = false

    // create cache from filesystem
    private func load() {
        rootDirectory.subdirectories = [:]
        for sourceDirectory in DownloadManager.directory.contents where sourceDirectory.isDirectory {
            let sourceName = sourceDirectory.lastPathComponent
            var mangaDirectories: [String: Directory] = [:]
            for mangaDirectory in sourceDirectory.contents where mangaDirectory.isDirectory {
                var chapterDirectories: [String: Directory] = [:]
                for chapterFileOrDirectory in mangaDirectory.contents {
                    guard
                        (chapterFileOrDirectory.isDirectory || chapterFileOrDirectory.pathExtension == "cbz")
                            && !chapterFileOrDirectory.lastPathComponent.hasPrefix(Self.tmpDirectoryPrefix)
                    else {
                        continue
                    }
                    let key = if chapterFileOrDirectory.pathExtension.isEmpty {
                        chapterFileOrDirectory.lastPathComponent
                    } else {
                        chapterFileOrDirectory.deletingPathExtension().lastPathComponent
                    }
                    chapterDirectories[key] = Directory(url: chapterFileOrDirectory)
                }
                mangaDirectories[mangaDirectory.lastPathComponent] = Directory(
                    url: mangaDirectory,
                    subdirectories: chapterDirectories
                )
            }
            rootDirectory.subdirectories[sourceName] = Directory(
                url: sourceDirectory,
                subdirectories: mangaDirectories
            )
        }
        loaded = true
    }

    // add chapter to directory cache
    func add(chapter: ChapterIdentifier) {
        if !loaded { load() }
        let sourceKey = chapter.sourceKey.directoryName
        let mangaKey = chapter.mangaKey.directoryName
        let chapterKey = chapter.chapterKey.directoryName
        let sourceDirectoryURL = DownloadManager.directory.appendingPathComponent(sourceKey)
        if rootDirectory.subdirectories[sourceKey] == nil {
            rootDirectory.subdirectories[sourceKey] = Directory(url: sourceDirectoryURL)
        }
        if rootDirectory.subdirectories[sourceKey]?.subdirectories[mangaKey] == nil {
            rootDirectory.subdirectories[sourceKey]?.subdirectories[mangaKey] = Directory(
                url: sourceDirectoryURL.appendingPathComponent(mangaKey)
            )
        }
        if rootDirectory.subdirectories[sourceKey]?.subdirectories[mangaKey]?.subdirectories[chapterKey] == nil {
            rootDirectory.subdirectories[sourceKey]?.subdirectories[mangaKey]?.subdirectories[chapterKey] = Directory(
                url: directory(for: chapter)
            )
        }
    }

    func remove(manga: MangaIdentifier) {
        rootDirectory.subdirectories[manga.sourceKey.directoryName]?
            .subdirectories[manga.mangaKey.directoryName] = nil
    }

    func remove(chapter: ChapterIdentifier) {
        rootDirectory.subdirectories[chapter.sourceKey.directoryName]?
            .subdirectories[chapter.mangaKey.directoryName]?
            .subdirectories[chapter.chapterKey.directoryName] = nil
    }

    func remove(chapters: [ChapterIdentifier]) {
        for chapter in chapters {
            remove(chapter: chapter)
        }
    }

    func removeAll() {
        DownloadManager.directory.removeItem()
        rootDirectory.subdirectories = [:]
    }
}

extension DownloadCache {
    // check if a chapter has a download directory
    func isChapterDownloaded(identifier: ChapterIdentifier) -> Bool {
        if !loaded { load() }
        guard
            let sourceDirectory = rootDirectory.subdirectories[identifier.sourceKey.directoryName],
            let mangaDirectory = sourceDirectory.subdirectories[identifier.mangaKey.directoryName]
        else {
            return false
        }
        return mangaDirectory.subdirectories[identifier.chapterKey.directoryName] != nil
    }

    // return the set of downloaded chapter directory names for a manga in a single lookup
    func downloadedChapterKeys(for identifier: MangaIdentifier) -> Set<String> {
        if !loaded { load() }
        guard
            let sourceDirectory = rootDirectory.subdirectories[identifier.sourceKey.directoryName],
            let mangaDirectory = sourceDirectory.subdirectories[identifier.mangaKey.directoryName]
        else {
            return []
        }
        return Set(mangaDirectory.subdirectories.keys)
    }

    // check if any chapter subdirectories exist
    func hasDownloadedChapter(from identifier: MangaIdentifier) -> Bool {
        if !loaded { load() }
        guard
            let sourceDirectory = rootDirectory.subdirectories[identifier.sourceKey.directoryName],
            let mangaDirectory = sourceDirectory.subdirectories[identifier.mangaKey.directoryName]
        else {
            return false
        }
        return mangaDirectory.subdirectories.contains { !$0.value.url.lastPathComponent.hasPrefix(".tmp") }
    }
}

// MARK: Directory Provider
extension DownloadCache {
    nonisolated func directory(sourceKey: String) -> URL {
        DownloadManager.directory
            .appendingSafePathComponent(sourceKey)
    }

    nonisolated func directory(for manga: MangaIdentifier) -> URL {
        DownloadManager.directory
            .appendingSafePathComponent(manga.sourceKey)
            .appendingSafePathComponent(manga.mangaKey)
    }

    nonisolated func directory(for chapter: ChapterIdentifier) -> URL {
        DownloadManager.directory
            .appendingSafePathComponent(chapter.sourceKey)
            .appendingSafePathComponent(chapter.mangaKey)
            .appendingSafePathComponent(chapter.chapterKey)
    }

    /// Prefix of the directory a chapter is downloaded into before it is promoted to a chapter.
    nonisolated static let tmpDirectoryPrefix = ".tmp_"

    nonisolated func tmpDirectory(for chapter: ChapterIdentifier) -> URL {
        DownloadManager.directory
            .appendingSafePathComponent(chapter.sourceKey)
            .appendingSafePathComponent(chapter.mangaKey)
            .appendingSafePathComponent("\(Self.tmpDirectoryPrefix)\(chapter.chapterKey)")
    }

    // marker file for failed downloads, which is contained inside a .tmp directory
    nonisolated static let failureMarkerName = ".failed"

    nonisolated func failureMarker(inTmpDirectory directory: URL) -> URL {
        directory.appendingPathComponent(Self.failureMarkerName)
    }

    /// Whether a staging directory holds a download that failed rather than one still running.
    nonisolated func hasFailureMarker(inTmpDirectory directory: URL) -> Bool {
        failureMarker(inTmpDirectory: directory).exists
    }
}
