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

    @State private var asyncImageRequest: ImageRequest?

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
        let syncRequest = resolveSyncRequest()
        let activeRequest = syncRequest ?? asyncImageRequest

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
        .task(id: imageUrl) {
            if syncRequest != nil {
                asyncImageRequest = nil
                return
            }
            asyncImageRequest = nil
            await loadImageRequest(url: imageUrl)
        }
    }

    func loadImageRequest(url: String) async {
        let parsedUrl = URL(string: url)
        let processors = makeProcessors()
        if let fileUrl = parsedUrl?.toAidokuFileUrl() {
            asyncImageRequest = ImageRequest(url: fileUrl, processors: processors)
            return
        }
        guard let source, let parsedUrl, !parsedUrl.isFileURL else {
            asyncImageRequest = ImageRequest(url: parsedUrl, processors: processors)
            return
        }
        let modified = await source.getModifiedImageRequest(url: parsedUrl, context: nil)
        guard !Task.isCancelled else { return }
        asyncImageRequest = ImageRequest(
            urlRequest: modified,
            processors: processors,
            userInfo: [.processesKey: source.features.processesCovers]
        )
    }
}
