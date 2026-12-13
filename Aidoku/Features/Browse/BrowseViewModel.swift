//
//  BrowseViewModel.swift
//  Aidoku (iOS)
//
//  Created by Skitty on 12/30/22.
//

import Foundation
import AidokuRunner

@MainActor
class BrowseViewModel {
    var updatesSources: [SourceInfo] = []
    var pinnedSources: [SourceInfo] = []
    var installedSources: [SourceInfo] = []

    var unfilteredExternalSources: [ExternalSourceInfo] = []

    var hasLegacySourceList = false

    // stored sources when searching
    private var query: String?
    private var storedUpdatesSources: [SourceInfo]?
    private var storedPinnedSources: [SourceInfo]?
    private var storedInstalledSources: [SourceInfo]?

    func loadInstalledSources() async {
        let installedSources = await SourceManager.shared.getSourceInfos()
        if storedInstalledSources != nil {
            storedInstalledSources = installedSources
            search(query: query)
        } else {
            self.installedSources = installedSources
        }
    }

    func loadPinnedSources() async {
        let installedSources = storedInstalledSources ?? installedSources
        let installedById = Dictionary(
            installedSources.map { ($0.sourceId, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let defaultPinnedSources = AppSettings.browse.pinnedList.get()

        var validPinnedIds: [String] = []
        validPinnedIds.reserveCapacity(defaultPinnedSources.count)
        var pinnedSources: [SourceInfo] = []
        pinnedSources.reserveCapacity(defaultPinnedSources.count)
        var pinnedIdSet = Set<String>()
        var didRemoveInvalidPinned = false

        for sourceId in defaultPinnedSources {
            guard let source = installedById[sourceId] else {
                // remove sourceId from userdefault stored pinned list in cases such as uninstall.
                didRemoveInvalidPinned = true
                continue
            }

            validPinnedIds.append(sourceId)
            pinnedSources.append(source)
            pinnedIdSet.insert(sourceId)
        }

        if didRemoveInvalidPinned {
            AppSettings.browse.pinnedList.set(validPinnedIds)
        }

        if !pinnedIdSet.isEmpty {
            self.installedSources.removeAll { pinnedIdSet.contains($0.sourceId) }
            self.storedInstalledSources?.removeAll { pinnedIdSet.contains($0.sourceId) }
        }

        if storedPinnedSources != nil {
            storedPinnedSources = pinnedSources
            search(query: query)
        } else {
            self.pinnedSources = pinnedSources
        }
    }

    // load external source lists
    func loadExternalSources(reload: Bool = false) async {
        if reload {
            await SourceManager.shared.startSourceListsReload(skipUpdateNotification: true)
        }

        unfilteredExternalSources = []
        updatesSources = []

        // ensure external sources have unique ids
        var sourceById: [String: ExternalSourceInfo] = [:]

        let stream = await SourceManager.shared.streamSourceListsLoad()

        for await url in stream {
            guard let sourceList = await SourceManager.shared.getSourceList(url: url) else { continue }

            if sourceList.legacy {
                hasLegacySourceList = true
            }

            for source in sourceList.sources {
                if let existing = sourceById[source.id] {
                    // if a newer version exists, replace it
                    if source.version > existing.version {
                        sourceById[source.id] = source
                    }
                } else {
                    sourceById[source.id] = source
                }
            }
        }

        unfilteredExternalSources = Array(sourceById.values)
        updateExternalInfo(using: sourceById)
        loadUpdates()
    }

    private func updateExternalInfo(using sourceById: [String: ExternalSourceInfo]) {
        func update(_ sources: inout [SourceInfo]) {
            sources = sources.map { info in
                var info = info
                info.externalInfo = sourceById[info.sourceId]
                return info
            }
        }

        if var storedPinnedSources, var storedInstalledSources {
            update(&storedPinnedSources)
            update(&storedInstalledSources)

            self.storedPinnedSources = storedPinnedSources
            self.storedInstalledSources = storedInstalledSources

            search(query: query)
        } else {
            update(&pinnedSources)
            update(&installedSources)
        }
    }

    func loadUpdates() {
        guard let appVersionString = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String else { return }
        let appVersion = SemanticVersion(appVersionString)
        let installedSources = storedInstalledSources ?? installedSources
        let pinnedSources = storedPinnedSources ?? pinnedSources

        var installedVersionById: [String: Int] = Dictionary(minimumCapacity: installedSources.count + pinnedSources.count)
        for source in pinnedSources {
            installedVersionById[source.sourceId] = source.version
        }
        for source in installedSources {
            installedVersionById[source.sourceId] = source.version
        }

        let updates = unfilteredExternalSources
            .compactMap { info -> SourceInfo? in
                guard let installedVersion = installedVersionById[info.id], info.version > installedVersion else {
                    return nil
                }
                // check version availability
                if let minAppVersion = info.minAppVersion {
                    let minAppVersion = SemanticVersion(minAppVersion)
                    if minAppVersion > appVersion {
                        return nil
                    }
                }
                if let maxAppVersion = info.maxAppVersion {
                    let maxAppVersion = SemanticVersion(maxAppVersion)
                    if maxAppVersion < appVersion {
                        return nil
                    }
                }

                return info.toInfo()
            }
            .sorted { lhs, rhs in
                let languageOrder = SourceLanguage.compare(lhs.languages, rhs.languages)
                if languageOrder != .orderedSame {
                    return languageOrder == .orderedAscending
                }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
        if storedUpdatesSources != nil {
            storedUpdatesSources = updates
            search(query: query)
        } else {
            updatesSources = updates
        }
    }

    // filter sources by search query
    func search(query: String?) {
        self.query = query
        if let query, !query.isEmpty {
            // store full source arrays
            if storedUpdatesSources == nil {
                storedUpdatesSources = updatesSources
                storedPinnedSources = pinnedSources
                storedInstalledSources = installedSources
            }
            guard
                let storedUpdatesSources = storedUpdatesSources,
                let storedPinnedSources = storedPinnedSources,
                let storedInstalledSources = storedInstalledSources
            else {
                return
            }
            func searchFilter(_ info: SourceInfo) -> Bool {
                if info.name.range(of: query, options: .caseInsensitive) != nil {
                    return true
                }
                if info.altNames.contains(where: { $0.range(of: query, options: .caseInsensitive) != nil }) {
                    return true
                }
                return info.urls.contains(where: { $0.range(of: query, options: .caseInsensitive) != nil })
            }
            updatesSources = storedUpdatesSources.filter(searchFilter)
            pinnedSources = storedPinnedSources.filter(searchFilter)
            installedSources = storedInstalledSources.filter(searchFilter)
        } else {
            // reset search, restore source arrays
            if let storedUpdatesSources = storedUpdatesSources {
                updatesSources = storedUpdatesSources
                self.storedUpdatesSources = nil
            }
            if let storedPinnedSources = storedPinnedSources {
                pinnedSources = storedPinnedSources
                self.storedPinnedSources = nil
            }
            if let storedInstalledSources = storedInstalledSources {
                installedSources = storedInstalledSources
                self.storedInstalledSources = nil
            }
        }
    }
}
