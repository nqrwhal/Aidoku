//
//  SearchContentView+ViewModel.swift
//  Aidoku
//
//  Created by Skitty on 11/14/25.
//

import AidokuRunner
import SwiftUI

extension SearchContentView {
    @MainActor
    class ViewModel: ObservableObject {
        struct SearchResult: Identifiable, Equatable {
            let source: AidokuRunner.Source
            let result: AidokuRunner.MangaPageResult
            let links: [AidokuRunner.HomeComponent.Value.Link]
            let entriesHash: Int

            var id: String { source.id }

            init(source: AidokuRunner.Source, result: AidokuRunner.MangaPageResult) {
                self.source = source
                self.result = result
                self.links = result.entries.map { $0.intoLink() }
                var hasher = Hasher()
                for entry in result.entries {
                    hasher.combine(entry)
                }
                self.entriesHash = hasher.finalize()
            }

            static func == (lhs: SearchResult, rhs: SearchResult) -> Bool {
                lhs.id == rhs.id
            }
        }

        var sources: [AidokuRunner.Source] = []
        var filters: [FilterValue] = []

        @Published var results: [SearchResult] = []
        @Published var history: [String] = []
        @Published var isLoading: Bool = false

        static let maxHistoryEntries = 20

        private var searchQuery: String = ""
        private var searchTask: Task<Void, Never>?

        var resultsIsEmpty: Bool {
            !results.contains(where: { !$0.result.entries.isEmpty })
        }

        init() {
            history = UserDefaults.standard.stringArray(forKey: "Search.history") ?? []
        }
    }
}

extension SearchContentView.ViewModel {
    func search(query: String, delay: Bool) {
        if !delay {
            updateHistory(query: query)
        }

        if query.isEmpty {
            searchTask?.cancel()
            searchQuery = ""
            isLoading = false
            return
        }

        guard searchQuery != query else { return }
        searchTask?.cancel()
        isLoading = true
        searchTask = Task {
            if delay {
                try? await Task.sleep(nanoseconds: 3_000_000_000) // wait 1s
            }
            guard !Task.isCancelled else { return }
            searchQuery = query
            await fetchData(query: query)
        }
    }

    func clearHistory() {
        UserDefaults.standard.removeObject(forKey: "Search.history")
        withAnimation {
            history = []
        }
    }

    func removeHistory(item: String) {
        if let index = history.firstIndex(of: item) {
            withAnimation {
                _ = history.remove(at: index)
            }
            UserDefaults.standard.set(history, forKey: "Search.history")
        }
    }

    func updateFilters(_ filters: [FilterValue]) {
        self.filters = filters
        if !searchQuery.isEmpty {
            searchTask?.cancel()
            searchTask = Task {
                isLoading = true

                let filteredSources: [AidokuRunner.Source] = filteredSources()
                let filteredSourceKeys = Set(filteredSources.map(\.key))

                // remove filtered out sources
                results.removeAll { !filteredSourceKeys.contains($0.source.key) }

                // add sources that weren't included before
                let existingResultKeys = Set(results.map(\.source.key))
                let newSources = filteredSources.filter { !existingResultKeys.contains($0.key) }
                await appendFetchedData(query: searchQuery, sources: newSources)
            }
        }
    }
}

extension SearchContentView.ViewModel {
    private func updateHistory(query: String) {
        guard !query.isEmpty else { return }

        var newHistory = history

        if let index = newHistory.firstIndex(of: query) {
            newHistory.remove(at: index)
        }
        newHistory.append(query)

        if newHistory.count > Self.maxHistoryEntries {
            newHistory.remove(at: 0)
        }

        UserDefaults.standard.set(newHistory, forKey: "Search.history")
        withAnimation {
            history = newHistory
        }
    }

    private func filteredSources() -> [AidokuRunner.Source] {
        guard !filters.isEmpty else { return sources }

        var ratingChecks: [(included: Set<SourceContentRating>, excluded: Set<SourceContentRating>)] = []
        var languageChecks: [(included: Set<String>, excluded: Set<String>)] = []
        var sourceKeyChecks: [(included: Set<String>, excluded: Set<String>)] = []

        for filter in filters {
            guard case let .multiselect(id, included, excluded) = filter else { continue }
            switch id {
                case "contentRating":
                    let inc = Set(included.compactMap { SourceContentRating(string: $0) })
                    let exc = Set(excluded.compactMap { SourceContentRating(string: $0) })
                    if !inc.isEmpty || !exc.isEmpty {
                        ratingChecks.append((inc, exc))
                    }
                case "languages":
                    let inc = Set(included)
                    let exc = Set(excluded)
                    if !inc.isEmpty || !exc.isEmpty {
                        languageChecks.append((inc, exc))
                    }
                case "sources":
                    let inc = Set(included)
                    let exc = Set(excluded)
                    if !inc.isEmpty || !exc.isEmpty {
                        sourceKeyChecks.append((inc, exc))
                    }
                default:
                    continue
            }
        }

        if ratingChecks.isEmpty && languageChecks.isEmpty && sourceKeyChecks.isEmpty {
            return sources
        }

        return sources.filter { source in
            if !ratingChecks.isEmpty {
                let sourceRating = source.contentRating
                for check in ratingChecks {
                    if !check.included.isEmpty && !check.included.contains(sourceRating) {
                        return false
                    } else if !check.excluded.isEmpty && check.excluded.contains(sourceRating) {
                        return false
                    }
                }
            }
            if !sourceKeyChecks.isEmpty {
                let sourceKey = source.key
                for check in sourceKeyChecks {
                    if !check.included.isEmpty && !check.included.contains(sourceKey) {
                        return false
                    } else if !check.excluded.isEmpty && check.excluded.contains(sourceKey) {
                        return false
                    }
                }
            }
            if !languageChecks.isEmpty {
                let sourceLanguages = source.getSelectedLanguages()
                for check in languageChecks {
                    if !check.included.isEmpty && !sourceLanguages.contains(where: { check.included.contains($0) }) {
                        return false
                    } else if !check.excluded.isEmpty && sourceLanguages.contains(where: { check.excluded.contains($0) }) {
                        return false
                    }
                }
            }
            return true
        }
    }

    private func fetchData(query: String) async {
        results = []

        guard !query.isEmpty else { return }

        let sources = filteredSources()
        await appendFetchedData(query: query, sources: sources)
    }

    private func appendFetchedData(query: String, sources: [AidokuRunner.Source]) async {
        // sources freeze if we run too many tasks concurrently, so we limit it
        let maxConcurrentTasks = 3

        await withTaskGroup(of: (AidokuRunner.Source, AidokuRunner.MangaPageResult?).self) { group in
            // add the initial tasks to the group
            for i in 0..<min(sources.count, maxConcurrentTasks) {
                let source = sources[i]
                group.addTask {
                    (source, try? await source.getSearchMangaList(query: query, page: 1, filters: []))
                }
            }

            var index = maxConcurrentTasks
            while let (source, result) = await group.next() {
                if index < sources.count {
                    // once a task completes, we can start a new one if there are still sources left
                    let source = sources[index]
                    group.addTask {
                        (source, try? await source.getSearchMangaList(query: query, page: 1, filters: []))
                    }
                    index += 1
                }
                if let result {
                    guard !Task.isCancelled else { return }
                    results.append(.init(source: source, result: result))
                }
            }
        }

        isLoading = false
    }
}
