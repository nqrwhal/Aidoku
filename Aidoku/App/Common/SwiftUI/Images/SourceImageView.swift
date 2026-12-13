//
//  SourceImageView.swift
//  Aidoku
//
//  Created by Skitty on 4/26/25.
//

import AidokuRunner
import Nuke
import NukeUI
import SwiftUI

struct SourceImageView: View {
    var source: AidokuRunner.Source?

    let imageUrl: String
    var width: CGFloat?
    var height: CGFloat?
    var downsampleWidth: CGFloat?
    var contentMode: ContentMode = .fill
    var placeholder = "MangaPlaceholder"
    var animation: Animation? = .default

    private struct RequestKey: Equatable {
        let imageUrl: String
        let sourceKey: String?
        let processesCovers: Bool
        let downsampleWidth: CGFloat?
    }

    private struct RequestTaskID: Equatable {
        let key: RequestKey
        let needsResolution: Bool
    }

    @State private var resolvedRequest: ImageRequest?
    @State private var resolvedKey: RequestKey?
    @State private var isDisappeared = false
    @State private var appearanceGeneration = 0

    private var requestKey: RequestKey {
        RequestKey(
            imageUrl: imageUrl,
            sourceKey: source?.key,
            processesCovers: source?.features.processesCovers ?? false,
            downsampleWidth: downsampleWidth
        )
    }

    private func makeProcessors() -> [ImageProcessing] {
        var processors: [ImageProcessing] = []
        if let downsampleWidth {
            processors.append(DownsampleProcessor(width: downsampleWidth))
        }
        if let source, source.features.processesCovers {
            processors.append(CoverInterceptorProcessor(source: source))
        }
        return processors
    }

    /// Resolves local files, source-less URLs, and RAM-cached images synchronously without an async render hop.
    private func resolveSyncRequest() -> ImageRequest? {
        let url = URL(string: imageUrl)
        if let fileUrl = url?.toAidokuFileUrl() {
            return ImageRequest(url: fileUrl, processors: makeProcessors())
        }
        guard let source, let url, !url.isFileURL else {
            return ImageRequest(url: url, processors: makeProcessors())
        }
        let plainRequest = ImageRequest(
            url: url,
            processors: makeProcessors(),
            userInfo: [.processesKey: source.features.processesCovers]
        )
        if ImagePipeline.shared.cache[plainRequest] != nil {
            return plainRequest
        }
        return nil
    }

    var body: some View {
        let key = requestKey
        let isVisible = !isDisappeared && appearanceGeneration >= 0
        let retainedRequest = isVisible && resolvedKey == key ? resolvedRequest : nil
        let syncRequest = isVisible && retainedRequest == nil ? resolveSyncRequest() : nil
        let activeRequest = retainedRequest ?? syncRequest
        let needsResolution = isVisible && activeRequest == nil

        LazyImage(
            request: activeRequest,
            transaction: .init(animation: animation)
        ) { state in
            if state.imageContainer?.type == .gif, let data = state.imageContainer?.data {
                GIFImage(
                    image: state.imageContainer?.image,
                    data: data,
                    contentMode: contentMode
                )
                    .frame(width: width, height: height)
                    .id(state.image != nil ? imageUrl : "placeholder") // ensures only opacity is animated
            } else {
                let result = if let image = state.image {
                    image
                } else {
                    Image(placeholder)
                }
                result
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
                    .frame(width: width, height: height)
                    .id(state.image != nil ? imageUrl : "placeholder") // ensures only opacity is animated
            }
        }
        .onAppear {
            if isDisappeared {
                isDisappeared = false
                appearanceGeneration += 1
            }
        }
        .onDisappear {
            isDisappeared = true
            resolvedRequest = nil
            resolvedKey = nil
        }
        .task(id: RequestTaskID(key: key, needsResolution: needsResolution)) {
            if resolvedKey != key {
                resolvedRequest = nil
                resolvedKey = nil
            }
            guard needsResolution else { return }
            await loadImageRequest(for: key)
        }
    }

    private func loadImageRequest(for key: RequestKey) async {
        let parsedUrl = URL(string: key.imageUrl)
        let processors = makeProcessors()
        if let fileUrl = parsedUrl?.toAidokuFileUrl() {
            resolvedRequest = ImageRequest(url: fileUrl, processors: processors)
            resolvedKey = key
            return
        }
        guard let source, let parsedUrl, !parsedUrl.isFileURL else {
            resolvedRequest = ImageRequest(url: parsedUrl, processors: processors)
            resolvedKey = key
            return
        }
        let modified = await source.getModifiedImageRequest(url: parsedUrl, context: nil)
        guard !Task.isCancelled, !isDisappeared else { return }
        resolvedRequest = ImageRequest(
            urlRequest: modified,
            processors: processors,
            userInfo: [.processesKey: source.features.processesCovers]
        )
        resolvedKey = key
    }
}
