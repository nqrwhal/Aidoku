//
//  ReaderPageViewController.swift
//  Aidoku (iOS)
//
//  Created by Skitty on 8/15/22.
//

import AidokuRunner
import UIKit

class ReaderPageViewController: BaseObservingViewController {
    enum InfoPageType {
        case previous
        case next
    }

    enum PageType {
        case info(InfoPageType)
        case page
    }

    let type: PageType

    weak var delegate: ReaderHoldingDelegate?

    private var infoView: ReaderInfoPageView?
    private(set) var zoomView: ZoomableScrollView?
    private(set) var pageView: ReaderPageView?

    private lazy var reloadButton = {
        let reloadButton = UIButton(type: .roundedRect)
        reloadButton.isHidden = true
        reloadButton.setTitle(NSLocalizedString("RELOAD"), for: .normal)
        reloadButton.addTarget(self, action: #selector(reload), for: .touchUpInside)
        reloadButton.configuration = .borderless()
        reloadButton.configuration?.contentInsets = .init(top: 15, leading: 15, bottom: 15, trailing: 15)
        reloadButton.translatesAutoresizingMaskIntoConstraints = false
        return reloadButton
    }()

    var currentChapter: AidokuRunner.Chapter? {
        get { infoView?.currentChapter }
        set { infoView?.currentChapter = newValue }
    }
    var previousChapter: AidokuRunner.Chapter? {
        get { infoView?.previousChapter }
        set { infoView?.previousChapter = newValue }
    }
    var nextChapter: AidokuRunner.Chapter? {
        get { infoView?.nextChapter }
        set { infoView?.nextChapter = newValue }
    }

    var page: Page?
    private var pageSet = false
    private var didLoadPageSuccessfully = false
    private var sourceId: String?
    private var imageAspectRatio: CGFloat? // Aspect ratio of the image, > 1 means wide image
    private var pageLoadTask: Task<Void, Never>?
    private var pageLoadGeneration = 0
    private var pageBackground: PageBackground?
    private var pageBackgroundTask: Task<Void, Never>?
    private var needsPageBackgroundReload = false

    // disable auto page background in double page controller
    var isInDoublePageController = false {
        didSet {
            loadPageBackground()
            if isInDoublePageController {
                zoomView?.zoomEnabled = false
            }
        }
    }
    var doublePageRestorationConstraints: [NSLayoutConstraint] = []

    /// Callback when image aspect ratio is updated
    var onAspectRatioUpdated: (() -> Void)?

    /// Callback when image loading is complete and wide image status is determined
    var onImageisWideImage: ((Bool) -> Void)?

    init(
        type: PageType,
        delegate: ReaderHoldingDelegate?,
        temporaryPageStore: ReaderTemporaryPageStore? = nil
    ) {
        self.type = type
        self.delegate = delegate
        super.init()

        // need this so the page / chapters can be set before the rest of the views are loaded
        switch type {
            case .info(let infoPageType):
                infoView = ReaderInfoPageView(type: infoPageType == .previous ? .previous : .next)
            case .page:
                guard let temporaryPageStore else {
                    fatalError("ReaderPageViewController with type page requires a temporary page store")
                }
                pageView = ReaderPageView(parent: self, temporaryPageStore: temporaryPageStore)
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func configure() {
        switch type {
            case .info:
                // info view
                guard let infoView else { return }
                infoView.translatesAutoresizingMaskIntoConstraints = false
                view.addSubview(infoView)

            case .page:
                // zoom view
                let zoomView = ZoomableScrollView(frame: view.bounds)
                zoomView.zoomEnabled = didLoadPageSuccessfully && !isInDoublePageController
                zoomView.translatesAutoresizingMaskIntoConstraints = false
                self.zoomView = zoomView
                updateDoubleTapZoomSetting()
                view.addSubview(zoomView)

                // page view
                guard let pageView else { return }
                pageView.translatesAutoresizingMaskIntoConstraints = false
                zoomView.addSubview(pageView)
                zoomView.zoomView = pageView
                // hide live text button when zoomed in
                zoomView.onZoomScaleChanged = { [weak self] scale in
                    self?.pageView?.setLiveTextHidden(scale != 1 || (self?.delegate?.barsHidden ?? false))
                }
                view.addSubview(reloadButton)
        }
    }

    override func constrain() {
        if let infoView {
            NSLayoutConstraint.activate([
                infoView.topAnchor.constraint(equalTo: view.topAnchor),
                infoView.leftAnchor.constraint(equalTo: view.leftAnchor),
                infoView.rightAnchor.constraint(equalTo: view.rightAnchor),
                infoView.bottomAnchor.constraint(equalTo: view.bottomAnchor)
            ])
        } else if let zoomView, let pageView {
            NSLayoutConstraint.activate([
                zoomView.topAnchor.constraint(equalTo: view.topAnchor),
                zoomView.leftAnchor.constraint(equalTo: view.leftAnchor),
                zoomView.rightAnchor.constraint(equalTo: view.rightAnchor),
                zoomView.bottomAnchor.constraint(equalTo: view.bottomAnchor),

                pageView.widthAnchor.constraint(equalTo: zoomView.widthAnchor),
                pageView.heightAnchor.constraint(equalTo: zoomView.heightAnchor),

                reloadButton.centerXAnchor.constraint(equalTo: view.centerXAnchor),
                reloadButton.centerYAnchor.constraint(equalTo: view.centerYAnchor)
            ])
        }
    }

    override func observe() {
        addObserver(forName: "Reader.backgroundColor") { [weak self] _ in
            self?.loadPageBackground()
        }
        addObserver(forName: .orientationDidChange) { [weak self] _ in
            guard let self else { return }
            if self.view.window != nil {
                self.loadPageBackground(forceReload: true)
            } else {
                self.pageBackgroundTask?.cancel()
                self.pageBackground = nil
                self.needsPageBackgroundReload = true
            }
        }
        for key in [
            "Reader.disableDoubleTap",
            AppSettings.dictionary.enable.key,
            AppSettings.dictionary.lookupGesture.key,
            AppSettings.dictionary.restrictOCRLanguages.key,
            AppSettings.dictionary.restrictedOCRLanguages.key
        ] {
            addObserver(forName: key) { [weak self] _ in
                self?.updateDoubleTapZoomSetting()
            }
        }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        if needsPageBackgroundReload {
            needsPageBackgroundReload = false
            loadPageBackground(forceReload: true)
        }
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        guard previousTraitCollection?.userInterfaceStyle != traitCollection.userInterfaceStyle else { return }
        loadPageBackground() // fix page background resetting on system appearance change
    }

    func setPage(_ page: Page, sourceId: String? = nil, skipProcessing: Bool = false) {
        guard !pageSet, let pageView else { return }
        pageSet = true
        self.page = page
        self.sourceId = sourceId
        updateDoubleTapZoomSetting()
        reloadButton.isHidden = true
        zoomView?.zoomEnabled = false
        pageLoadTask?.cancel()
        pageLoadGeneration += 1
        let generation = pageLoadGeneration
        pageLoadTask = Task { [weak self] in
            guard !Task.isCancelled, self?.pageLoadGeneration == generation, self?.page == page else { return }
            let result = await pageView.setPage(page, sourceId: sourceId, skipProcessing: skipProcessing)
            guard let self, self.pageLoadGeneration == generation, !Task.isCancelled, self.page == page else { return }
            self.pageLoadTask = nil

            didLoadPageSuccessfully = result
            zoomView?.zoomEnabled = result && !isInDoublePageController
            reloadButton.isHidden = result

            // Update aspect ratio
            let oldAspectRatio = imageAspectRatio
            if result, let image = pageView.imageView.image {
                imageAspectRatio = image.size.width / image.size.height
            } else {
                imageAspectRatio = nil
            }

            // Notify if aspect ratio changed and became wide image
            if oldAspectRatio != imageAspectRatio && isWideImage {
                onAspectRatioUpdated?()
            }

            // Notify when image loading is complete with wide image status
            onImageisWideImage?(isWideImage)

            // determine page background color
            loadPageBackground()
        }
    }

    private func loadPageBackground(forceReload: Bool = false) {
        pageBackgroundTask?.cancel()
        pageBackgroundTask = nil

        // ensure no old gradients are left
        view.layer.sublayers?.removeAll(where: { $0 is CAGradientLayer })

        guard
            UserDefaults.standard.string(forKey: "Reader.backgroundColor") == "auto",
            !isInDoublePageController,
            pageBackground != nil || pageView?.imageView.image != nil
        else {
            view.backgroundColor = nil
            return
        }

        if !forceReload, let pageBackground {
            applyPageBackground(pageBackground)
            return
        }

        guard let image = pageView?.imageView.image else {
            let clearBackground = PageBackground.color(.clear)
            pageBackground = clearBackground
            applyPageBackground(clearBackground)
            return
        }

        let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene
        let orientation = if #available(iOS 16.0, *) {
            scene?.effectiveGeometry.interfaceOrientation
        } else {
            scene?.interfaceOrientation
        }
        let isLandscape = orientation?.isLandscape ?? false
        let expectedPage = page
        let expectedGeneration = pageLoadGeneration

        pageBackgroundTask = Task.detached(priority: .userInitiated) { [weak self] in
            let spec = PageBackground.chooseSpec(for: image, isLandscape: isLandscape)
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard
                    let self,
                    self.pageLoadGeneration == expectedGeneration,
                    self.page == expectedPage,
                    !self.isInDoublePageController
                else { return }
                let background = spec.makeBackground()
                self.pageBackground = background
                self.applyPageBackground(background)
            }
        }
    }

    private func applyPageBackground(_ background: PageBackground) {
        view.layer.sublayers?.removeAll(where: { $0 is CAGradientLayer })
        switch background {
            case .color(let color):
                view.backgroundColor = color
            case .gradient(let gradient):
                gradient.frame = view.bounds
                view.layer.insertSublayer(gradient, at: 0)
        }
    }

    @objc func reload() {
        guard let page else { return }
        pageLoadGeneration += 1
        pageLoadTask?.cancel()
        pageLoadTask = nil
        pageSet = false
        reloadButton.isHidden = true
        pageView?.cancelTasksAndClearImage()
        pageView?.progressView.setProgress(value: 0, withAnimation: false)
        pageView?.progressView.isHidden = false
        setPage(page, sourceId: sourceId)
    }

    func clearPage() {
        pageLoadGeneration += 1
        pageLoadTask?.cancel()
        pageLoadTask = nil
        pageBackgroundTask?.cancel()
        pageBackgroundTask = nil
        pageBackground = nil
        needsPageBackgroundReload = false
        page = nil
        pageSet = false
        didLoadPageSuccessfully = false
        pageView?.cancelTasksAndClearImage()
        zoomView?.zoomEnabled = false
        imageAspectRatio = nil
    }

    /// Evicts decoded image buffers and cancels analysis tasks for off-range pages
    /// while preserving `imageAspectRatio` so double-page wide-image pairing stays accurate.
    func evictImagePreservingMetadata() {
        guard pageSet else { return }
        pageLoadGeneration += 1
        pageLoadTask?.cancel()
        pageLoadTask = nil
        pageBackgroundTask?.cancel()
        pageBackgroundTask = nil
        pageBackground = nil
        needsPageBackgroundReload = false
        pageSet = false
        didLoadPageSuccessfully = false
        pageView?.cancelTasksAndClearImage()
        zoomView?.zoomEnabled = false
    }

    /// Check if this is a wide image (aspect ratio > 1)
    var isWideImage: Bool {
        guard let imageAspectRatio else { return false }
        return imageAspectRatio > 1
    }

    private func updateDoubleTapZoomSetting() {
        zoomView?.doubleTapEnabled = !AppSettings.dictionary.isReaderDoubleTapDisabled(language: page?.language)
    }
}
