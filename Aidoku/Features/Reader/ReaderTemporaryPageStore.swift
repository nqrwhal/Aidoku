//
//  ReaderTemporaryPageStore.swift
//  Aidoku
//
//  Created by skitty on 8/23/26.
//

import AidokuRunner
import Foundation
import ZIPFoundation

actor ReaderTemporaryPageStore {
    private static let sessionsDirectory = FileManager.default.cachesDirectory
        .appendingPathComponent("ReaderSessions", isDirectory: true)

    private let directory: URL

    private struct ArchiveEntryKey: Hashable {
        let archiveURL: URL
        let path: String
    }

    private struct CachedArchive {
        let url: URL
        let archive: Archive
        let exactEntries: [String: Entry]
        let normalizedEntries: [String: Entry]

        init(url: URL, archive: Archive) {
            self.url = url
            self.archive = archive
            var exact: [String: Entry] = [:]
            var normalized: [String: Entry] = [:]
            for entry in archive {
                let entryPath = entry.path
                if exact[entryPath] == nil {
                    exact[entryPath] = entry
                }
                let stripped = entryPath.hasPrefix("./") ? String(entryPath.dropFirst(2)) : entryPath
                let lowerStripped = stripped.lowercased()
                if normalized[lowerStripped] == nil {
                    normalized[lowerStripped] = entry
                }
                if stripped.contains("%"), let decoded = stripped.removingPercentEncoding {
                    let lowerDecoded = decoded.lowercased()
                    if normalized[lowerDecoded] == nil {
                        normalized[lowerDecoded] = entry
                    }
                }
            }
            self.exactEntries = exact
            self.normalizedEntries = normalized
        }

        func entry(at path: String) -> Entry? {
            if let entry = exactEntries[path] {
                return entry
            }
            return normalizedEntries[path.lowercased()]
        }
    }

    private static let maxCachedArchives = 3
    private var extractedArchiveEntries: [ArchiveEntryKey: URL] = [:]
    private var cachedArchives: [CachedArchive] = []

    init() {
        directory = Self.sessionsDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        directory.createDirectory()
    }

    private func cachedArchive(for archiveURL: URL) throws -> CachedArchive {
        if let index = cachedArchives.firstIndex(where: { $0.url == archiveURL }) {
            let cached = cachedArchives[index]
            if index != cachedArchives.count - 1 {
                cachedArchives.remove(at: index)
                cachedArchives.append(cached)
            }
            return cached
        }

        let archive = try Archive(url: archiveURL, accessMode: .read)
        let cached = CachedArchive(url: archiveURL, archive: archive)
        if cachedArchives.count >= Self.maxCachedArchives {
            cachedArchives.removeFirst()
        }
        cachedArchives.append(cached)
        return cached
    }

    func store(
        _ image: PlatformImage,
        chapterKey: String,
        pageIndex: Int
    ) -> URL? {
        guard let data = image.pngData() else {
            return nil
        }

        let fileExtension = "png"
        let filename = "\(chapterKey.hashValue)-\(pageIndex).\(fileExtension)"
        let url = directory.appendingPathComponent(filename)

        do {
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }

    func storeArchiveEntry(
        from archiveURL: URL,
        path: String
    ) -> URL? {
        let key = ArchiveEntryKey(archiveURL: archiveURL, path: path)

        if let cachedURL = extractedArchiveEntries[key], cachedURL.exists {
            return cachedURL
        }

        let fileExtension = URL(fileURLWithPath: path).pathExtension
        let fileURL = directory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension(fileExtension)

        do {
            let cached = try cachedArchive(for: archiveURL)
            guard let entry = cached.entry(at: path) else {
                return nil
            }

            // set 250mb limit per page
            let maxPageSize = 250 * 1024 * 1024
            guard entry.uncompressedSize <= maxPageSize else {
                let size = ByteCountFormatter.string(fromByteCount: Int64(entry.uncompressedSize), countStyle: .file)
                LogManager.logger.error("Skipping oversized archive entry: \(path) (\(size))")
                return nil
            }

            _ = try cached.archive.extract(entry, to: fileURL, skipCRC32: true)
            extractedArchiveEntries[key] = fileURL

            return fileURL
        } catch {
            LogManager.logger.error("Failed to extract archive entry \(path): \(error)")
            fileURL.removeItem()
            return nil
        }
    }

    func removeAll() {
        cachedArchives.removeAll()
        extractedArchiveEntries.removeAll()
        directory.removeItem()
    }

    static func removeAllSessions() {
        let fm = FileManager.default
        guard fm.fileExists(atPath: sessionsDirectory.path) else { return }
        let trashURL = fm.cachesDirectory.appendingPathComponent("ReaderSessions-cleanup-\(UUID().uuidString)", isDirectory: true)
        do {
            try fm.moveItem(at: sessionsDirectory, to: trashURL)
            Task.detached(priority: .utility) {
                try? FileManager.default.removeItem(at: trashURL)
            }
        } catch {
            Task.detached(priority: .utility) {
                try? FileManager.default.removeItem(at: sessionsDirectory)
            }
        }
    }
}
