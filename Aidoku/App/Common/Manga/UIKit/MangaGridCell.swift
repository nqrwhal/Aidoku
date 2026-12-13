//
//  MangaGridCell.swift
//  Aidoku (iOS)
//
//  Created by Skitty on 7/24/22.
//

import AidokuRunner
import Gifu
import Nuke
import UIKit

class MangaGridCell: UICollectionViewCell {
    var identifier: MangaIdentifier?

    var title: String? {
        get {
            titleLabel.text
        }
        set {
            titleLabel.text = newValue ?? NSLocalizedString("UNTITLED")
        }
    }

    var showsBookmark: Bool {
        get {
            !bookmarkView.isHidden
        }
        set {
            bookmarkView.isHidden = !newValue
        }
    }

    var badgeNumber: Int {
        get { badgeView.badgeNumber }
        set { badgeView.badgeNumber = newValue }
    }
    var badgeNumber2: Int {
        get { badgeView.badgeNumber2 }
        set { badgeView.badgeNumber2 = newValue }
    }

    let imageView = GIFImageView()
    private let titleLabel = UILabel()
    private let overlayView = UIView()
    private let gradient = CAGradientLayer()

    private lazy var badgeView = DoubleBadgeView()

    private let bookmarkView = UIImageView()
    private let highlightView = UIView()

    private var url: String?
    private var loadedOriginalUrl: URL?
    private var imageTask: ImageTask?
    private var loadTask: Task<Void, Never>?
    var isEditing = false

    // shadow shown when in selection mode
    private lazy var shadowOverlayView: UIView = {
        let shadowOverlayView = UIView()
        shadowOverlayView.alpha = 0
        shadowOverlayView.backgroundColor = UIColor(white: 0, alpha: 0.5)
        shadowOverlayView.layer.cornerRadius = layer.cornerRadius
        shadowOverlayView.translatesAutoresizingMaskIntoConstraints = false
        return shadowOverlayView
    }()

    private lazy var selectionView = SelectionCheckView(style: .bordered)

    private var badgeConstraints: [NSLayoutConstraint] = []

    override init(frame: CGRect) {
        super.init(frame: frame)
        configure()
        constrain()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure() {
        contentView.clipsToBounds = true
        contentView.layer.cornerRadius = 5
        contentView.layer.borderWidth = 1
        contentView.layer.borderColor = UIColor.quaternarySystemFill.cgColor

        imageView.image = UIImage(named: "MangaPlaceholder")
        imageView.contentMode = .scaleAspectFill
        contentView.addSubview(imageView)

        gradient.frame = bounds
        gradient.locations = [0.6, 1]
        gradient.colors = [
            UIColor(white: 0, alpha: 0).cgColor,
            UIColor(white: 0, alpha: 0.7).cgColor
        ]
        gradient.cornerRadius = layer.cornerRadius
        gradient.needsDisplayOnBoundsChange = true

        overlayView.layer.insertSublayer(gradient, at: 0)
        overlayView.layer.cornerRadius = layer.cornerRadius
        contentView.addSubview(overlayView)

        titleLabel.textColor = .white
        titleLabel.numberOfLines = 2
        titleLabel.font = .systemFont(ofSize: 15, weight: .medium)
        contentView.addSubview(titleLabel)

        contentView.addSubview(badgeView)

        bookmarkView.isHidden = true
        bookmarkView.image = UIImage(named: "bookmark")
        bookmarkView.contentMode = .scaleAspectFit
        contentView.addSubview(bookmarkView)

        highlightView.alpha = 0
        highlightView.backgroundColor = UIColor(white: 0, alpha: 0.5)
        highlightView.layer.cornerRadius = layer.cornerRadius
        contentView.addSubview(highlightView)

        selectionView.isHidden = true

        contentView.addSubview(shadowOverlayView)
        contentView.addSubview(selectionView)
    }

    func constrain() {
        imageView.translatesAutoresizingMaskIntoConstraints = false
        overlayView.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        badgeView.translatesAutoresizingMaskIntoConstraints = false
        bookmarkView.translatesAutoresizingMaskIntoConstraints = false
        highlightView.translatesAutoresizingMaskIntoConstraints = false
        selectionView.translatesAutoresizingMaskIntoConstraints = false

        NSLayoutConstraint.activate([
            imageView.topAnchor.constraint(equalTo: contentView.topAnchor),
            imageView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            imageView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),

            overlayView.topAnchor.constraint(equalTo: contentView.topAnchor),
            overlayView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            overlayView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            overlayView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),

            titleLabel.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 8),
            titleLabel.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -8),
            titleLabel.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -8),

            badgeView.heightAnchor.constraint(equalToConstant: 20),
            badgeView.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 5),
            badgeView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 5),

            bookmarkView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -8),
            bookmarkView.topAnchor.constraint(equalTo: contentView.topAnchor),
            bookmarkView.widthAnchor.constraint(equalToConstant: 17),
            bookmarkView.heightAnchor.constraint(equalToConstant: 27),

            highlightView.topAnchor.constraint(equalTo: contentView.topAnchor),
            highlightView.leftAnchor.constraint(equalTo: contentView.leftAnchor),
            highlightView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            highlightView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),

            shadowOverlayView.topAnchor.constraint(equalTo: contentView.topAnchor),
            shadowOverlayView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            shadowOverlayView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            shadowOverlayView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),

            selectionView.rightAnchor.constraint(equalTo: contentView.rightAnchor, constant: -10),
            selectionView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -10),
            selectionView.widthAnchor.constraint(equalToConstant: 24),
            selectionView.heightAnchor.constraint(equalToConstant: 24)
        ])
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        gradient.frame = contentView.bounds
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        loadTask?.cancel()
        loadTask = nil
        imageTask?.cancel()
        imageTask = nil
        url = nil
        loadedOriginalUrl = nil
        imageView.stopAnimatingGIF()
        imageView.image = UIImage(named: "MangaPlaceholder")
        highlightView.alpha = 0
    }
}

extension MangaGridCell {
    func highlight() {
        highlightView.alpha = 1
    }

    func unhighlight(animated: Bool = true) {
        UIView.animate(withDuration: animated ? 0.3 : 0) {
            self.highlightView.alpha = 0
        }
    }

    func setEditing(_ editing: Bool, animated: Bool = true) {
        guard isEditing != editing else { return }
        isEditing = editing
        if editing {
            selectionView.setSelected(false, animated: false)
        }
        if animated {
            if editing {
                self.selectionView.isHidden = false
            }
            UIView.animate(withDuration: CATransaction.animationDuration()) {
                self.shadowOverlayView.alpha = editing ? 1 : 0
            } completion: { _ in
                if !editing {
                    self.selectionView.isHidden = true
                }
            }
        } else {
            self.shadowOverlayView.alpha = editing ? 1 : 0
            self.selectionView.isHidden = !editing
        }
    }

    func setSelected(_ selected: Bool, animated: Bool = true) {
        guard isEditing else { return }
        selectionView.setSelected(selected, animated: animated)
        if animated {
            UIView.animate(withDuration: CATransaction.animationDuration()) {
                self.shadowOverlayView.alpha = selected ? 0 : 1
            }
        } else {
            self.shadowOverlayView.alpha = selected ? 0 : 1
        }
    }
}

extension MangaGridCell {
    func startImageLoad(url: URL?) {
        guard let url else { return }
        if loadedOriginalUrl == url, imageView.image != nil, imageTask == nil {
            return
        }
        loadTask?.cancel()
        imageTask?.cancel()
        imageTask = nil
        loadedOriginalUrl = nil
        self.imageView.stopAnimatingGIF()

        let sourceKey = identifier?.sourceKey
        let syncSource: AidokuRunner.Source? = sourceKey.flatMap { SourceStore.shared.source(for: $0) }
        let needsAsyncSourceLookup = sourceKey != nil && syncSource == nil && !SourceStore.shared.hasLoaded
        let downsampleWidth = ceil(bounds.width)

        if !needsAsyncSourceLookup {
            let fileUrl = url.toAidokuFileUrl()
            let requestUrl = fileUrl ?? url
            var processors: [ImageProcessing] = [DownsampleProcessor(width: downsampleWidth)]
            if let syncSource, syncSource.features.processesCovers {
                processors.append(CoverInterceptorProcessor(source: syncSource))
            }
            let plainRequest = ImageRequest(
                urlRequest: URLRequest(url: requestUrl),
                processors: processors,
                userInfo: [.processesKey: syncSource?.features.processesCovers ?? false]
            )
            // Fast path: synchronous RAM cache hit with zero Task allocation and zero disk I/O
            if let container = ImagePipeline.shared.cache[plainRequest] {
                self.url = requestUrl.absoluteString
                self.loadedOriginalUrl = url
                self.imageView.image = container.image
                if container.type == .gif, let data = container.data {
                    self.imageView.animate(withGIFData: data)
                }
                return
            }
            if fileUrl != nil || url.isFileURL || syncSource == nil {
                startPipelineLoad(request: plainRequest, originalUrl: url)
                return
            }
        }

        loadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.loadImage(url: url, downsampleWidth: downsampleWidth)
        }
    }

    func loadImage(url: URL?, downsampleWidth: CGFloat? = nil) async {
        guard let url else { return }
        guard !Task.isCancelled else { return }

        if let imageTask, imageTask.state == .running {
            return
        }

        self.imageView.stopAnimatingGIF()

        let source: AidokuRunner.Source? = if let sourceKey = identifier?.sourceKey {
            if let cachedSource = SourceStore.shared.source(for: sourceKey) {
                cachedSource
            } else if !SourceStore.shared.hasLoaded {
                await SourceManager.shared.source(for: sourceKey)
            } else {
                nil
            }
        } else {
            nil
        }
        guard !Task.isCancelled else { return }

        var urlRequest = URLRequest(url: url)
        let fileUrl = url.toAidokuFileUrl()
        if let fileUrl {
            urlRequest = URLRequest(url: fileUrl)
        } else if let source {
            let plainRequest = ImageRequest(urlRequest: urlRequest)
            let hasDiskData = await Task.detached(priority: .userInitiated) {
                ImagePipeline.shared.cache.containsData(for: plainRequest)
            }.value
            guard !Task.isCancelled else { return }
            if !hasDiskData {
                urlRequest = await source.getModifiedImageRequest(url: url, context: nil)
                guard !Task.isCancelled else { return }
            }
        }

        let targetWidth = downsampleWidth ?? ceil(bounds.width)
        var processors: [ImageProcessing] = [DownsampleProcessor(width: targetWidth)]
        if let source, source.features.processesCovers {
            processors.append(CoverInterceptorProcessor(source: source))
        }

        let request = ImageRequest(
            urlRequest: urlRequest,
            processors: processors,
            userInfo: [.processesKey: source?.features.processesCovers ?? false]
        )

        if let container = ImagePipeline.shared.cache[request] {
            self.url = (urlRequest.url ?? url).absoluteString
            self.loadedOriginalUrl = url
            self.imageView.image = container.image
            if container.type == .gif, let data = container.data {
                self.imageView.animate(withGIFData: data)
            }
            return
        }

        startPipelineLoad(request: request, originalUrl: url)
    }

    private func startPipelineLoad(request: ImageRequest, originalUrl: URL) {
        self.url = (request.urlRequest?.url ?? request.url ?? originalUrl).absoluteString

        imageTask = ImagePipeline.shared.loadImage(with: request) { [weak self] result in
            guard let self else { return }
            switch result {
                case .success(let response):
                    if response.request.imageID != self.url {
                        return
                    }
                    self.imageTask = nil
                    self.loadedOriginalUrl = originalUrl
                    if response.cacheType != nil {
                        self.imageView.image = response.image
                    } else {
                        UIView.transition(with: self.imageView, duration: 0.3, options: .transitionCrossDissolve) {
                            self.imageView.image = response.image
                        }
                    }
                    if response.container.type == .gif, let data = response.container.data {
                        self.imageView.animate(withGIFData: data)
                    }
                case .failure(let error):
                    self.imageTask = nil
                    guard let identifier = self.identifier else { return }
                    self.loadTask = Task { @MainActor [weak self] in
                        guard
                            let newUrl = await CoverRecovery.recover(from: error, identifier: identifier),
                            !Task.isCancelled,
                            self?.identifier == identifier
                        else { return }
                        await self?.loadImage(url: newUrl)
                    }
            }
        }
    }
}
