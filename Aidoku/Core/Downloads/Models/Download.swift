//
//  Download.swift
//  Aidoku
//
//  Created by Skitty on 5/14/22.
//

import AidokuRunner
import Foundation

enum DownloadStatus: Int, Codable {
    case none = 0
    case queued
    case downloading
    case paused
    case cancelled
    case finished
    case failed
}

struct Download: Equatable, Sendable, Codable {
    var uuid = UUID()
    var mangaIdentifier: MangaIdentifier { chapterIdentifier.mangaIdentifier }
    let chapterIdentifier: ChapterIdentifier

    var status: DownloadStatus = .queued

    var progress: Int = 0
    var total: Int = 0

    var manga: AidokuRunner.Manga
    var chapter: AidokuRunner.Chapter

    enum CodingKeys: String, CodingKey {
        case uuid
        case chapterIdentifier
        case status
        case progress
        case total
        case manga
        case chapter
    }

    init(
        uuid: UUID = UUID(),
        chapterIdentifier: ChapterIdentifier,
        status: DownloadStatus = .queued,
        progress: Int = 0,
        total: Int = 0,
        manga: AidokuRunner.Manga,
        chapter: AidokuRunner.Chapter
    ) {
        self.uuid = uuid
        self.chapterIdentifier = chapterIdentifier
        self.status = status
        self.progress = progress
        self.total = total
        self.manga = manga
        self.chapter = chapter
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.uuid = try container.decodeIfPresent(UUID.self, forKey: .uuid) ?? UUID()
        self.chapterIdentifier = try container.decode(ChapterIdentifier.self, forKey: .chapterIdentifier)
        self.status = try container.decodeIfPresent(DownloadStatus.self, forKey: .status) ?? .queued
        self.progress = try container.decodeIfPresent(Int.self, forKey: .progress) ?? 0
        self.total = try container.decodeIfPresent(Int.self, forKey: .total) ?? 0
        self.manga = try container.decode(AidokuRunner.Manga.self, forKey: .manga)
        self.chapter = try container.decode(AidokuRunner.Chapter.self, forKey: .chapter)
    }

    static func == (lhs: Download, rhs: Download) -> Bool {
        lhs.uuid == rhs.uuid && lhs.chapterIdentifier == rhs.chapterIdentifier
    }

    static func from(
        manga: AidokuRunner.Manga,
        chapter: AidokuRunner.Chapter,
        status: DownloadStatus = .queued
    ) -> Download {
        Download(
            chapterIdentifier: .init(sourceKey: manga.sourceKey, mangaKey: manga.key, chapterKey: chapter.key),
            status: status,
            manga: manga,
            chapter: chapter
        )
    }
}

extension Download: Identifiable {
    var id: ChapterIdentifier { chapterIdentifier }
}
