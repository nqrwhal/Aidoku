//
//  LibraryViewModel.swift
//  Aidoku (iOS)
//
//  Created by Skitty on 7/25/22.
//

import AidokuRunner
import CoreData
import UIKit

@MainActor
class LibraryViewModel {
    var manga: [MangaInfo] = []
    var pinnedManga: [MangaInfo] = []
    var sourceKeys: [String] = []

    // temporary storage when searching
    private var searchQuery: String = ""
    private var storedManga: [MangaInfo]?
    private var storedPinnedManga: [MangaInfo]?

    enum PinType: String, CaseIterable {
        case none
        case unread
        case updatedChapters

        var title: String {
            switch self {
                case .none: NSLocalizedString("PIN_DISABLED")
                case .unread: NSLocalizedString("PIN_UNREAD")
                case .updatedChapters: NSLocalizedString("PIN_UPDATED_CHAPTERS")
            }
        }

        var needsUpdateOnContentOpen: Bool {
            switch self {
                case .none: false
                case .unread: false
                case .updatedChapters: true
            }
        }
    }

    enum SortMethod: Int, CaseIterable {
        case alphabetical = 0
        case lastRead
        case lastOpened
        case lastUpdated
        case dateAdded
        case lastChapter
        case unreadChapters
        case totalChapters

        var title: String {
            switch self {
                case .alphabetical: NSLocalizedString("SORT_TITLE")
                case .lastRead: NSLocalizedString("SORT_LAST_READ")
                case .lastOpened: NSLocalizedString("SORT_LAST_OPENED")
                case .lastUpdated: NSLocalizedString("SORT_LAST_UPDATED")
                case .dateAdded: NSLocalizedString("SORT_DATE_ADDED")
                case .lastChapter: NSLocalizedString("SORT_LATEST_CHAPTER")
                case .unreadChapters: NSLocalizedString("SORT_UNREAD_CHAPTERS")
                case .totalChapters: NSLocalizedString("SORT_TOTAL_CHAPTERS")
            }
        }

        var descendingTitle: String {
            switch self {
                case .alphabetical: NSLocalizedString("ASCENDING") // reverse default for alphabetical sort
                case .lastRead: NSLocalizedString("NEWEST_FIRST")
                case .lastOpened: NSLocalizedString("NEWEST_FIRST")
                case .lastUpdated: NSLocalizedString("NEWEST_FIRST")
                case .dateAdded: NSLocalizedString("NEWEST_FIRST")
                case .lastChapter: NSLocalizedString("NEWEST_FIRST")
                case .unreadChapters: NSLocalizedString("HIGHEST_FIRST")
                case .totalChapters: NSLocalizedString("HIGHEST_FIRST")
            }
        }

        var ascendingTitle: String {
            switch self {
                case .alphabetical: NSLocalizedString("DESCENDING")
                case .lastRead: NSLocalizedString("OLDEST_FIRST")
                case .lastOpened: NSLocalizedString("OLDEST_FIRST")
                case .lastUpdated: NSLocalizedString("OLDEST_FIRST")
                case .dateAdded: NSLocalizedString("OLDEST_FIRST")
                case .lastChapter: NSLocalizedString("OLDEST_FIRST")
                case .unreadChapters: NSLocalizedString("LOWEST_FIRST")
                case .totalChapters: NSLocalizedString("LOWEST_FIRST")
            }
        }

        var sortStringValue: String {
            switch self {
                case .alphabetical: "manga.title"
                case .lastRead: "lastRead"
                case .lastOpened: "lastOpened"
                case .lastUpdated: "lastUpdated"
                case .dateAdded: "dateAdded"
                case .lastChapter: "lastChapter"
                case .unreadChapters: ""
                case .totalChapters: "manga.chapterCount"
            }
        }
    }

    struct BadgeType: OptionSet {
        let rawValue: Int

        static let unread = BadgeType(rawValue: 1 << 0)
        static let downloaded = BadgeType(rawValue: 1 << 1)
    }

    lazy var pinType: PinType = getPinType()
    lazy var sortMethod = SortMethod(rawValue: AppSettings.library.sortOption.get()) ?? .lastOpened
    lazy var sortAscending = AppSettings.library.sortAscending.get()
    lazy var badgeType: BadgeType = {
        var type: BadgeType = []
        if AppSettings.library.unreadChapterBadges.get() {
            type.insert(.unread)
        }
        if AppSettings.library.downloadedChapterBadges.get() {
            type.insert(.downloaded)
        }
        return type
    }()

    var filters: [LibraryFilter] {
        didSet {
            saveFilters()
        }
    }
    var activeFilters: [LibraryFilter] {
        if let currentCategory, let group = filterGroups.first(where: { $0.title == currentCategory }) {
            group.filters + self.filters
        } else {
            self.filters
        }
    }

    var categories: [String] = []
    var filterGroups: [FilterGroup] = []
    lazy var currentCategory: String? = AppSettings.library.currentCategory.get() {
        didSet {
            AppSettings.library.currentCategory.set(currentCategory)
        }
    }
    var isInRealCategory: Bool {
        if let currentCategory, !currentCategory.isEmpty {
            categories.contains(currentCategory)
        } else {
            false
        }
    }
    var isInUncategorizedCategory: Bool {
        currentCategory?.isEmpty ?? false
    }
    private(set) var actuallyEmpty = true

    init() {
        let filtersData = AppSettings.library.filtersData.get()
        if let filtersData {
            let filters = try? JSONDecoder().decode([LibraryFilter].self, from: filtersData)
            self.filters = filters ?? []
        } else {
            self.filters = []
        }
    }
}

extension LibraryViewModel {
    func isCategoryLocked() -> Bool {
        guard AppSettings.library.lockLibrary.get() else { return false }
        if let currentCategory, !currentCategory.isEmpty {
            let lockedCategories = AppSettings.library.lockedCategories.get()
            return lockedCategories.contains(currentCategory)
        }
        return true
    }

    func getPinType() -> PinType {
        PinType(rawValue: AppSettings.library.pinTitles.get()) ?? .none
    }

    func reloadSettings() {
        sortMethod = SortMethod(rawValue: AppSettings.library.sortOption.get()) ?? .lastOpened
        sortAscending = AppSettings.library.sortAscending.get()
        if
            let data = AppSettings.library.filtersData.get(),
            let restoredFilters = try? JSONDecoder().decode([LibraryFilter].self, from: data),
            filters != restoredFilters
        {
            filters = restoredFilters
        }
    }

    func refreshCategories(skipDataLoad: Bool = false) async {
        (categories, filterGroups) = await CoreDataManager.shared.container.performBackgroundTask { @Sendable context in
            (
                CoreDataManager.shared.getCategoryTitles(context: context),
                CoreDataManager.shared.getFilterGroups(context: context)
            )
        }
        if !skipDataLoad {
            let isInFilterGroup = filterGroups.contains(where: { $0.title == currentCategory })
            let showUncategorized = AppSettings.library.showUncategorizedCategory.get()
            if let currentCategory, (!categories.contains(currentCategory) && !isInFilterGroup) || (currentCategory.isEmpty && !showUncategorized) {
                self.currentCategory = nil
                await loadLibrary()
            } else if isInFilterGroup {
                // refresh filter group in case filters changed
                await loadLibrary()
            }
        }
    }

    // swiftlint:disable:next cyclomatic_complexity
    func loadLibrary() async {
        // handle filter groups
        let filters = self.activeFilters
        let currentCategory = (isInUncategorizedCategory || isInRealCategory) ? self.currentCategory : nil

        let (
            success,
            actuallyEmpty,
            pinnedManga,
            manga,
            sourceKeys
        ) = await CoreDataManager.shared.container.performBackgroundTask { @Sendable [sortMethod, sortAscending, pinType] context in
            var pinnedManga: [MangaInfo] = []
            var manga: [MangaInfo] = []
            var sourceKeys: Set<String> = []

            let request = LibraryMangaObject.fetchRequest()
            if let currentCategory {
                if currentCategory.isEmpty {
                    request.predicate = NSPredicate(format: "manga != nil AND categories.@count == 0")
                } else {
                    request.predicate = NSPredicate(format: "manga != nil AND ANY categories.title == %@", currentCategory)
                }
            } else {
                request.predicate = NSPredicate(format: "manga != nil")
            }
            let hasCategoryFilter = filters.contains { $0.type == .category }
            let hasTrackingFilter = filters.contains { $0.type == .tracking }
            let hasStartedFilter = filters.contains { $0.type == .started }
            request.relationshipKeyPathsForPrefetching = hasCategoryFilter ? ["manga", "categories"] : ["manga"]
            if sortMethod != .unreadChapters {
                request.sortDescriptors = [
                    NSSortDescriptor(
                        key: sortMethod.sortStringValue,
                        ascending: sortMethod == .alphabetical ? !sortAscending : sortAscending
                    )
                ]
            }
            guard let libraryObjects = try? context.fetch(request) else {
                return (false, true, pinnedManga, manga, sourceKeys)
            }

            let actuallyEmpty = libraryObjects.isEmpty

            let trackedMangaIds: Set<MangaIdentifier> = hasTrackingFilter
                ? CoreDataManager.shared.getTrackedMangaIds(context: context)
                : []
            let startedMangaIds: Set<MangaIdentifier> = hasStartedFilter
                ? CoreDataManager.shared.getStartedMangaIds(context: context)
                : []

            var ids = Set<MangaIdentifier>(minimumCapacity: libraryObjects.count)
            manga.reserveCapacity(libraryObjects.count)

            main: for libraryObject in libraryObjects {
                guard
                    let mangaObject = libraryObject.manga,
                    // ensure the manga hasn't already been accounted for
                    ids.insert(mangaObject.identifier).inserted
                else {
                    continue
                }

                let categories: Set<String> = if hasCategoryFilter, let objects = libraryObject.categories?.allObjects as? [CategoryObject] {
                    Set(objects.compactMap(\.title))
                } else {
                    []
                }

                let info = MangaInfo(
                    id: mangaObject.identifier,
                    coverUrl: mangaObject.cover.flatMap { URL(string: $0) },
                    title: mangaObject.title,
                    author: mangaObject.author,
                    url: mangaObject.url.flatMap { URL(string: $0) }
                )

                sourceKeys.insert(mangaObject.sourceId)

                // process filters
                var filteredSourceKeys: Set<String> = []
                var filteredContentRatings: Set<Int16> = []
                var filteredCategories: Set<String> = []
                for filter in filters {
                    let condition: Bool
                    switch filter.type {
                        case .downloaded, .hasUnread:
                            // Apply these after the badge counts have loaded.
                            continue
                        case .tracking:
                            condition = trackedMangaIds.contains(info.id)
                        case .started:
                            condition = startedMangaIds.contains(info.id)
                        case .completed:
                            condition = mangaObject.status == AidokuRunner.PublishingStatus.completed.rawValue
                        case .source:
                            guard let sourceId = filter.value else { continue }
                            if filter.exclude {
                                condition = info.id.sourceKey == sourceId
                            } else {
                                // handle included source filters as OR
                                filteredSourceKeys.insert(sourceId)
                                continue
                            }
                        case .contentRating:
                            guard let contentRating = filter.value.flatMap(MangaContentRating.init) else { continue }
                            if filter.exclude {
                                condition = mangaObject.nsfw == contentRating.rawValue
                            } else {
                                // handle included content rating filters as OR
                                filteredContentRatings.insert(Int16(contentRating.rawValue))
                                continue
                            }
                        case .category:
                            guard let category = filter.value else { continue }
                            if filter.exclude {
                                condition = categories.contains(category)
                            } else {
                                // handle included category filters as OR
                                filteredCategories.insert(category)
                                continue
                            }

                    }
                    let shouldSkip = filter.exclude ? condition : !condition
                    if shouldSkip {
                        continue main
                    }
                }
                if !filteredSourceKeys.isEmpty && !filteredSourceKeys.contains(info.id.sourceKey) {
                    continue main
                }
                if !filteredContentRatings.isEmpty && !filteredContentRatings.contains(mangaObject.nsfw) {
                    continue main
                }
                if !filteredCategories.isEmpty && !filteredCategories.contains(where: { categories.contains($0) }) {
                    continue main
                }

                switch pinType {
                    case .none:
                        manga.append(info)
                    case .unread:
                        // don't have unread info to sort yet
                        manga.append(info)
                    case .updatedChapters:
                        if libraryObject.lastUpdatedChapters > libraryObject.lastOpened {
                            pinnedManga.append(info)
                        } else {
                            manga.append(info)
                        }
                }
            }

            return (true, actuallyEmpty, pinnedManga, manga, sourceKeys)
        }

        guard success else { return }

        self.pinnedManga = pinnedManga
        self.manga = manga
        self.storedPinnedManga = nil
        self.storedManga = nil
        self.sourceKeys = sourceKeys.sorted()
        self.actuallyEmpty = actuallyEmpty

        await fetchUnreads(skipSortCheck: true)
        await fetchDownloadCounts()

        let countFilters = filters.filter { $0.type == .downloaded || $0.type == .hasUnread }
        if !countFilters.isEmpty {
            let filter: (MangaInfo) -> Bool = { info in
                for filter in countFilters {
                    let condition: Bool
                    switch filter.type {
                        case .downloaded: condition = info.downloads > 0
                        case .hasUnread: condition = info.unread > 0
                        default: continue
                    }
                    let shouldSkip = filter.exclude ? condition : !condition
                    guard !shouldSkip else { return false }
                }
                return true
            }
            self.pinnedManga = self.pinnedManga.filter(filter)
            self.manga = self.manga.filter(filter)
        }

        if pinType == .unread {
            let currentManga = self.manga + self.pinnedManga
            var pinnedManga: [MangaInfo] = []
            var manga: [MangaInfo] = []
            for item in currentManga {
                if item.unread > 0 {
                    pinnedManga.append(item)
                } else {
                    manga.append(item)
                }
            }
            self.pinnedManga = pinnedManga
            self.manga = manga
        }

        if sortMethod == .unreadChapters {
            await sortLibrary()
        }

        if !searchQuery.isEmpty {
            await search(query: searchQuery)
        }
    }

    // updates unread counts and manga sort order for history change
    func updateHistory(for manga: [MangaInfo], read: Bool) async {
        var currentIds = Set<MangaIdentifier>(minimumCapacity: self.manga.count + self.pinnedManga.count)
        for item in self.manga { currentIds.insert(item.id) }
        for item in self.pinnedManga { currentIds.insert(item.id) }

        let targetIds = manga.map(\.id).filter { currentIds.contains($0) }
        if !targetIds.isEmpty {
            let unreadCounts = await CoreDataManager.shared.container.performBackgroundTask { @Sendable context in
                CoreDataManager.shared.unreadCounts(for: targetIds, context: context)
            }
            let targetIdSet = Set(targetIds)
            if read && sortMethod == .lastRead {
                for id in targetIdSet {
                    let count = unreadCounts[id] ?? 0
                    if let pinnedIndex = pinnedManga.firstIndex(where: { $0.id == id }) {
                        pinnedManga[pinnedIndex].unread = count
                        if pinnedIndex != 0 {
                            let item = pinnedManga.remove(at: pinnedIndex)
                            pinnedManga.insert(item, at: 0)
                        }
                    } else if let mangaIndex = self.manga.firstIndex(where: { $0.id == id }) {
                        self.manga[mangaIndex].unread = count
                        if mangaIndex != 0 {
                            let item = self.manga.remove(at: mangaIndex)
                            self.manga.insert(item, at: 0)
                        }
                    }
                }
            } else {
                for i in pinnedManga.indices where targetIdSet.contains(pinnedManga[i].id) {
                    pinnedManga[i].unread = unreadCounts[pinnedManga[i].id] ?? 0
                }
                for i in self.manga.indices where targetIdSet.contains(self.manga[i].id) {
                    self.manga[i].unread = unreadCounts[self.manga[i].id] ?? 0
                }
            }
        }
        if pinType == .unread || activeFilters.contains(where: { $0.type == .hasUnread }) {
            await loadLibrary()
        } else if sortMethod == .unreadChapters {
            await sortLibrary()
        }
    }

    func fetchUnreads(skipSortCheck: Bool = false) async {
        if !skipSortCheck && pinType == .unread {
            // re-load library to ensure pinned manga is correct
            return await loadLibrary()
        }

        var mangaIds: [MangaIdentifier] = []
        mangaIds.reserveCapacity(self.manga.count + self.pinnedManga.count)
        for item in self.manga { mangaIds.append(item.id) }
        for item in self.pinnedManga { mangaIds.append(item.id) }
        guard !mangaIds.isEmpty else { return }

        // fetch new unread counts in a single background context and grouped query
        let unreadCounts = await CoreDataManager.shared.container.performBackgroundTask { @Sendable [mangaIds] context in
            CoreDataManager.shared.unreadCounts(for: mangaIds, context: context)
        }

        // set unread counts
        let queriedIds = Set(mangaIds)
        for i in self.manga.indices where queriedIds.contains(self.manga[i].id) {
            self.manga[i].unread = unreadCounts[self.manga[i].id] ?? 0
        }
        for i in self.pinnedManga.indices where queriedIds.contains(self.pinnedManga[i].id) {
            self.pinnedManga[i].unread = unreadCounts[self.pinnedManga[i].id] ?? 0
        }

        // re-sort library if needed
        if !skipSortCheck && sortMethod == .unreadChapters {
            await sortLibrary()
        }
    }

    func fetchUnreads(for identifier: MangaIdentifier) async {
        let unreadCount = await CoreDataManager.shared.container.performBackgroundTask { @Sendable context in
            let filters = CoreDataManager.shared.getMangaChapterFilters(
                mangaId: identifier,
                context: context
            )
            return CoreDataManager.shared.unreadCount(
                mangaId: identifier,
                lang: filters.language,
                scanlators: filters.scanlators,
                context: context
            )
        }
        var didUpdate = false
        if let index = self.manga.firstIndex(where: { $0.id == identifier }) {
            if self.manga[index].unread != unreadCount {
                didUpdate = true
                self.manga[index].unread = unreadCount
            }
        } else if let index = self.pinnedManga.firstIndex(where: { $0.id == identifier }) {
            if self.pinnedManga[index].unread != unreadCount {
                didUpdate = true
                self.pinnedManga[index].unread = unreadCount
            }
        }
        // re-sort library if needed
        if didUpdate {
            if pinType == .unread {
                await loadLibrary()
            } else if sortMethod == .unreadChapters {
                await sortLibrary()
            }
        }
    }

    func fetchDownloadCounts(for identifier: MangaIdentifier? = nil) async {
        if let identifier {
            let count = await DownloadManager.shared.downloadsCount(for: identifier)
            for i in self.pinnedManga.indices where self.pinnedManga[i].id == identifier {
                self.pinnedManga[i].downloads = count
            }
            for i in self.manga.indices where self.manga[i].id == identifier {
                self.manga[i].downloads = count
            }
            return
        }

        var mangaIds: [MangaIdentifier] = []
        mangaIds.reserveCapacity(self.manga.count + self.pinnedManga.count)
        for item in self.manga { mangaIds.append(item.id) }
        for item in self.pinnedManga { mangaIds.append(item.id) }
        guard !mangaIds.isEmpty else { return }

        let downloadCounts = await DownloadManager.shared.downloadsCounts(for: mangaIds)
        let queriedIds = Set(mangaIds)
        for i in self.pinnedManga.indices where queriedIds.contains(self.pinnedManga[i].id) {
            self.pinnedManga[i].downloads = downloadCounts[self.pinnedManga[i].id] ?? 0
        }
        for i in self.manga.indices where queriedIds.contains(self.manga[i].id) {
            self.manga[i].downloads = downloadCounts[self.manga[i].id] ?? 0
        }
    }

    @MainActor
    func sortLibrary() async {
        switch sortMethod {
            case .alphabetical:
                if sortAscending {
                    pinnedManga.sort { $0.title ?? "" > $1.title ?? "" }
                    manga.sort { $0.title ?? "" > $1.title ?? "" }
                } else {
                    pinnedManga.sort { $0.title ?? "" < $1.title ?? "" }
                    manga.sort { $0.title ?? "" < $1.title ?? "" }
                }

            case .unreadChapters:
                if sortAscending {
                    pinnedManga.sort {
                        if $0.unread == 0 {
                            false
                        } else if $1.unread == 0 {
                            true
                        } else {
                            $0.unread < $1.unread
                        }
                    }
                    manga.sort {
                        if $0.unread == 0 {
                            false
                        } else if $1.unread == 0 {
                            true
                        } else {
                            $0.unread < $1.unread
                        }
                    }
                } else {
                    pinnedManga.sort { $0.unread > $1.unread }
                    manga.sort { $0.unread > $1.unread }
                }

            default:
                await loadLibrary()
        }
    }

    func setSort(method: SortMethod, ascending: Bool) async {
        guard sortMethod != method || sortAscending != ascending else {
            return
        }
        if sortAscending != ascending {
            sortAscending = ascending
            AppSettings.library.sortAscending.set(sortAscending)
        }
        if sortMethod != method {
            sortMethod = method
            AppSettings.library.sortOption.set(sortMethod.rawValue)
        }
        await sortLibrary()
    }

    func toggleFilter(method: LibraryFilter.FilterMethod, value: String? = nil) async {
        let filterIndex = filters.firstIndex(where: { $0.type == method && $0.value == value })
        if let filterIndex {
            if filters[filterIndex].exclude {
                filters.remove(at: filterIndex)
            } else {
                filters[filterIndex].exclude = true
            }
        } else {
            filters.append(LibraryFilter(type: method, value: value, exclude: false))
        }
        await loadLibrary()
    }

    private func saveFilters() {
        let filtersData = try? JSONEncoder().encode(filters)
        if let filtersData {
            AppSettings.library.filtersData.set(filtersData)
        }
    }

    func search(query: String) async {
        searchQuery = query

        guard !query.isEmpty else {
            var shouldResort = false
            if let storedManga {
                manga = storedManga
                self.storedManga = nil
                shouldResort = true
            }
            if let storedPinnedManga {
                pinnedManga = storedPinnedManga
                self.storedPinnedManga = nil
                shouldResort = true
            }
            if shouldResort {
                await sortLibrary()
            }
            return
        }
        if storedManga == nil {
            storedManga = manga
            storedPinnedManga = pinnedManga
        }
        guard let storedManga, let storedPinnedManga else {
            return
        }

        let query = query.lowercased()
        pinnedManga = storedPinnedManga.filter { $0.title?.lowercased().contains(query) ?? false }
        manga = storedManga.filter { $0.title?.lowercased().fuzzyMatch(query) ?? false || $0.author?.lowercased().fuzzyMatch(query) ?? false }
    }

    // returns true if library was reloaded
    @discardableResult
    func mangaOpened(mangaId: MangaIdentifier) async -> Bool {
        guard sortMethod == .lastOpened || pinType.needsUpdateOnContentOpen else { return false }

        var libraryReloaded = false

        let pinnedIndex = pinnedManga.firstIndex(where: { $0.id == mangaId })
        if let pinnedIndex {
            if sortMethod == .lastOpened {
                let manga = pinnedManga.remove(at: pinnedIndex)
                if pinType.needsUpdateOnContentOpen {
                    if sortAscending {
                        self.manga.append(manga)
                    } else {
                        self.manga.insert(manga, at: 0)
                    }
                } else {
                    if sortAscending {
                        pinnedManga.append(manga)
                    } else {
                        pinnedManga.insert(manga, at: 0)
                    }
                }
            } else {
                await loadLibrary() // don't know where to put in manga array, just refresh
                libraryReloaded = true
            }
        } else if sortMethod == .lastOpened {
            let index = manga.firstIndex(where: { $0.id == mangaId })
            if let index {
                let manga = manga.remove(at: index)
                if sortAscending {
                    // add to end
                    self.manga.append(manga)
                } else {
                    // add to start
                    self.manga.insert(manga, at: 0)
                }
            }
        }

        return libraryReloaded
    }

    func mangaRead(mangaId: MangaIdentifier) async {
        if activeFilters.contains(where: { $0.type == .hasUnread }) {
            // reload library in case all chapters were read and the manga should be filtered
            await loadLibrary()
            return
        }

        guard sortMethod == .lastRead else { return }

        if let pinnedIndex = pinnedManga.firstIndex(where: { $0.id == mangaId }) {
            let manga = pinnedManga.remove(at: pinnedIndex)
            if pinType == .updatedChapters {
                self.manga.insert(manga, at: sortAscending ? self.manga.count : 0)
            } else {
                pinnedManga.insert(manga, at: sortAscending ? pinnedManga.count : 0)
            }
        } else if let index = manga.firstIndex(where: { $0.id == mangaId }) {
            let manga = manga.remove(at: index)
            self.manga.insert(manga, at: sortAscending ? self.manga.count : 0)
        }
    }

    func removeFromLibrary(manga: MangaInfo) async {
        pinnedManga.removeAll { $0.id == manga.id }
        self.manga.removeAll { $0.id == manga.id }
        await MangaManager.shared.removeFromLibrary(mangaId: manga.id)
    }

    func removeFromLibrary(mangaIds: [MangaIdentifier]) async {
        let set = Set(mangaIds)
        pinnedManga.removeAll { set.contains($0.id) }
        self.manga.removeAll { set.contains($0.id) }
        await MangaManager.shared.removeFromLibrary(mangaIds: mangaIds)
    }

    func addToCurrentCategory(manga: MangaInfo) async {
        await addToCurrentCategory(mangaIds: [manga.id])
    }

    func addToCurrentCategory(mangaIds: [MangaIdentifier]) async {
        guard let currentCategory, isInRealCategory, !mangaIds.isEmpty else { return }
        await CoreDataManager.shared.addCategoriesToManga(
            mangaIds: mangaIds,
            categories: [currentCategory]
        )
    }

    func removeFromCurrentCategory(manga: MangaInfo) async {
        await removeFromCurrentCategory(mangaIds: [manga.id])
    }

    func removeFromCurrentCategory(mangaIds: [MangaIdentifier]) async {
        guard let currentCategory, isInRealCategory, !mangaIds.isEmpty else { return }
        let set = Set(mangaIds)
        pinnedManga.removeAll { set.contains($0.id) }
        self.manga.removeAll { set.contains($0.id) }
        await CoreDataManager.shared.removeCategoriesFromManga(
            mangaIds: mangaIds,
            categories: [currentCategory]
        )
    }
}
