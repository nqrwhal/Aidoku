//
//  ReaderPagePrefetcher.swift
//  Aidoku
//
//  Created by Amqx on 8/26/26.
//

import AidokuRunner
import Foundation
import Nuke

/// Fetches page image data into the disk cache before a page view exists to display them.
@MainActor
final class ReaderPagePrefetcher {
    private let prefetcher = ImagePrefetcher(pipeline: .shared, destination: .diskCache)

    /// The number of pages already handed to the prefetcher, per chapter key.
    private var prefetchedCounts: [String: Int] = [:]
    /// Incremented on reset, to drop fetches that were being prepared at the time.
    private var generation = 0

    /// Fetch the first `count` pages of a chapter, skipping any that were already requested.
    func prefetch(
        pages: [Page],
        count: Int,
        chapterKey: String,
        sourceKey: String,
        startIndex: Int = 0
    ) async {
        let target = min(count, pages.count)
        let start = max(startIndex, prefetchedCounts[chapterKey] ?? 0)
        guard target > start else { return }
        // mark these as requested up front, since building the requests suspends
        prefetchedCounts[chapterKey] = target

        let generation = generation
        let source = await SourceManager.shared.source(for: sourceKey)

        for page in pages[start..<target] {
            guard generation == self.generation else { return }
            guard
                page.image == nil,
                page.zipURL == nil,
                let imageURL = page.imageURL,
                let url = URL(string: imageURL),
                !url.isFileURL
            else { continue }
            let request = await ReaderPageView.imageRequest(
                url: url,
                context: page.context,
                source: source,
                includeProcessors: false
            )
            guard generation == self.generation else { return }
            prefetcher.startPrefetching(with: [request])
        }
    }

    /// Cancel outstanding fetches and forget what's been requested.
    func reset() {
        generation += 1
        prefetcher.stopPrefetching()
        prefetchedCounts.removeAll()
    }
}
