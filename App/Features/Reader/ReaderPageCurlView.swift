import SwiftUI
import UIKit

struct ReaderPageCurlView: UIViewControllerRepresentable {
    let configuration: ReaderTextView
    let paperBackgroundColor: UIColor
    let backgroundImage: UIImage?
    let canGoPreviousChapter: Bool
    let canGoNextChapter: Bool
    let previousChapterTitle: String?
    let nextChapterTitle: String?
    let columnMaxWidth: CGFloat

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIViewController(context: Context) -> ReaderCurlHostViewController {
        let host = ReaderCurlHostViewController()
        context.coordinator.attach(to: host)
        context.coordinator.bindCommandBridge()
        return host
    }

    func updateUIViewController(_ uiViewController: ReaderCurlHostViewController, context: Context) {
        context.coordinator.update(with: self, in: uiViewController)
    }

    static func dismantleUIViewController(_ uiViewController: ReaderCurlHostViewController, coordinator: Coordinator) {
        coordinator.invalidate()
    }

    @MainActor
    final class Coordinator: NSObject, UIPageViewControllerDataSource, UIPageViewControllerDelegate, UIGestureRecognizerDelegate {
        var parent: ReaderPageCurlView
        private weak var hostController: ReaderCurlHostViewController?
        private weak var pageViewController: UIPageViewController?
        private weak var tapGesture: UITapGestureRecognizer?
        private var document: ReaderCurlDocument?
        private var layoutKey = ""
        private var chapterGeneration = -1
        private var currentPageIndex = 0
        private var lastViewportSize = CGSize.zero
        private var lastJumpPosition: Int?
        private var pendingPosition: Int?
        private var isAnimatingTransition = false
        private var isInteractiveTransition = false
        private var transitionToken = 0
        private var didCommitBoundary = false
        private var displayLink: CADisplayLink?
        private var autoReadElapsed: CFTimeInterval = 0
        private var lastTimestamp: CFTimeInterval = 0
        private var isAutoReading = false
        private var isAutoReadPaused = false
        private var secondsPerScreen = 10.0

        init(parent: ReaderPageCurlView) {
            self.parent = parent
            super.init()
        }

        func attach(to host: ReaderCurlHostViewController) {
            hostController = host
            host.view.accessibilityIdentifier = "reader.text"
            host.view.backgroundColor = parent.paperBackgroundColor

            let pageVC = UIPageViewController(
                transitionStyle: .pageCurl,
                navigationOrientation: .horizontal,
                options: [.spineLocation: UIPageViewController.SpineLocation.min.rawValue]
            )
            pageVC.isDoubleSided = false
            pageVC.dataSource = self
            pageVC.delegate = self
            pageVC.view.backgroundColor = parent.paperBackgroundColor
            pageVC.view.translatesAutoresizingMaskIntoConstraints = false

            host.addChild(pageVC)
            host.view.addSubview(pageVC.view)
            NSLayoutConstraint.activate([
                pageVC.view.leadingAnchor.constraint(equalTo: host.view.leadingAnchor),
                pageVC.view.trailingAnchor.constraint(equalTo: host.view.trailingAnchor),
                pageVC.view.topAnchor.constraint(equalTo: host.view.topAnchor),
                pageVC.view.bottomAnchor.constraint(equalTo: host.view.bottomAnchor)
            ])
            pageVC.didMove(toParent: host)
            pageViewController = pageVC

            // Replace UIPageViewController's edge-only tap gestures with Legado's
            // 3x3 tap grid while preserving UIKit's native 3D drag-to-curl pan gesture.
            let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
            tap.delaysTouchesBegan = false
            tap.cancelsTouchesInView = false
            tap.delegate = self
            for gesture in pageVC.gestureRecognizers {
                if gesture is UITapGestureRecognizer {
                    gesture.isEnabled = false
                } else if gesture is UIPanGestureRecognizer {
                    tap.require(toFail: gesture)
                }
            }
            host.view.addGestureRecognizer(tap)
            tapGesture = tap

            host.onViewportLayout = { [weak self] size in
                self?.handleViewportLayout(size)
            }

            let link = CADisplayLink(target: self, selector: #selector(stepAutoRead(_:)))
            link.add(to: .main, forMode: .common)
            displayLink = link
        }

        func invalidate() {
            unbindCommandBridge()
            displayLink?.invalidate()
            displayLink = nil
            hostController?.onViewportLayout = nil
        }

        func bindCommandBridge() {
            parent.configuration.pageCommandBridge?.onTurnPage = { [weak self] direction in
                self?.turnPage(direction)
            }
        }

        func unbindCommandBridge() {
            parent.configuration.pageCommandBridge?.onTurnPage = nil
        }

        func update(with newParent: ReaderPageCurlView, in host: ReaderCurlHostViewController) {
            let wasHolding = parent.configuration.holdsDisplayedPage
            let chapterChanged = chapterGeneration != newParent.configuration.chapterGeneration
            parent = newParent
            bindCommandBridge()

            host.view.backgroundColor = newParent.paperBackgroundColor
            pageViewController?.view.backgroundColor = newParent.paperBackgroundColor
            updateAutoRead(
                isRunning: newParent.configuration.isAutoReading,
                isPaused: newParent.configuration.isAutoReadPaused,
                secondsPerScreen: newParent.configuration.secondsPerScreen
            )

            if newParent.configuration.holdsDisplayedPage {
                if !wasHolding {
                    isAutoReadPaused = true
                }
                return
            }

            let viewportSize = host.view.bounds.size
            guard viewportSize.width > 1, viewportSize.height > 1 else {
                if chapterChanged {
                    pendingPosition = newParent.configuration.requestedPosition
                }
                return
            }

            let sizeChanged = abs(viewportSize.width - lastViewportSize.width) > 0.5
                || abs(viewportSize.height - lastViewportSize.height) > 0.5
            let newLayoutKey = makeLayoutKey(for: newParent, viewportSize: viewportSize)

            if chapterChanged || document == nil || layoutKey != newLayoutKey || sizeChanged {
                let targetPosition: Int
                if chapterChanged || document == nil {
                    targetPosition = newParent.configuration.requestedPosition
                } else {
                    targetPosition = pendingPosition ?? currentCharacterPosition()
                }
                rebuildDocument(viewportSize: viewportSize, targetPosition: targetPosition, resetChapter: chapterChanged)
            }

            if let jump = newParent.configuration.jumpPosition, lastJumpPosition != jump {
                lastJumpPosition = jump
                jumpToCharacterPosition(jump)
            } else if newParent.configuration.jumpPosition == nil {
                lastJumpPosition = nil
            }
        }

        private func handleViewportLayout(_ size: CGSize) {
            guard size.width > 1, size.height > 1, !parent.configuration.holdsDisplayedPage else { return }
            let sizeChanged = abs(size.width - lastViewportSize.width) > 0.5
                || abs(size.height - lastViewportSize.height) > 0.5
            if document == nil || sizeChanged {
                let position = pendingPosition ?? (document == nil ? parent.configuration.requestedPosition : currentCharacterPosition())
                rebuildDocument(viewportSize: size, targetPosition: position, resetChapter: document == nil)
            }
        }

        private func makeLayoutKey(for state: ReaderPageCurlView, viewportSize: CGSize) -> String {
            let c = state.configuration
            let bgHash = state.backgroundImage?.hashValue ?? 0
            let colKey = state.columnMaxWidth.isFinite ? Int(state.columnMaxWidth.rounded()) : -1
            return "\(c.text.hashValue)|\(c.title)|\(c.isVolume)|\(c.scrollTypographyKey)|\(state.paperBackgroundColor.hash)|\(bgHash)|\(colKey)|\(Int(viewportSize.width.rounded()))x\(Int(viewportSize.height.rounded()))"
        }

        private func rebuildDocument(viewportSize: CGSize, targetPosition: Int, resetChapter: Bool) {
            guard let pageVC = pageViewController else { return }
            lastViewportSize = viewportSize
            chapterGeneration = parent.configuration.chapterGeneration
            layoutKey = makeLayoutKey(for: parent, viewportSize: viewportSize)
            didCommitBoundary = false
            isAnimatingTransition = false
            isInteractiveTransition = false
            transitionToken &+= 1
            pageVC.view.isUserInteractionEnabled = true

            let built = ReaderCurlDocument(
                configuration: parent.configuration,
                viewportSize: viewportSize,
                columnMaxWidth: parent.columnMaxWidth,
                paperBackgroundColor: parent.paperBackgroundColor,
                backgroundImage: parent.backgroundImage
            )
            document = built
            let targetIndex = built.pageIndex(forCharacterPosition: targetPosition)
            currentPageIndex = targetIndex
            pendingPosition = nil

            let controller = makePageController(index: targetIndex, document: built)
            // Flush UIPageViewController's cached neighbor controllers before resetting
            // non-animated state so chapter/style changes never show stale pages.
            pageVC.dataSource = nil
            pageVC.dataSource = self
            pageVC.setViewControllers([controller], direction: .forward, animated: false)
            reportMetrics(document: built, pageIndex: targetIndex, notifyPageChanged: false, resetChapter: resetChapter)
        }

        private func jumpToCharacterPosition(_ position: Int) {
            guard let document, let pageVC = pageViewController else { return }
            let targetIndex = document.pageIndex(forCharacterPosition: position)
            guard targetIndex != currentPageIndex || !(pageVC.viewControllers?.first is ReaderCurlPageViewController) else {
                reportMetrics(document: document, pageIndex: targetIndex, notifyPageChanged: false, resetChapter: false)
                return
            }
            isAnimatingTransition = false
            didCommitBoundary = false
            transitionToken &+= 1
            pageVC.view.isUserInteractionEnabled = true
            currentPageIndex = targetIndex
            let controller = makePageController(index: targetIndex, document: document)
            pageVC.dataSource = nil
            pageVC.dataSource = self
            pageVC.setViewControllers([controller], direction: .forward, animated: false)
            reportMetrics(document: document, pageIndex: targetIndex, notifyPageChanged: true, resetChapter: false)
        }

        private func currentCharacterPosition() -> Int {
            guard let document else { return parent.configuration.readerPosition }
            return document.characterPosition(forPageIndex: currentPageIndex)
        }

        private func reportMetrics(document: ReaderCurlDocument, pageIndex: Int, notifyPageChanged: Bool, resetChapter: Bool) {
            let safeIndex = min(max(pageIndex, 0), max(document.pages.count - 1, 0))
            let current = safeIndex + 1
            let total = max(document.pages.count, 1)
            let position = document.characterPosition(forPageIndex: safeIndex)
            let ranges = document.contentRanges
            let generation = chapterGeneration
            DispatchQueue.main.async { [weak self] in
                guard let self, self.chapterGeneration == generation else { return }
                if self.parent.configuration.currentPage != current {
                    self.parent.configuration.currentPage = current
                }
                if self.parent.configuration.totalPages != total {
                    self.parent.configuration.totalPages = total
                }
                if self.parent.configuration.pageRanges != ranges {
                    self.parent.configuration.pageRanges = ranges
                }
                if self.parent.configuration.readerPosition != position {
                    self.parent.configuration.readerPosition = position
                }
                if notifyPageChanged {
                    self.parent.configuration.onPageChanged()
                }
            }
        }

        private func makePageController(index: Int, document: ReaderCurlDocument) -> ReaderCurlPageViewController {
            ReaderCurlPageViewController(document: document, pageIndex: index)
        }

        private func makeBoundaryController(direction: Int) -> ReaderCurlBoundaryViewController {
            let title = direction > 0 ? parent.nextChapterTitle : parent.previousChapterTitle
            return ReaderCurlBoundaryViewController(
                direction: direction,
                chapterTitle: title,
                paperBackgroundColor: parent.paperBackgroundColor,
                foregroundColor: parent.configuration.foregroundColor,
                backgroundImage: parent.backgroundImage
            )
        }

        private func commitBoundaryTransition(direction: Int) {
            guard !didCommitBoundary else { return }
            didCommitBoundary = true
            autoReadElapsed = 0
            let position = currentCharacterPosition()
            if direction > 0 {
                parent.configuration.onReachedEnd(position)
            } else {
                parent.configuration.onReachedStart(position)
            }
        }

        func turnPage(_ direction: Int) {
            guard !isAnimatingTransition,
                  !isInteractiveTransition,
                  pageViewController != nil,
                  let document else { return }
            autoReadElapsed = 0

            let targetIndex = currentPageIndex + direction
            let navDirection: UIPageViewController.NavigationDirection = direction > 0 ? .forward : .reverse

            if targetIndex < 0 {
                guard parent.canGoPreviousChapter else { return }
                let boundary = makeBoundaryController(direction: -1)
                animateTurn(to: boundary, direction: navDirection) { [weak self] completed in
                    guard let self, completed else { return }
                    self.commitBoundaryTransition(direction: -1)
                }
                return
            }
            if targetIndex >= document.pages.count {
                guard parent.canGoNextChapter else {
                    if isAutoReading {
                        parent.configuration.onReachedEnd(currentCharacterPosition())
                    }
                    return
                }
                let boundary = makeBoundaryController(direction: 1)
                animateTurn(to: boundary, direction: navDirection) { [weak self] completed in
                    guard let self, completed else { return }
                    self.commitBoundaryTransition(direction: 1)
                }
                return
            }

            let targetVC = makePageController(index: targetIndex, document: document)
            animateTurn(to: targetVC, direction: navDirection) { [weak self] completed in
                guard let self, completed else { return }
                self.currentPageIndex = targetIndex
                self.reportMetrics(document: document, pageIndex: targetIndex, notifyPageChanged: true, resetChapter: false)
            }
        }

        private func animateTurn(
            to target: UIViewController,
            direction: UIPageViewController.NavigationDirection,
            completion: @escaping (Bool) -> Void
        ) {
            guard let pageVC = pageViewController else { return }
            isAnimatingTransition = true
            transitionToken &+= 1
            let token = transitionToken
            pageVC.view.isUserInteractionEnabled = false

            // Safety fallback in case UIKit drops a page-curl completion callback during rotation.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.65) { [weak self] in
                guard let self, self.transitionToken == token, self.isAnimatingTransition else { return }
                self.isAnimatingTransition = false
                self.pageViewController?.view.isUserInteractionEnabled = true
            }

            pageVC.setViewControllers([target], direction: direction, animated: true) { [weak self] finished in
                guard let self, self.transitionToken == token else { return }
                self.isAnimatingTransition = false
                self.pageViewController?.view.isUserInteractionEnabled = true
                completion(finished)
            }
        }

        // MARK: - UIPageViewControllerDataSource

        func pageViewController(
            _ pageViewController: UIPageViewController,
            viewControllerBefore viewController: UIViewController
        ) -> UIViewController? {
            guard let document else { return nil }
            if let pageVC = viewController as? ReaderCurlPageViewController {
                if pageVC.pageIndex > 0 {
                    return makePageController(index: pageVC.pageIndex - 1, document: document)
                }
                return parent.canGoPreviousChapter ? makeBoundaryController(direction: -1) : nil
            }
            return nil
        }

        func pageViewController(
            _ pageViewController: UIPageViewController,
            viewControllerAfter viewController: UIViewController
        ) -> UIViewController? {
            guard let document else { return nil }
            if let pageVC = viewController as? ReaderCurlPageViewController {
                if pageVC.pageIndex + 1 < document.pages.count {
                    return makePageController(index: pageVC.pageIndex + 1, document: document)
                }
                return parent.canGoNextChapter ? makeBoundaryController(direction: 1) : nil
            }
            return nil
        }

        // MARK: - UIPageViewControllerDelegate

        func pageViewController(
            _ pageViewController: UIPageViewController,
            willTransitionTo pendingViewControllers: [UIViewController]
        ) {
            isInteractiveTransition = true
            autoReadElapsed = 0
        }

        func pageViewController(
            _ pageViewController: UIPageViewController,
            didFinishAnimating finished: Bool,
            previousViewControllers: [UIViewController],
            transitionCompleted completed: Bool
        ) {
            isInteractiveTransition = false
            isAnimatingTransition = false
            pageViewController.view.isUserInteractionEnabled = true
            guard completed, let visible = pageViewController.viewControllers?.first else { return }
            if let pageVC = visible as? ReaderCurlPageViewController, let document {
                currentPageIndex = pageVC.pageIndex
                didCommitBoundary = false
                reportMetrics(document: document, pageIndex: pageVC.pageIndex, notifyPageChanged: true, resetChapter: false)
            } else if let boundary = visible as? ReaderCurlBoundaryViewController {
                commitBoundaryTransition(direction: boundary.direction)
            }
        }

        // MARK: - 3x3 Tap Grid

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            if gestureRecognizer === tapGesture {
                return !isAnimatingTransition
            }
            return true
        }

        @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
            guard let hostView = hostController?.view, gesture.state == .ended, !isAnimatingTransition else { return }
            let point = gesture.location(in: hostView)
            let column = min(max(Int(point.x / max(hostView.bounds.width / 3, 1)), 0), 2)
            let row = min(max(Int(point.y / max(hostView.bounds.height / 3, 1)), 0), 2)
            let index = row * 3 + column
            let actions = parent.configuration.clickActions
            let action = index == 4 ? 0 : (actions.indices.contains(index) ? actions[index] : 0)
            switch action {
            case 1: turnPage(1)
            case 2: turnPage(-1)
            case -1: break
            default: parent.configuration.onTapAction(action)
            }
        }

        // MARK: - Auto Read

        private func updateAutoRead(isRunning: Bool, isPaused: Bool, secondsPerScreen: Double) {
            let wasRunning = isAutoReading
            isAutoReading = isRunning
            isAutoReadPaused = isPaused
            self.secondsPerScreen = max(1, secondsPerScreen)
            if !isRunning || (!wasRunning && isRunning) || isPaused {
                autoReadElapsed = 0
                lastTimestamp = 0
            }
        }

        @objc private func stepAutoRead(_ link: CADisplayLink) {
            guard isAutoReading, !isAutoReadPaused, !isAnimatingTransition, !isInteractiveTransition else {
                lastTimestamp = link.timestamp
                return
            }
            guard lastTimestamp > 0 else {
                lastTimestamp = link.timestamp
                return
            }
            autoReadElapsed += link.timestamp - lastTimestamp
            lastTimestamp = link.timestamp
            guard autoReadElapsed >= secondsPerScreen else { return }
            autoReadElapsed = 0
            turnPage(1)
        }
    }
}

@MainActor
final class ReaderCurlHostViewController: UIViewController {
    var onViewportLayout: ((CGSize) -> Void)?
    private var reportedSize = CGSize.zero

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard view.bounds.width > 1, view.bounds.height > 1 else { return }
        if abs(view.bounds.width - reportedSize.width) > 0.5 || abs(view.bounds.height - reportedSize.height) > 0.5 {
            reportedSize = view.bounds.size
            onViewportLayout?(view.bounds.size)
        }
    }
}

@MainActor
private struct ReaderCurlPage {
    let glyphRange: NSRange
    let characterRange: NSRange
    let offset: CGFloat
    let height: CGFloat
}

@MainActor
private final class ReaderCurlDocument {
    let textStorage: NSTextStorage
    let layoutManager: NSLayoutManager
    let textContainer: NSTextContainer
    let pages: [ReaderCurlPage]
    let contentRanges: [NSRange]
    let prefixLength: Int
    let contentLength: Int
    let textOriginX: CGFloat
    let textOriginY: CGFloat
    let viewportHeight: CGFloat
    let paperBackgroundColor: UIColor
    let backgroundImage: UIImage?

    init(
        configuration c: ReaderTextView,
        viewportSize: CGSize,
        columnMaxWidth: CGFloat,
        paperBackgroundColor: UIColor,
        backgroundImage: UIImage?
    ) {
        self.paperBackgroundColor = paperBackgroundColor
        self.backgroundImage = backgroundImage
        let totalContentLength = c.text.utf16.count
        self.contentLength = totalContentLength

        let effectiveColumnWidth = min(viewportSize.width, max(columnMaxWidth, 320))
        let sideMargin = max(0, (viewportSize.width - effectiveColumnWidth) / 2)
        let horizontalPadding = CGFloat(c.paddingLeft + c.paddingRight)
        let textWidth = max(effectiveColumnWidth - horizontalPadding, 40)
        let topInset = CGFloat(c.paddingTop + c.headerInset)
        let bottomInset = CGFloat(c.paddingBottom + c.footerInset)
        let usableHeight = max(viewportSize.height - topInset - bottomInset, 40)

        self.textOriginX = sideMargin + CGFloat(c.paddingLeft)
        self.textOriginY = topInset
        self.viewportHeight = usableHeight

        let typography = ReaderTypography(configuration: c)
        let rendered = NSMutableAttributedString(string: "")
        let displaysTitle = c.titleMode != 2 || c.isVolume
        let titlePrefix = displaysTitle && !c.title.isEmpty ? c.title + "\n" : ""
        if !titlePrefix.isEmpty {
            rendered.append(NSAttributedString(string: titlePrefix, attributes: typography.headingAttributes))
        }
        let headerPrefixLength = rendered.length
        self.prefixLength = headerPrefixLength
        rendered.append(NSAttributedString(string: c.text, attributes: typography.bodyAttributes))

        let storage = NSTextStorage(attributedString: rendered)
        let manager = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: textWidth, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 4
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
        manager.ensureLayout(for: container)

        var computed: [ReaderCurlPage] = []
        var startY: CGFloat = 0
        var endY: CGFloat = 0
        var startGlyph = 0
        var endGlyph = 0
        func appendPage() {
            guard endGlyph > startGlyph else { return }
            let glyphs = NSRange(location: startGlyph, length: endGlyph - startGlyph)
            let characters = manager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
            computed.append(.init(glyphRange: glyphs, characterRange: characters, offset: startY, height: endY - startY))
        }
        manager.enumerateLineFragments(forGlyphRange: NSRange(location: 0, length: manager.numberOfGlyphs)) {
            rect, _, _, glyphs, _ in
            if endGlyph > startGlyph, rect.maxY - startY > usableHeight + 0.01 {
                appendPage()
                startY = rect.minY
                startGlyph = glyphs.location
            }
            endY = rect.maxY
            endGlyph = NSMaxRange(glyphs)
        }
        appendPage()

        if computed.isEmpty {
            computed = [.init(glyphRange: NSRange(location: 0, length: 0), characterRange: NSRange(location: 0, length: 0), offset: 0, height: 0)]
        }

        self.textStorage = storage
        self.layoutManager = manager
        self.textContainer = container
        self.pages = computed
        self.contentRanges = computed.map { page in
            let start = max(page.characterRange.location - headerPrefixLength, 0)
            let end = min(page.characterRange.location + page.characterRange.length - headerPrefixLength, totalContentLength)
            return NSRange(location: start, length: max(end - start, 0))
        }
    }

    func pageIndex(forCharacterPosition position: Int) -> Int {
        guard !pages.isEmpty else { return 0 }
        if position <= 0 { return 0 }
        let location = ReaderPositionResolver.renderedLocation(
            position: position,
            prefixLength: prefixLength,
            renderedLength: textStorage.length
        )
        return pages.firstIndex { NSLocationInRange(location, $0.characterRange) } ?? (pages.count - 1)
    }

    func characterPosition(forPageIndex index: Int) -> Int {
        guard pages.indices.contains(index) else { return 0 }
        return min(max(pages[index].characterRange.location - prefixLength, 0), contentLength)
    }
}

@MainActor
private final class ReaderCurlPageViewController: UIViewController {
    let document: ReaderCurlDocument
    let pageIndex: Int

    init(document: ReaderCurlDocument, pageIndex: Int) {
        self.document = document
        self.pageIndex = pageIndex
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        let canvas = ReaderCurlCanvasView(document: document, pageIndex: pageIndex)
        view = canvas
    }
}

@MainActor
private final class ReaderCurlCanvasView: UIView {
    private let document: ReaderCurlDocument
    private let pageIndex: Int

    init(document: ReaderCurlDocument, pageIndex: Int) {
        self.document = document
        self.pageIndex = pageIndex
        super.init(frame: .zero)
        isOpaque = true
        backgroundColor = document.paperBackgroundColor
        contentMode = .redraw
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func draw(_ rect: CGRect) {
        document.paperBackgroundColor.setFill()
        UIRectFill(bounds)

        if let image = document.backgroundImage, image.size.width > 0, image.size.height > 0 {
            let scale = max(bounds.width / image.size.width, bounds.height / image.size.height)
            let drawSize = CGSize(width: image.size.width * scale, height: image.size.height * scale)
            let drawRect = CGRect(
                x: (bounds.width - drawSize.width) / 2,
                y: (bounds.height - drawSize.height) / 2,
                width: drawSize.width,
                height: drawSize.height
            )
            image.draw(in: drawRect)
        }

        guard document.pages.indices.contains(pageIndex) else { return }
        let page = document.pages[pageIndex]
        guard page.glyphRange.length > 0, let ctx = UIGraphicsGetCurrentContext() else { return }

        ctx.saveGState()
        let clipRect = CGRect(
            x: 0,
            y: document.textOriginY,
            width: bounds.width,
            height: min(page.height + 1, document.viewportHeight)
        )
        ctx.clip(to: clipRect)
        let origin = CGPoint(x: document.textOriginX, y: document.textOriginY - page.offset)
        document.layoutManager.drawBackground(forGlyphRange: page.glyphRange, at: origin)
        document.layoutManager.drawGlyphs(forGlyphRange: page.glyphRange, at: origin)
        ctx.restoreGState()
    }
}

@MainActor
private final class ReaderCurlBoundaryViewController: UIViewController {
    let direction: Int
    private let chapterTitle: String?
    private let paperBackgroundColor: UIColor
    private let foregroundColor: UIColor
    private let backgroundImage: UIImage?

    init(
        direction: Int,
        chapterTitle: String?,
        paperBackgroundColor: UIColor,
        foregroundColor: UIColor,
        backgroundImage: UIImage?
    ) {
        self.direction = direction
        self.chapterTitle = chapterTitle
        self.paperBackgroundColor = paperBackgroundColor
        self.foregroundColor = foregroundColor
        self.backgroundImage = backgroundImage
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.isOpaque = true
        view.backgroundColor = paperBackgroundColor

        if let backgroundImage {
            let imageView = UIImageView(image: backgroundImage)
            imageView.contentMode = .scaleAspectFill
            imageView.clipsToBounds = true
            imageView.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(imageView)
            NSLayoutConstraint.activate([
                imageView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                imageView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                imageView.topAnchor.constraint(equalTo: view.topAnchor),
                imageView.bottomAnchor.constraint(equalTo: view.bottomAnchor)
            ])
        }

        let badge = UILabel()
        badge.text = direction > 0 ? "下一章" : "上一章"
        badge.font = .systemFont(ofSize: 14, weight: .medium)
        badge.textColor = foregroundColor.withAlphaComponent(0.55)
        badge.textAlignment = .center

        let titleLabel = UILabel()
        titleLabel.text = chapterTitle?.isEmpty == false ? chapterTitle : (direction > 0 ? "正在加载下一章…" : "正在加载上一章…")
        titleLabel.font = .systemFont(ofSize: 20, weight: .semibold)
        titleLabel.textColor = foregroundColor.withAlphaComponent(0.85)
        titleLabel.numberOfLines = 2
        titleLabel.textAlignment = .center

        let stack = UIStackView(arrangedSubviews: [badge, titleLabel])
        stack.axis = .vertical
        stack.spacing = 10
        stack.alignment = .center
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 40),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -40)
        ])
    }
}
