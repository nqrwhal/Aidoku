//
//  FileManager.swift
//  Aidoku
//
//  Created by Skitty on 1/10/22.
//

import Foundation

extension URL {
    fileprivate static let invalidDirectoryCharacters: CharacterSet = {
        var invalidCharacters = CharacterSet(charactersIn: ":/")
        invalidCharacters.formUnion(.newlines)
        invalidCharacters.formUnion(.illegalCharacters)
        invalidCharacters.formUnion(.controlCharacters)
        return invalidCharacters
    }()

    var exists: Bool {
        FileManager.default.fileExists(atPath: path)
    }

    var contents: [URL] {
        (try? FileManager.default.contentsOfDirectory(
            at: self,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: .skipsHiddenFiles
        )) ?? []
    }

    /// Directory contents with hidden entries included.
    var contentsIncludingHidden: [URL] {
        (try? FileManager.default.contentsOfDirectory(
            at: self,
            includingPropertiesForKeys: [.isDirectoryKey]
        )) ?? []
    }

    var isDirectory: Bool {
        (try? resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
    }

    var contentsByDateModified: [URL] {
        if let urls = try? FileManager.default.contentsOfDirectory(
            at: self,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ) {
            return urls
                .map { ($0, (try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast) }
                .sorted { $0.1 > $1.1 }
                .map(\.0)
        }
        return self.contents
    }

    func createDirectory() {
        try? FileManager.default.createDirectory(at: self, withIntermediateDirectories: true, attributes: nil)
    }

    func removeItem() {
        try? FileManager.default.removeItem(at: self)
    }

    func appendingSafePathComponent(_ pathComponent: String) -> URL {
        self.appendingPathComponent(pathComponent.directoryName)
    }

    func append(path: String) -> URL {
        if #available(iOS 16.0, macOS 13.0, *) {
            return appending(path: path)
        } else {
            var url = self
            for component in path.split(separator: "/") {
                url = url.appendingPathComponent(String(component))
            }
            return url
        }
    }
}

extension FileManager {
    private static let cachedDocumentDirectory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    private static let cachedApplicationSupportDirectory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    private static let cachedCachesDirectory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]

    var documentDirectory: URL {
        self === FileManager.default
            ? Self.cachedDocumentDirectory
            : urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    var applicationSupportDirectory: URL {
        self === FileManager.default
            ? Self.cachedApplicationSupportDirectory
            : urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    }

    var cachesDirectory: URL {
        self === FileManager.default
            ? Self.cachedCachesDirectory
            : urls(for: .cachesDirectory, in: .userDomainMask)[0]
    }

    func moveFiles(in sourceDirectory: URL, to destinationDirectory: URL) {
        if !destinationDirectory.exists {
            destinationDirectory.createDirectory()
        }

        let oldFileURLs = try? contentsOfDirectory(at: sourceDirectory, includingPropertiesForKeys: nil, options: [])

        for fileURL in oldFileURLs ?? [] {
            let destinationURL = destinationDirectory.appendingPathComponent(fileURL.lastPathComponent)
            try? moveItem(at: fileURL, to: destinationURL)
        }
    }

    func folderSize(at url: URL) -> Int64 {
        let keys: [URLResourceKey] = [
            .isRegularFileKey,
            .totalFileAllocatedSizeKey,
            .fileAllocatedSizeKey,
            .totalFileSizeKey,
            .fileSizeKey
        ]
        guard let enumerator = self.enumerator(
            at: url,
            includingPropertiesForKeys: keys,
            options: [],
            errorHandler: nil
        ) else {
            return 0
        }

        let keySet = Set(keys)
        var size: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: keySet), values.isRegularFile == true else {
                continue
            }
            size += Int64(
                values.totalFileAllocatedSize
                    ?? values.fileAllocatedSize
                    ?? values.totalFileSize
                    ?? values.fileSize
                    ?? 0
            )
        }
        return size
    }

    func createTemporaryDirectory() -> URL? {
        let temporaryDirectory = self.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(
                at: temporaryDirectory,
                withIntermediateDirectories: true
            )
            return temporaryDirectory
        } catch {
            LogManager.logger.error("Failed to create temporary source directory: \(error)")
            return nil
        }
    }
}

extension String {
    var directoryName: String {
        if utf8.allSatisfy({ $0 >= 0x20 && $0 < 0x7F && $0 != 0x2F && $0 != 0x3A }) {
            return self
        }
        return self.components(separatedBy: URL.invalidDirectoryCharacters).joined()
    }
}
