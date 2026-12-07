import AppKit
import OSLog

final class PhotoOrderDragSource: NSObject, NSDraggingSource {
    var ended: (() -> Void)?
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? [.copy, .move] : .copy
    }
    func ignoreModifierKeys(for session: NSDraggingSession) -> Bool { true }
    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) { ended?() }
}

final class PhotoCollectionView: NSCollectionView {
    var openCurrent: (() -> Void)?
    var trashCurrent: (() -> Void)?
    var toggleTag: (() -> Void)?
    var clearSelection: (() -> Void)?
    var photoPaths: Set<IndexPath> = []
    var itemPaths: Set<IndexPath> = []
    var dragURLs: ((Set<IndexPath>) -> [URL])?
    let orderDragSource = PhotoOrderDragSource()
    var startOrderDrag: ((Set<IndexPath>) -> Bool)?
    var undoOrder: (() -> Bool)?
    private var insertionGuide: NSRect?
    private var orderDragWindowPoint: NSPoint?
    private var orderDragScroll: Timer?
    var copyAction: (() -> Void)?
    var pasteAction: (() -> Void)?
    @objc func copy(_ sender: Any?) { copyAction?() }
    @objc func paste(_ sender: Any?) { pasteAction?() }
    var copyDropOutline = false { didSet { needsDisplay = true } }
    override func draggingExited(_ sender: NSDraggingInfo?) {
        copyDropOutline = false; clearOrderDrop(); super.draggingExited(sender)
    }
    private(set) var interactionPath: IndexPath?
    var clickSelection: ((IndexPath, NSEvent.ModifierFlags) -> Set<IndexPath>)?
    var marqueeChanged: ((Set<IndexPath>, Bool) -> Void)?
    private(set) var isMarqueeTracking = false
    private(set) var marqueeRect: NSRect?
    private(set) var marqueeFrameTimes: [Double] = []
    private(set) var marqueeCosts: [[String: Double]] = []
    private(set) var applyingSelection = false
    private var knownSelectionPaths: Set<IndexPath> = []
    private var dragOrigin: NSPoint?
    private var collapseOnMouseUp: (() -> Void)?
    override func mouseUp(with event: NSEvent) {
        let collapse = collapseOnMouseUp
        collapseOnMouseUp = nil; dragOrigin = nil
        collapse?()
    }
    override func mouseDragged(with event: NSEvent) {
        guard let origin = dragOrigin else { return }
        let point = convert(event.locationInWindow, from: nil)
        guard hypot(point.x - origin.x, point.y - origin.y) >= 4,
              let urls = dragURLs?(knownSelectionPaths), !urls.isEmpty else { return }
        dragOrigin = nil; collapseOnMouseUp = nil
        let image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: "복사")
        let items = urls.enumerated().map { index, url -> NSDraggingItem in
            let item = NSDraggingItem(pasteboardWriter: url as NSURL)
            item.setDraggingFrame(NSRect(x: origin.x + CGFloat(index % 8) * 3, y: origin.y, width: 40, height: 40), contents: image)
            return item
        }
        let source: NSDraggingSource = startOrderDrag?(knownSelectionPaths) == true ? orderDragSource : CopyDragSource.shared
        beginDraggingSession(with: items, event: event, source: source)
    }
    func noteSelection(_ paths: Set<IndexPath>) { knownSelectionPaths = paths }
    func captureNativeSelection() { knownSelectionPaths = selectionIndexPaths }
    func applySelection(_ paths: Set<IndexPath>) {
        let added = paths.subtracting(knownSelectionPaths), removed = knownSelectionPaths.subtracting(paths)
        knownSelectionPaths = paths
        applyingSelection = true
        defer { applyingSelection = false }
        if !removed.isEmpty { deselectItems(at: removed) }
        if !added.isEmpty { selectItems(at: added, scrollPosition: []) }
    }
    override func selectAll(_ sender: Any?) {
        interactionPath = nil
        applySelection(photoPaths)
        marqueeChanged?(photoPaths, true)
    }
    override func keyDown(with event: NSEvent) {
        interactionPath = nil
        if event.keyCode == 53 { applySelection([]); clearSelection?(); return }
        if event.modifierFlags.contains(.command), event.charactersIgnoringModifiers?.lowercased() == "a" { selectAll(nil); return }
        if event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command,
           event.charactersIgnoringModifiers?.lowercased() == "z", undoOrder?() == true { return }
        if event.keyCode == 36 || event.keyCode == 76 {
            if !event.isARepeat { openCurrent?() }; return
        }
        guard let action = PhotoShortcuts.editingAction(event) else { super.keyDown(with: event); return }
        guard !event.isARepeat else { return }
        switch action {
        case .trash: trashCurrent?()
        case .toggleTag: toggleTag?()
        }
    }
    // Photo clicks use explicit modifier flags and a stable file anchor.
    // AppKit retains keyboard navigation and ordinary folder/document handling.
    override func mouseDown(with event: NSEvent) {
        let origin = convert(event.locationInWindow, from: nil)
        window?.makeFirstResponder(self)
        dragOrigin = nil; collapseOnMouseUp = nil
        interactionPath = indexPathForItem(at: origin)
        if event.clickCount == 1, let path = interactionPath, itemPaths.contains(path), let clickSelection {
            dragOrigin = origin
            collapseOnMouseUp = nil
            let modifiers = event.modifierFlags
            if knownSelectionPaths.contains(path), modifiers.intersection([.command, .shift]).isEmpty {
                collapseOnMouseUp = { [weak self] in
                    guard let self else { return }
                    let paths = clickSelection(path, modifiers)
                    self.applySelection(paths); self.marqueeChanged?(paths, true)
                }
            } else {
                let paths = clickSelection(path, modifiers)
                applySelection(paths); marqueeChanged?(paths, true)
            }
            return
        }
        guard indexPathForItem(at: origin) == nil, event.clickCount == 1, let window else {
            super.mouseDown(with: event); return
        }
        window.makeFirstResponder(self)
        isMarqueeTracking = true
        let original = knownSelectionPaths
        let additive = event.modifierFlags.contains(.shift)
        let toggle = event.modifierFlags.contains(.command)
        if !additive && !toggle { applySelection([]); marqueeChanged?([], false) }
        var last = event
        var dragged = false, lastApplied = TimeInterval(0)
        NSEvent.startPeriodicEvents(afterDelay: 0.05, withPeriod: 1.0 / 30)
        defer {
            NSEvent.stopPeriodicEvents(); isMarqueeTracking = false; marqueeRect = nil; needsDisplay = true
            marqueeChanged?(knownSelectionPaths, true)
        }
        while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp, .periodic, .keyDown]) {
            if next.type == .leftMouseUp {
                if dragged { updateMarquee(from: origin, to: convert(next.locationInWindow, from: nil), original: original, additive: additive, toggle: toggle) }
                break
            }
            if next.type == .keyDown {
                if next.keyCode == 53 { applySelection([]); marqueeChanged?([], false); break }
                continue
            }
            if next.type != .periodic { last = next; dragged = true }
            let now = ProcessInfo.processInfo.systemUptime
            guard now - lastApplied >= 1.0 / 60 else { continue }
            lastApplied = now
            let point = convert(last.locationInWindow, from: nil)
            _ = scrollMarquee(toward: point)
            updateMarquee(from: origin, to: convert(last.locationInWindow, from: nil), original: original, additive: additive, toggle: toggle)
        }
    }
    @discardableResult
    func scrollMarquee(toward point: NSPoint) -> Bool {
        guard let scroll = enclosingScrollView else { return false }
        let clip = scroll.contentView, visible = visibleRect
        let band: CGFloat = 36
        var dy: CGFloat = 0
        if point.y < visible.minY + band { dy = -min(28, visible.minY + band - point.y) }
        else if point.y > visible.maxY - band { dy = min(28, point.y - visible.maxY + band) }
        guard dy != 0 else { return false }
        var rect = clip.bounds; rect.origin.y += isFlipped ? dy : -dy
        let next = clip.constrainBoundsRect(rect)
        guard next.origin != clip.bounds.origin else { return false }
        clip.scroll(to: next.origin); scroll.reflectScrolledClipView(clip)
        return true
    }
    func updateMarquee(from origin: NSPoint, to point: NSPoint, original: Set<IndexPath>, additive: Bool, toggle: Bool) {
        let started = ProcessInfo.processInfo.systemUptime
        let rect = NSRect(x: min(origin.x, point.x), y: min(origin.y, point.y), width: abs(point.x - origin.x), height: abs(point.y - origin.y))
        let old = marqueeRect ?? .zero; marqueeRect = rect
        // Query layout geometry, including offscreen items. Never create cells
        // or decode images to decide whether an item intersects the marquee.
        var hits: Set<IndexPath> = []
        for attributes in collectionViewLayout?.layoutAttributesForElements(in: rect) ?? [] {
            if attributes.representedElementCategory == .item, attributes.frame.intersects(rect),
               let path = attributes.indexPath, photoPaths.contains(path) { hits.insert(path) }
        }
        let paths = toggle ? original.symmetricDifference(hits) : additive ? original.union(hits) : hits
        let geometryDone = ProcessInfo.processInfo.systemUptime
        let changed = knownSelectionPaths != paths
        if changed { applySelection(paths) }
        let nativeDone = ProcessInfo.processInfo.systemUptime
        if changed { marqueeChanged?(paths, false) }
        let modelDone = ProcessInfo.processInfo.systemUptime
        marqueeCosts.append(["geometryMs": (geometryDone - started) * 1000, "nativeMs": (nativeDone - geometryDone) * 1000, "modelMs": (modelDone - nativeDone) * 1000])
        if marqueeCosts.count > 128 { marqueeCosts.removeFirst() }
        setNeedsDisplay(old.union(rect).insetBy(dx: -2, dy: -2))
        marqueeFrameTimes.append((ProcessInfo.processInfo.systemUptime - started) * 1000)
        if marqueeFrameTimes.count > 128 { marqueeFrameTimes.removeFirst() }
    }
    func orderInsertion(at windowPoint: NSPoint) -> (path: IndexPath, after: Bool, guide: NSRect)? {
        let point = convert(windowPoint, from: nil)
        guard visibleRect.contains(point) else { return nil }
        let neighborhood = NSRect(x: visibleRect.minX, y: point.y - 165, width: visibleRect.width, height: 330)
        func photoAttributes(near rect: NSRect) -> [NSCollectionViewLayoutAttributes] {
            (collectionViewLayout?.layoutAttributesForElements(in: rect) ?? []).filter {
                $0.representedElementCategory == .item && $0.indexPath.map { photoPaths.contains($0) } == true
            }
        }
        let nearby = photoAttributes(near: neighborhood)
        let photos = nearby.isEmpty ? photoAttributes(near: visibleRect) : nearby
        guard let closestRow = photos.min(by: { abs($0.frame.midY - point.y) < abs($1.frame.midY - point.y) }),
              let item = photos.filter({ abs($0.frame.midY - closestRow.frame.midY) < 1 }).min(by: {
                  abs($0.frame.midX - point.x) < abs($1.frame.midX - point.x)
              }), let path = item.indexPath else { return nil }
        let frame = item.frame
        let after: Bool
        if point.y < frame.minY && isFlipped || point.y > frame.maxY && !isFlipped { after = false }
        else if point.y > frame.maxY && isFlipped || point.y < frame.minY && !isFlipped { after = true }
        else { after = point.x >= frame.midX }
        return (path, after, NSRect(x: after ? frame.maxX : frame.minX - 3, y: frame.minY, width: 3, height: frame.height))
    }

    func showOrderDrop(at windowPoint: NSPoint, guide: NSRect) {
        orderDragWindowPoint = windowPoint
        setInsertionGuide(guide)
        guard orderDragScroll == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            guard let self, let windowPoint = self.orderDragWindowPoint else { return }
            let point = self.convert(windowPoint, from: nil)
            if self.visibleRect.contains(point), self.scrollMarquee(toward: point) {
                self.setInsertionGuide(self.orderInsertion(at: windowPoint)?.guide)
            }
        }
        orderDragScroll = timer
        RunLoop.main.add(timer, forMode: .common)
        RunLoop.main.add(timer, forMode: .eventTracking)
    }

    func clearOrderDrop() {
        orderDragScroll?.invalidate()
        orderDragScroll = nil
        orderDragWindowPoint = nil
        setInsertionGuide(nil)
    }

    private func setInsertionGuide(_ rect: NSRect?) {
        guard insertionGuide != rect else { return }
        if let insertionGuide { setNeedsDisplay(insertionGuide) }
        insertionGuide = rect
        if let rect { setNeedsDisplay(rect) }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if copyDropOutline {
            ProTheme.accent.setStroke()
            let outline = NSBezierPath(rect: visibleRect.insetBy(dx: 3, dy: 3))
            outline.lineWidth = 3; outline.stroke()
        }
        if let insertionGuide { ProTheme.accent.setFill(); insertionGuide.fill() }
        if let rect = marqueeRect {
            ProTheme.accent.withAlphaComponent(0.12).setFill(); NSBezierPath(rect: rect).fill()
            ProTheme.accent.setStroke(); let border = NSBezierPath(rect: rect); border.lineWidth = 1; border.stroke()
        }
    }
}

// Native switch cells can override attributed-title colors when drawing.
// Keep the standard checkbox and draw only its label in the existing rose color.
private final class TagFilterButtonCell: NSButtonCell {
    override func drawTitle(_ title: NSAttributedString, withFrame frame: NSRect, in controlView: NSView) -> NSRect {
        let label = NSMutableAttributedString(attributedString: title)
        label.addAttribute(.foregroundColor, value: ProTheme.accent, range: NSRange(location: 0, length: label.length))
        label.draw(in: frame)
        return frame
    }
}

private final class SortButtonCell: NSButtonCell {
    override func drawTitle(_ title: NSAttributedString, withFrame frame: NSRect, in controlView: NSView) -> NSRect {
        let label = NSMutableAttributedString(attributedString: title)
        label.addAttribute(.foregroundColor, value: state == .on ? ProTheme.accent : ProTheme.secondary,
                           range: NSRange(location: 0, length: label.length))
        label.draw(in: frame); return frame
    }
}

final class ThumbnailItem: NSCollectionViewItem {
    var request: Operation?
    var representedURL: URL?
    var isCurrent = false { didSet { updateSelectionAppearance() } }
    override var highlightState: NSCollectionViewItem.HighlightState { didSet { updateSelectionAppearance() } }
    private func updateSelectionAppearance() {
        let drop = highlightState == .asDropTarget
        (view as? ProSurfaceView)?.fillColor = drop ? ProTheme.accent.withAlphaComponent(0.18) : (isSelected ? ProTheme.selection : .clear)
        view.wantsLayer = true; view.layer?.cornerRadius = 8
        view.layer?.borderWidth = drop ? 3 : (isCurrent ? 2 : 0)
        view.layer?.borderColor = ProTheme.accent.cgColor
    }
    let tagMarker = TagMarkerView()
    override func loadView() {
        let container = ProSurfaceView(); container.fillColor = .clear; container.cornerRadius = 8
        let image = NSImageView(); image.imageScaling = .scaleProportionallyUpOrDown
        let label = NSTextField(labelWithString: "")
        label.lineBreakMode = .byWordWrapping; label.maximumNumberOfLines = 2
        label.alignment = .center; label.font = .systemFont(ofSize: 11, weight: .medium); label.textColor = ProTheme.text
        for view in [image, label, tagMarker] {
            view.translatesAutoresizingMaskIntoConstraints = false; container.addSubview(view)
        }
        NSLayoutConstraint.activate([
            image.topAnchor.constraint(equalTo: container.topAnchor, constant: 4),
            image.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 4),
            image.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -4),
            image.bottomAnchor.constraint(equalTo: label.topAnchor, constant: -4),
            label.heightAnchor.constraint(equalToConstant: 30),
            label.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 2),
            label.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -2),
            label.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -4),
            tagMarker.topAnchor.constraint(equalTo: image.topAnchor, constant: 4),
            tagMarker.trailingAnchor.constraint(equalTo: image.trailingAnchor, constant: -4),
            tagMarker.widthAnchor.constraint(equalToConstant: 11),
            tagMarker.heightAnchor.constraint(equalToConstant: 11)
        ])
        view = container; imageView = image; textField = label
    }
    override func prepareForReuse() {
        super.prepareForReuse(); request?.cancel(); request = nil; representedURL = nil
        imageView?.image = nil; tagMarker.isHidden = true; view.toolTip = nil; isCurrent = false
    }
    override var isSelected: Bool {
        didSet {
            updateSelectionAppearance()
        }
    }
}

final class FittingPreviewImageView: NSImageView {
    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
    }
}

final class PreviewPane: ProSurfaceView {
    let imageView = FittingPreviewImageView()
    let filename = NSTextField(labelWithString: "선택한 사진 없음")
    let detail = NSTextField(wrappingLabelWithString: "")
    let tagMarker = TagMarkerView()
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        let title = NSTextField(labelWithString: "미리보기")
        title.font = .boldSystemFont(ofSize: 12)
        fillColor = ProTheme.panel
        let imageBox = ProSurfaceView(); imageBox.fillColor = ProTheme.canvas; imageBox.cornerRadius = 6
        title.textColor = ProTheme.secondary; filename.textColor = ProTheme.text
        filename.font = .systemFont(ofSize: 12, weight: .medium)
        imageView.imageScaling = .scaleProportionallyUpOrDown
        filename.alignment = .center; filename.maximumNumberOfLines = 2; filename.lineBreakMode = .byWordWrapping
        filename.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        detail.alignment = .center; detail.textColor = ProTheme.secondary; detail.font = .systemFont(ofSize: 11)
        detail.maximumNumberOfLines = 3
        detail.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for view in [title, imageBox, filename, detail] { view.translatesAutoresizingMaskIntoConstraints = false; addSubview(view) }
        for view in [imageView, tagMarker] { view.translatesAutoresizingMaskIntoConstraints = false; imageBox.addSubview(view) }
        NSLayoutConstraint.activate([
            title.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            title.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            imageBox.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 8),
            imageBox.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            imageBox.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            imageBox.bottomAnchor.constraint(equalTo: filename.topAnchor, constant: -10),
            filename.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            filename.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            filename.bottomAnchor.constraint(equalTo: detail.topAnchor, constant: -6),
            detail.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            detail.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            detail.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),
            detail.heightAnchor.constraint(greaterThanOrEqualToConstant: 32),
            imageView.leadingAnchor.constraint(equalTo: imageBox.leadingAnchor, constant: 6),
            imageView.trailingAnchor.constraint(equalTo: imageBox.trailingAnchor, constant: -6),
            imageView.topAnchor.constraint(equalTo: imageBox.topAnchor, constant: 6),
            imageView.bottomAnchor.constraint(equalTo: imageBox.bottomAnchor, constant: -6),
            tagMarker.trailingAnchor.constraint(equalTo: imageBox.trailingAnchor, constant: -10),
            tagMarker.topAnchor.constraint(equalTo: imageBox.topAnchor, constant: 10),
            tagMarker.widthAnchor.constraint(equalToConstant: 12),
            tagMarker.heightAnchor.constraint(equalToConstant: 12)
        ])
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    func clear() {
        imageView.image = nil; filename.stringValue = "선택한 사진 없음"
        filename.toolTip = nil; detail.stringValue = ""; detail.toolTip = nil; tagMarker.isHidden = true
    }
    func select(_ photo: Photo) {
        filename.stringValue = photo.url.lastPathComponent
        filename.toolTip = photo.url.path; detail.stringValue = "불러오는 중…"; detail.toolTip = nil
    }
    func display(_ decoded: DecodedImage) {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1
        imageView.imageScaling = decoded.raw ? .scaleProportionallyDown : .scaleProportionallyUpOrDown
        let pointSize = decoded.raw ? NSSize(width: CGFloat(decoded.image.width) / scale, height: CGFloat(decoded.image.height) / scale) : .zero
        imageView.image = NSImage(cgImage: decoded.image, size: pointSize)
        detail.toolTip = decoded.qualityDescription
        let size = decoded.sourceSize.width > 0 ? decoded.sourceSize : CGSize(width: decoded.image.width, height: decoded.image.height)
        detail.stringValue = "\(Int(size.width)) × \(Int(size.height)) · \(decoded.raw ? "ARW 내장 JPEG" : "JPEG")"
    }
}

final class BrowserController: NSWindowController, NSCollectionViewDataSource, NSCollectionViewDelegate, NSWindowDelegate, NSSplitViewDelegate, NSMenuItemValidation {
    private let pipeline: ImagePipeline
    private let thumbnails = ImagePipeline(cacheLimit: 96 * 1024 * 1024)
    private let tree = FolderTree()
    private let grid = PhotoCollectionView()
    private let preview = PreviewPane()
    private let columns = NSSplitView()
    private var arrangingColumns = false
    private var folderWidth: NSLayoutConstraint?
    private var previewWidth: NSLayoutConstraint?
    private var preferredFolderWidth: CGFloat?
    private var preferredPreviewWidth: CGFloat?
    private let photoActions = NSStackView()
    private let showButton = NSButton(title: "크게 보기", target: nil, action: nil)
    private let tagButton = NSButton(title: "태그", target: nil, action: nil)
    private let renameButton = NSButton(title: "일괄 이름 변경", target: nil, action: nil)
    private let renameEngine: BatchRenameEngine
    private var renameWindow: BatchRenameWindow?
    private var preparingRename = false
    private var renameBusy = false
    private let copyEngine = FileCopyEngine()
    private var copyCancellation: FileCopyCancellation?
    private var copyProgress: CopyProgressController?
    private var copyActive: Bool { copyCancellation != nil }

    private var renamePreparation: Operation?
    private var pendingExit: (() -> Void)?
    private var folderLoading = false
    private var fileManagementActive: Bool { preparingRename || renameWindow != nil || confirmingTrash || bulkTrashActive }
    private let trashButton = NSButton(title: "휴지통", target: nil, action: nil)
    private let taggedOnlyButton = NSButton(checkboxWithTitle: "태그된 사진만 보기", target: nil, action: nil)
    private var allEntries: [BrowserEntry] = []
    private let customSortStore: CustomSortStore
    private var customFolder: CustomSortFolder?
    private var customNames: [String]?
    private var customStorageError: String?
    private var customActiveByFolder: [String: Bool] = [:]
    private var standardSort = PhotoSortOrder()
    private var orderUndo: (names: [String]?, sort: PhotoSortOrder)?
    private var orderDrag: (folder: UUID, sort: UUID, names: Set<String>)?
    private var reorderedThumbnails: [URL: NSImage] = [:]
    private let resetCustomSortButton = NSButton(title: "순서 초기화", target: nil, action: nil)
    private var sortOrder = PhotoSortOrder()
    private var appliedSortOrder = PhotoSortOrder()
    private let sortMetadata = PhotoSortMetadata()
    private var sortRequest: Operation?
    private var sortGeneration = UUID()
    private(set) var sorting = false
    private var sortButtons: [NSButton] = []
    private let status = NSTextField(labelWithString: "폴더를 선택하세요")
    private let up = NSButton(title: "상위 폴더", target: nil, action: nil)
    private let tagStore: TagStore
    private let trashService: PhotoTrash
    private var taggedPaths: Set<String> = []
    private var tagStorageError: String?
    private var tagsLoaded = false
    private var finishingTagWrites = false
    private var list = PhotoList()
    private var entries: [BrowserEntry] = []
    private var selectedURL: URL?
    private(set) var selectedPhotoIDs: Set<String> = []
    private var selectedOtherIDs: Set<String> = []
    private var selectionAnchorID: String?
    private var selectionPaths: Set<IndexPath> = []
    private var photoIndexByID: [String: IndexPath] = [:]
    private var photoIDByItem: [String?] = []
    private var applyingGridInput = false
    private var confirmingTrash = false
    private var bulkTrashActive = false
    private var lease: FolderLease?
    private var currentFolder: URL?
    private var generation = UUID()
    private var imageGeneration = UUID()
    private var viewer: ViewerController?
    private var displayed: DecodedImage?
    private var loading = false
    private var navigationDirection = 1
    private var previousPhotoIndex: Int?
    private(set) var navigationSamples: [[String: Double]] = []
    private var previewError: String?
    private var actionMessage: String?
    private var isTrashing = false
    private var syncingSelection = false
    private var request: Operation?
    private var volumeObserver: NSObjectProtocol?
    private var screenObserver: NSObjectProtocol?
    private let logger = Logger(subsystem: "dev.photoselect", category: "navigation")

    init(tagStore: TagStore = TagStore(), trashService: PhotoTrash = PhotoTrash(),
         initialFolder: URL? = FileManager.default.homeDirectoryForCurrentUser, pipeline: ImagePipeline = ImagePipeline(foregroundConcurrency: 1), renameEngine: BatchRenameEngine = BatchRenameEngine(),
         customSortStore: CustomSortStore = CustomSortStore()) {
        self.pipeline = pipeline; self.renameEngine = renameEngine; self.customSortStore = customSortStore
        self.tagStore = tagStore; self.trashService = trashService
        let available = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 800),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = AppBranding.displayName
        window.minSize = WindowLayout.minimumSize(in: available, kind: .browser)
        window.maxSize = available.size
        window.setFrame(WindowLayout.initialFrame(in: available, kind: .browser), display: false)
        super.init(window: window)
        let content = ProSurfaceView()
        content.fillColor = ProTheme.background; window.contentView = content
        // Pin the root to the window's actual content area. Its frame alone
        // can remain at the previous size after an Auto Layout window grows.
        if let guide = window.contentLayoutGuide as? NSLayoutGuide {
            content.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                content.leadingAnchor.constraint(equalTo: guide.leadingAnchor),
                content.trailingAnchor.constraint(equalTo: guide.trailingAnchor),
                content.topAnchor.constraint(equalTo: guide.topAnchor),
                content.bottomAnchor.constraint(equalTo: guide.bottomAnchor)
            ])
        }
        window.backgroundColor = ProTheme.background
        status.translatesAutoresizingMaskIntoConstraints = false; content.addSubview(status)
        let credit = NSTextField(labelWithString: "Made with Seoa ♡")
        credit.identifier = NSUserInterfaceItemIdentifier("PhotoBrowserCredit")
        credit.font = .systemFont(ofSize: 11)
        credit.textColor = ProTheme.accent
        credit.alignment = .right
        credit.setContentCompressionResistancePriority(.required, for: .horizontal)
        credit.setContentHuggingPriority(.required, for: .horizontal)
        credit.translatesAutoresizingMaskIntoConstraints = false; content.addSubview(credit)
        let open = NSButton(title: "폴더 열기…", target: self, action: #selector(openFolder))
        up.target = self; up.action = #selector(parentFolder); up.isEnabled = false
        let refresh = NSButton(title: "새로고침", target: self, action: #selector(refreshFolder))
        for (button, symbol) in [(open, "folder.badge.plus"), (up, "arrow.up"), (refresh, "arrow.clockwise")] {
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: button.title)
            button.imagePosition = .imageOnly; button.toolTip = button.title
            button.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 14, weight: .regular)
            button.setAccessibilityLabel(button.title)
            button.bezelStyle = .texturedRounded; button.controlSize = .regular
            button.widthAnchor.constraint(equalToConstant: 44).isActive = true
        }
        for (button, symbol, action) in [(showButton, "arrow.up.left.and.arrow.down.right", #selector(openSelectedPhoto)),
                                          (tagButton, "tag", #selector(toggleTagFromMenu)),
                                          (trashButton, "trash", #selector(trashFromMenu))] {
            button.target = self; button.action = action; button.bezelStyle = .texturedRounded
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: button.title)
            button.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 14, weight: .regular)
            button.imagePosition = .imageOnly; button.toolTip = button.title; button.setAccessibilityLabel(button.title)
            button.widthAnchor.constraint(equalToConstant: 44).isActive = true; button.isEnabled = false
            photoActions.addArrangedSubview(button)
        }
        photoActions.spacing = 8
        renameButton.target = self; renameButton.action = #selector(openBatchRename)
        renameButton.identifier = NSUserInterfaceItemIdentifier("BatchRename")
        renameButton.bezelStyle = .texturedRounded; renameButton.font = .systemFont(ofSize: 11)
        renameButton.widthAnchor.constraint(equalToConstant: 120).isActive = true
        let bar = NSStackView(views: [open, up, refresh, renameButton, NSView(), photoActions]); bar.spacing = 8
        bar.orientation = .horizontal; bar.alignment = .centerY; bar.distribution = .fill
        bar.identifier = NSUserInterfaceItemIdentifier("PhotoBrowserToolbar")
        let split = columns; split.isVertical = true; split.dividerStyle = .thin
        split.identifier = NSUserInterfaceItemIdentifier("PhotoBrowserColumns")
        let folderScroll = NSScrollView(); folderScroll.hasVerticalScroller = true; folderScroll.documentView = tree.view
        folderScroll.drawsBackground = false
        let layout = NSCollectionViewFlowLayout(); layout.itemSize = NSSize(width: 164, height: 154)
        layout.sectionInset = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        layout.minimumInteritemSpacing = 8; layout.minimumLineSpacing = 8
        grid.collectionViewLayout = layout; grid.dataSource = self; grid.delegate = self
        grid.autoresizingMask = [.width]
        grid.backgroundColors = [ProTheme.canvas]
        grid.isSelectable = true; grid.allowsMultipleSelection = true
        grid.register(ThumbnailItem.self, forItemWithIdentifier: NSUserInterfaceItemIdentifier("thumbnail"))
        let doubleClick = NSClickGestureRecognizer(target: self, action: #selector(openPhoto(_:)))
        doubleClick.numberOfClicksRequired = 2; grid.addGestureRecognizer(doubleClick)
        grid.openCurrent = { [weak self] in self?.openSelectedPhoto() }
        grid.trashCurrent = { [weak self] in self?.trashBrowserSelection() }
        grid.clearSelection = { [weak self] in self?.selectionAnchorID = nil; self?.setGridSelection([], updatePreview: false) }
        grid.marqueeChanged = { [weak self] paths, finished in
            guard let self else { return }
            self.setGridSelection(paths, updatePreview: finished, focus: self.grid.isMarqueeTracking ? nil : self.grid.interactionPath)
        }
        grid.clickSelection = { [weak self] clicked, modifiers in
            guard let self, !self.fileManagementActive else { return [] }
            if !modifiers.contains(.shift) {
                self.selectionAnchorID = self.entries[clicked.item].selectionID
                return modifiers.contains(.command) ? self.selectionPaths.symmetricDifference([clicked]) : [clicked]
            }
            let anchor = self.selectionAnchorID.flatMap { self.photoIndexByID[$0] } ?? clicked
            if self.selectionAnchorID == nil { self.selectionAnchorID = self.entries[clicked.item].selectionID }
            let range = Set((min(anchor.item, clicked.item)...max(anchor.item, clicked.item)).compactMap { index -> IndexPath? in
                IndexPath(item: index, section: 0)
            })
            return modifiers.contains(.command) ? self.selectionPaths.union(range) : range
        }
        grid.dragURLs = { [weak self] paths in
            guard let self, !self.fileManagementActive, !self.copyActive, !self.isTrashing else { return [] }
            return paths.sorted().compactMap { self.entries.indices.contains($0.item) ? self.entries[$0.item].url : nil }
        }
        grid.startOrderDrag = { [weak self] paths in
            guard let self, !paths.isEmpty,
                  self.grid.interactionPath.map({ self.grid.photoPaths.contains($0) }) == true else { return false }
            if self.canChangeCustomOrder, paths.isSubset(of: self.grid.photoPaths) {
                self.orderDrag = (self.generation, self.sortGeneration, Set(paths.map { self.entries[$0.item].url.lastPathComponent }))
            }
            return true
        }
        grid.orderDragSource.ended = { [weak self] in self?.orderDrag = nil; self?.grid.clearOrderDrop() }
        grid.undoOrder = { [weak self] in self?.undoCustomSort() ?? false }
        grid.copyAction = { [weak self] in self?.copyFiles(nil) }
        grid.pasteAction = { [weak self] in self?.pasteFiles(nil) }
        grid.registerForDraggedTypes([.fileURL])
        tree.onDrop = { [weak self] urls, target, targetLease in self?.beginCopy(urls, to: target, retaining: targetLease) ?? false }
        tree.canDrop = { [weak self] target in
            guard let self else { return false }
            return self.canBeginCopy && target.isDirectory
        }
        tree.dropHint = { [weak self] url in self?.setStatus("복사 대상: " + url.path) }
        grid.toggleTag = { [weak self] in self?.toggleCurrentTag() }
        let photoScroll = NSScrollView(); photoScroll.hasVerticalScroller = true; photoScroll.documentView = grid
        photoScroll.backgroundColor = ProTheme.canvas
        let folderPane = pane(title: "파일 탐색기", content: folderScroll)
        taggedOnlyButton.cell = TagFilterButtonCell(textCell: "태그된 사진만 보기")
        taggedOnlyButton.setButtonType(.switch)
        taggedOnlyButton.target = self; taggedOnlyButton.action = #selector(changeTagFilter)
        taggedOnlyButton.identifier = NSUserInterfaceItemIdentifier("PhotoBrowserTagFilter")
        taggedOnlyButton.font = .systemFont(ofSize: 11, weight: .medium)
        taggedOnlyButton.contentTintColor = ProTheme.accent
        resetCustomSortButton.target = self; resetCustomSortButton.action = #selector(resetCustomSort)
        resetCustomSortButton.controlSize = .small; resetCustomSortButton.bezelStyle = .rounded
        resetCustomSortButton.identifier = NSUserInterfaceItemIdentifier("ResetCustomSort")
        resetCustomSortButton.font = .systemFont(ofSize: 11)
        let customBar = NSStackView(views: [taggedOnlyButton])
        customBar.spacing = 6; customBar.orientation = .horizontal
        let sortBar = NSStackView(); sortBar.spacing = 6; sortBar.orientation = .horizontal
        for (index, criterion) in PhotoSortCriterion.allCases.enumerated() {
            let button = NSButton(title: criterion.title, target: self, action: #selector(changeSort(_:)))
            button.cell = SortButtonCell(textCell: criterion.title); button.setButtonType(.pushOnPushOff)
            button.target = self; button.action = #selector(changeSort(_:))
            button.tag = index; button.bezelStyle = .rounded; button.controlSize = .small
            button.font = .systemFont(ofSize: 11)
            button.identifier = NSUserInterfaceItemIdentifier("PhotoSort-" + criterion.rawValue)
            sortButtons.append(button)
            (criterion == .custom ? customBar : sortBar).addArrangedSubview(button)
        }
        customBar.addArrangedSubview(resetCustomSortButton)
        let photoHeader = NSStackView(views: [customBar, sortBar])
        photoHeader.orientation = .vertical; photoHeader.alignment = .leading; photoHeader.spacing = 6
        updateSortButtons()
        let photoPane = pane(title: "현재 폴더 · 모든 항목", content: photoScroll, filter: photoHeader)
        split.addArrangedSubview(folderPane); split.addArrangedSubview(photoPane); split.addArrangedSubview(preview)
        // setPosition alone is only an initial frame hint. Auto Layout can discard
        // it on the first image/label update, so keep explicit preferred widths.
        let folderWidth = folderPane.widthAnchor.constraint(equalToConstant: 220)
        let previewWidth = preview.widthAnchor.constraint(equalToConstant: 280)
        for constraint in [folderWidth, previewWidth] { constraint.priority = .defaultHigh }
        NSLayoutConstraint.activate([folderWidth, previewWidth])
        self.folderWidth = folderWidth; self.previewWidth = previewWidth
        for view in [bar, split] { view.translatesAutoresizingMaskIntoConstraints = false; content.addSubview(view) }
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: content.topAnchor, constant: 8),
            bar.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            bar.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            bar.heightAnchor.constraint(equalToConstant: 32),
            split.topAnchor.constraint(equalTo: bar.bottomAnchor, constant: 8),
            split.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            split.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            split.bottomAnchor.constraint(equalTo: status.topAnchor, constant: -4),
            status.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            status.trailingAnchor.constraint(equalTo: credit.leadingAnchor, constant: -12),
            credit.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            credit.centerYAnchor.constraint(equalTo: status.centerYAnchor),
            credit.widthAnchor.constraint(equalToConstant: ceil(credit.intrinsicContentSize.width)),
            credit.heightAnchor.constraint(equalToConstant: 16),
            status.heightAnchor.constraint(equalToConstant: 22),
            status.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -4)
        ])
        content.layoutSubtreeIfNeeded()
        split.delegate = self
        arrangeColumns()
        window.delegate = self
        status.font = .systemFont(ofSize: 11); status.identifier = NSUserInterfaceItemIdentifier("PhotoBrowserStatus")
        status.lineBreakMode = .byTruncatingMiddle; status.maximumNumberOfLines = 1; status.textColor = ProTheme.secondary
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        tree.onSelect = { [weak self] node in
            guard let self, !self.fileManagementActive else { return }
            if node.isDirectory { self.loadFolder(node.url, lease: node.lease) }
            else if Photo.accepts(node.url), let index = self.list.photos.firstIndex(where: { $0.url == node.url }) {
                self.showPhoto(index)
            }
        }
        tagStore.load { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let paths):
                self.tagsLoaded = true
                self.taggedPaths = paths
                if self.taggedOnlyButton.state == .on { self.applyTagFilter() }
                else { self.updateBadges() }
            case .failure(let error):
                self.tagStorageError = error.localizedDescription
                self.setStatus("태그 읽기 실패: \(error.localizedDescription)", error: true)
            }
        }
        volumeObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didUnmountNotification,
            object: nil, queue: .main) { [weak self] notification in
                guard let self else { return }
                if let volume = notification.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL {
                    guard let folder = self.currentFolder else { return }
                    let root = TagStore.key(volume.resolvingSymlinksInPath())
                    let path = TagStore.key(folder.resolvingSymlinksInPath())
                    let prefix = root.hasSuffix("/") ? root : root + "/"
                    // An unrelated removable disk must not cancel this folder's
                    // decode or blank a visible image. Missing provenance still
                    // takes the existing conservative invalidation path.
                    guard path == root || path.hasPrefix(prefix) else { return }
                }
                self.pipeline.clear(); self.thumbnails.clear(); self.tree.refresh(all: true)
                self.sortRequest?.cancel(); self.sortGeneration = UUID(); self.sorting = false; self.folderLoading = false
                self.renamePreparation?.cancel(); self.sortMetadata.clear()
                if !self.renameBusy { self.preparingRename = false; self.renameWindow?.invalidatePreviewForDeviceChange() }
                self.generation = UUID(); self.imageGeneration = UUID(); self.displayed = nil
                self.customFolder = nil; self.customNames = nil; self.orderUndo = nil; self.orderDrag = nil
                self.grid.clearOrderDrop(); self.updateSortButtons()
                self.previewError = "저장장치 변경 감지 — 새로고침하거나 폴더를 다시 선택하세요"
                self.viewer?.canvas.decoded = nil; self.preview.clear()
                self.viewer?.hud.stringValue = "저장장치 변경 감지 — Esc로 돌아가 폴더를 다시 선택하세요"
                self.setStatus("저장장치 변경 감지 — 새로고침하거나 폴더를 다시 선택하세요", error: true)
                self.updateBadges()
            }
        screenObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main) { [weak self] _ in self?.fitToCurrentScreen() }
        if let initialFolder { tree.select(initialFolder) }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    deinit {
        if let volumeObserver { NSWorkspace.shared.notificationCenter.removeObserver(volumeObserver) }
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
    }

    private func arrangeColumns() {
        guard !arrangingColumns, columns.arrangedSubviews.count == 3, columns.bounds.width > 0 else { return }
        arrangingColumns = true
        defer { arrangingColumns = false }
        let sizes = WindowLayout.columns(for: columns.bounds.width, divider: columns.dividerThickness, preferredFolders: preferredFolderWidth, preferredPreview: preferredPreviewWidth)
        folderWidth?.constant = sizes.folders; previewWidth?.constant = sizes.preview
        columns.setPosition(sizes.folders, ofDividerAt: 0)
        columns.setPosition(columns.bounds.width - sizes.preview - columns.dividerThickness, ofDividerAt: 1)
        columns.layoutSubtreeIfNeeded()
    }
    func windowDidResize(_ notification: Notification) {
        // The theme frame owns the content layout guide. Lay it out first so
        // the panes use the new content size, including when growing a window.
        window?.contentView?.superview?.layoutSubtreeIfNeeded()
        window?.contentView?.layoutSubtreeIfNeeded()
        arrangeColumns()
    }
    func windowDidChangeScreen(_ notification: Notification) { fitToCurrentScreen() }
    func windowDidChangeBackingProperties(_ notification: Notification) {
        fitToCurrentScreen()
        if let displayed { preview.display(displayed) }
    }
    private func fitToCurrentScreen() {
        guard let window, let screen = window.screen ?? NSScreen.main else { return }
        window.minSize = WindowLayout.minimumSize(in: screen.visibleFrame, kind: .browser)
        window.maxSize = screen.visibleFrame.size
        let fitted = WindowLayout.fittedFrame(window.frame, in: screen.visibleFrame, kind: .browser)
        if window.frame != fitted { window.setFrame(fitted, display: true) }
        window.contentView?.layoutSubtreeIfNeeded(); arrangeColumns()
    }
    func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposedMinimumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        if arrangingColumns { return proposedMinimumPosition }
        let width = max(0, splitView.bounds.width - splitView.dividerThickness * 2)
        if dividerIndex == 0 { return max(proposedMinimumPosition, min(144, width * 0.22)) }
        return max(proposedMinimumPosition, splitView.arrangedSubviews[0].frame.maxX + splitView.dividerThickness + min(300, width * 0.5))
    }
    func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposedMaximumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        if arrangingColumns { return proposedMaximumPosition }
        let width = max(0, splitView.bounds.width - splitView.dividerThickness * 2)
        if dividerIndex == 1 {
            return min(proposedMaximumPosition, splitView.bounds.width - min(168, width * 0.24) - splitView.dividerThickness)
        }
        return min(proposedMaximumPosition, splitView.arrangedSubviews[1].frame.maxX - min(300, width * 0.5) - splitView.dividerThickness)
    }
    func splitView(_ splitView: NSSplitView, constrainSplitPosition proposedPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        if !arrangingColumns {
            if dividerIndex == 0 {
                preferredFolderWidth = proposedPosition; folderWidth?.constant = proposedPosition
            } else {
                preferredPreviewWidth = splitView.bounds.width - proposedPosition - splitView.dividerThickness
                previewWidth?.constant = preferredPreviewWidth ?? 280
            }
        }
        return proposedPosition
    }

    private func pane(title: String, content: NSView, filter: NSView? = nil) -> NSView {
        let box = ProSurfaceView(); box.fillColor = ProTheme.panel; let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 11, weight: .semibold); label.textColor = ProTheme.secondary
        for view in [label, content] { view.translatesAutoresizingMaskIntoConstraints = false; box.addSubview(view) }
        if let filter {
            filter.translatesAutoresizingMaskIntoConstraints = false; box.addSubview(filter)
            NSLayoutConstraint.activate([
                filter.topAnchor.constraint(equalTo: label.bottomAnchor, constant: 6),
                filter.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 10),
                filter.trailingAnchor.constraint(lessThanOrEqualTo: box.trailingAnchor, constant: -10)
            ])
        }
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: box.topAnchor, constant: 8),
            label.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 10),
            content.topAnchor.constraint(equalTo: filter?.bottomAnchor ?? label.bottomAnchor, constant: 8),
            content.leadingAnchor.constraint(equalTo: box.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: box.trailingAnchor),
            content.bottomAnchor.constraint(equalTo: box.bottomAnchor)
        ])
        return box
    }
    private func setStatus(_ message: String, error: Bool = false) {
        let sortSuffix = customStorageError != nil && !message.contains("사용자 정의 순서 저장소 오류") ? " · 사용자 정의 순서 저장소 오류" : ""
        let suffix = tagStorageError != nil && !message.contains("태그") ? " · 태그 저장소 오류" : ""
        let summary = currentFolder.map { "\($0.path) — \(entries.count)개 항목 · \(list.photos.count)장 사진" }
        let visible = summary.flatMap { message.contains(currentFolder?.path ?? "") ? nil : $0 + " · " } ?? ""
        status.stringValue = visible + message + suffix + sortSuffix
        status.setAccessibilityLabel(status.stringValue)
        status.toolTip = visible + message + (tagStorageError.map { "\n태그: " + $0 } ?? "") + (customStorageError.map { "\n사용자 정의 정렬: " + $0 } ?? "")
        status.textColor = error || tagStorageError != nil || customStorageError != nil ? .systemRed : ProTheme.secondary
    }
    @objc func toggleHiddenFiles(_ sender: NSMenuItem) {
        tree.showHidden.toggle(); sender.state = tree.showHidden ? .on : .off
        if let currentFolder, let lease { loadFolder(currentFolder, lease: lease) }
    }
    @objc func changeClickZoom(_ sender: NSMenuItem) {
        ClickZoomPreference.save(sender.tag)
        viewer?.canvas.needsDisplay = true
        updateHUD()
    }
    @objc func changeAppearance(_ sender: NSMenuItem) {
        UserDefaults.standard.set(sender.tag, forKey: "appearancePreference")
        NSApp.appearance = sender.tag == 1 ? NSAppearance(named: .aqua) : sender.tag == 2 ? NSAppearance(named: .darkAqua) : nil
    }
    private var finderSelection: URL?

    func openFinderFile(_ url: URL) {
        guard !fileManagementActive, !isTrashing, !finishingTagWrites else {
            setStatus("파일 작업이 끝난 뒤 Finder에서 다시 열어 주세요.", error: true)
            return
        }
        guard url.isFileURL, url.pathExtension.lowercased() == "arw" else { return }
        taggedOnlyButton.state = .off
        if url.lastPathComponent.hasPrefix(".") { tree.showHidden = true }
        if currentFolder.map(TagStore.key) == TagStore.key(url.deletingLastPathComponent()), !folderLoading,
           let index = allEntries.firstIndex(where: { TagStore.key($0.url) == TagStore.key(url) }) {
            selectedURL = allEntries[index].url
            selectedPhotoIDs = [allEntries[index].selectionID]
            applyTagFilter()
            if let index = list.selectedIndex { showPhoto(index) }
            return
        }
        finderSelection = url
        let fileLease = FolderLease(url)
        tree.select(url.deletingLastPathComponent(),
                    lease: FolderLease(url.deletingLastPathComponent(), retaining: fileLease), renewAccess: true)
    }

    private func authorizeFinderFolder(for file: URL) {
        guard let window else { return }
        let token = generation
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = file.deletingLastPathComponent()
        panel.message = "선택한 ARW의 상위 폴더에 접근하려면 해당 폴더를 선택해 주세요."
        panel.beginSheetModal(for: window) { [weak self] response in
            guard let self, self.generation == token, response == .OK, let folder = panel.url else { return }
            guard TagStore.key(folder) == TagStore.key(file.deletingLastPathComponent()) else {
                self.setStatus("ARW 파일이 들어 있는 상위 폴더를 선택해 주세요.", error: true)
                return
            }
            self.finderSelection = file
            self.tree.select(folder, lease: FolderLease(folder), renewAccess: true)
        }
    }

    @objc func openFolder() {
        guard !fileManagementActive else { return }
        let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = currentFolder
        guard panel.runModal() == .OK, let url = panel.url else { return }
        tree.select(url, lease: FolderLease(url), renewAccess: true)
        window?.makeFirstResponder(grid)
    }
    @objc func refreshFolder() {
        guard !fileManagementActive else { return }
        tree.refresh()
        if let currentFolder, let lease { loadFolder(currentFolder, lease: lease) }
    }
    @objc func parentFolder() {
        guard !fileManagementActive, let currentFolder, let lease, currentFolder != lease.url else { return }
        tree.select(currentFolder.deletingLastPathComponent(), lease: lease)
    }
    @objc func openSelectedPhoto() {
        guard !fileManagementActive, let entry = entries.first(where: { $0.url == selectedURL }) else { return }
        if entry.isDirectory, let lease { tree.select(entry.url, lease: lease) }
        else if let index = list.selectedIndex { openViewer(at: index) }
    }
    @objc func previousPhoto() {
        if let index = list.selectedIndex { showPhoto(index - 1) }
    }
    @objc func nextPhoto() {
        if let index = list.selectedIndex { showPhoto(index + 1) }
    }
    @objc func toggleTagFromMenu() {
        guard acceptsPhotoMenuEvent() else { return }
        toggleCurrentTag()
    }
    @objc func trashFromMenu() {
        guard acceptsPhotoMenuEvent() else { return }
        if NSApp.keyWindow === viewer?.window { trashCurrentPhoto() }
        else { trashBrowserSelection() }
    }
    private func acceptsPhotoMenuEvent() -> Bool {
        guard let event = NSApp.currentEvent, event.type == .keyDown else { return true }
        guard !event.isARepeat else { return false }
        // Menu key equivalents must retain the existing grid/viewer focus rule.
        let responder = NSApp.keyWindow?.firstResponder
        return responder === grid || (viewer.map { responder === $0.canvas } ?? false)
    }
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard !finishingTagWrites, !fileManagementActive, NSApp.modalWindow == nil else { return false }
        switch menuItem.action {
        case #selector(changeClickZoom(_:)):
            menuItem.state = menuItem.tag == ClickZoomPreference.percent() ? .on : .off
            return true
        case #selector(changeAppearance(_:)):
            let saved = UserDefaults.standard.object(forKey: "appearancePreference") as? Int ?? 2
            menuItem.state = menuItem.tag == saved ? .on : .off
            return true
        case #selector(toggleHiddenFiles(_:)):
            menuItem.state = tree.showHidden ? .on : .off; return true
        case #selector(copyFiles(_:)): return canBeginCopy && !copySelection.isEmpty && NSApp.keyWindow === window
        case #selector(pasteFiles(_:)): return canBeginCopy && currentFolder != nil && FileClipboard.containsFiles(.general) && NSApp.keyWindow === window
        case #selector(openFolder): return true
        case #selector(parentFolder): return up.isEnabled
        case #selector(refreshFolder): return currentFolder != nil
        case #selector(previousPhoto): return (list.selectedIndex ?? 0) > 0
        case #selector(nextPhoto): return list.selectedIndex.map { $0 + 1 < list.photos.count } ?? false
        case #selector(trashFromMenu): return !copyActive && (NSApp.keyWindow === viewer?.window ? list.selectedPhoto != nil : !selectedPhotoIDs.isEmpty) && !isTrashing
        case #selector(openSelectedPhoto): return selectedURL != nil && (list.selectedPhoto != nil || entries.contains { $0.url == selectedURL && $0.isDirectory })
        case #selector(toggleTagFromMenu): return list.selectedPhoto != nil
        default: return false
        }
    }
    func finishPendingTagWrites(completion: @escaping () -> Void) {
        finishingTagWrites = true
        if renameBusy || bulkTrashActive || copyActive { copyCancellation?.cancel(); pendingExit = completion; updateBadges(); return }
        renamePreparation?.cancel()
        imageGeneration = UUID(); pipeline.clear(); thumbnails.clear()
        sortRequest?.cancel(); sortGeneration = UUID()
        request?.cancel()
        customSortStore.finish { [tagStore] in tagStore.finishPendingWrites(completion: completion) }
    }
    private func loadFolder(_ url: URL, lease: FolderLease, preserving: URL? = nil, preserveImages: Bool = false) {
        if currentFolder.map(TagStore.key) != TagStore.key(url) { selectedPhotoIDs = []; selectedOtherIDs = []; selectionAnchorID = nil }
        let requestedFile = finderSelection
        finderSelection = nil
        let preserving = requestedFile ?? preserving
        generation = UUID(); let token = generation
        previousPhotoIndex = nil; loading = false
        sortRequest?.cancel(); sortGeneration = UUID(); sorting = false
        folderLoading = true
        orderUndo = nil; orderDrag = nil; grid.clearOrderDrop()
        customFolder = nil; customNames = nil; customStorageError = nil; reorderedThumbnails.removeAll()
        imageGeneration = UUID(); allEntries = []; entries = []; selectedURL = nil; list.replace(with: [])
        if preserveImages { pipeline.suspendForFileChanges(); thumbnails.suspendForFileChanges() }
        else { pipeline.clear(); thumbnails.clear() }
        viewer?.close(); displayed = nil; previewError = nil; preview.clear()
        self.lease = lease; currentFolder = url; actionMessage = nil
        updateBadges()
        up.isEnabled = url != lease.url
        synchronizeGrid(reload: true)
        setStatus("읽는 중: \(url.path)")
        let showHidden = tree.showHidden
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let result = Result {
                try withExtendedLifetime(lease) {
                    let entries = try BrowserEntry.read(url, showHidden: showHidden)
                    let folder = CustomSortFolder.read(url)
                    let saved = Result { try folder.flatMap {
                        try self.customSortStore.restore($0, entries: entries, includesHidden: showHidden, update: true) {
                            try !self.renameEngine.pending(in: url).isEmpty
                        }
                    } }
                    return (entries, folder, saved)
                }
            }
            DispatchQueue.main.async {
                guard self.generation == token else { return }
                switch result {
                case .success(let (urls, folder, saved)):
                    self.folderLoading = false; self.allEntries = urls
                    self.customFolder = folder
                    switch saved {
                    case .success(let names): self.customNames = names
                    case .failure(let error): self.customSortError(error)
                    }
                    let activate = folder.map { self.customActiveByFolder[$0.key] ?? true } ?? false
                    self.sortOrder = self.customNames != nil && activate ? PhotoSortOrder(criterion: .custom) : self.standardSort
                    self.updateSortButtons()
                    self.selectedURL = urls.first { TagStore.key($0.url) == preserving.map(TagStore.key) }?.url
                    if requestedFile != nil, let entry = urls.first(where: { $0.url == self.selectedURL && $0.isPhoto }) {
                        self.selectedPhotoIDs = [entry.selectionID]
                    }
                    self.applyCurrentSort()
                case .failure(let error):
                    self.folderLoading = false; self.updateBadges()
                    let message = FolderReader.errorMessage(for: error)
                    self.setStatus("폴더 읽기 실패: \(message)", error: true)
                    self.preview.detail.stringValue = message
                    let code = error as NSError
                    if let requestedFile,
                       (code.domain == NSCocoaErrorDomain && code.code == CocoaError.Code.fileReadNoPermission.rawValue) ||
                       (code.domain == NSPOSIXErrorDomain && [1, 13].contains(code.code)) {
                        self.authorizeFinderFolder(for: requestedFile)
                    }
                }
            }
        }
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool { !fileManagementActive && !isTrashing && !copyActive }
    @objc func openBatchRename() {
        guard !fileManagementActive, !copyActive, !sorting, !isTrashing, !finishingTagWrites, let folder = currentFolder, let lease else { return }
        preparingRename = true; updateBadges(); let token = generation
        let order = appliedSortOrder, volume = BatchRenameEngine.volume(folder).0
        let savedFolder = customFolder
        let selectedIDs = selectedPhotoIDs
        setStatus("현재 폴더의 전체 사진 미리보기 준비 중…")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let result = Result { () -> (URL?, [BrowserEntry], Set<String>, PhotoSortOrder) in
                let pending = try self.renameEngine.pending(in: folder).first
                if let pending { return (pending, [], [], order) }
                let entries = try BrowserEntry.read(folder, showHidden: true)
                var verifiedOrder = order
                if order.criterion == .custom {
                    guard let savedFolder, CustomSortFolder.read(folder)?.key == savedFolder.key,
                          let names = try self.customSortStore.restore(savedFolder, entries: entries, includesHidden: true, update: false) else {
                        throw RenameProblem(message: "저장된 사용자 정의 순서를 확인할 수 없습니다. 폴더를 새로고침하세요.")
                    }
                    verifiedOrder.customNames = names
                }
                return (nil, entries, Set(try FileManager.default.contentsOfDirectory(atPath: folder.path)), verifiedOrder)
            }
            DispatchQueue.main.async {
                guard self.generation == token, !self.finishingTagWrites else { self.preparingRename = false; self.updateBadges(); return }
                switch result {
                case .failure(let error): self.preparingRename = false; self.updateBadges(); self.batchError(error.localizedDescription)
                case .success(let value):
                    if let journal = value.0 {
                        self.preparingRename = false
                        self.presentRename(folder: folder, photos: [], names: [], orderTitle: order.title, lease: lease, volume: volume, recovery: journal, selectedIDs: [])
                    } else {
                        self.renamePreparation = self.sortMetadata.prepare(value.1.filter(RenamePlan.isTargetPhoto), order: value.3, lease: lease) { [weak self] sorted in
                            guard let self, self.generation == token, !self.finishingTagWrites else { return }
                            self.preparingRename = false
                            let photos = sorted.filter(RenamePlan.isTargetPhoto)
                            let available = Set(photos.map(\.selectionID))
                            guard selectedIDs.isSubset(of: available) else {
                                self.updateBadges()
                                self.batchError("선택한 파일이 이동·교체되었거나 이름 변경 대상에서 제외됐습니다. 새로고침하고 다시 선택해 주세요.")
                                return
                            }
                            guard !photos.isEmpty else { self.updateBadges(); self.batchError("현재 폴더에 변경할 사진이 없습니다."); return }
                            self.presentRename(folder: folder, photos: photos, names: value.2, orderTitle: order.title, lease: lease, volume: volume, recovery: nil, selectedIDs: selectedIDs)
                        }
                    }
                }
            }
        }
    }
    private func batchError(_ message: String) {
        setStatus(message, error: true)
        let alert = NSAlert(); alert.messageText = "일괄 이름 변경"; alert.informativeText = message
        alert.addButton(withTitle: "확인")
        if let window { alert.beginSheetModal(for: window) }
    }
    private func presentRename(folder: URL, photos: [BrowserEntry], names: Set<String>, orderTitle: String, lease: FolderLease, volume: String?, recovery: URL?, selectedIDs: Set<String>) {
        let controller = BatchRenameWindow(folder: folder, photos: photos, existingNames: names, orderTitle: orderTitle, engine: renameEngine, tags: tagStore, lease: lease, sourceVolumeUUID: volume, recoveryURL: recovery, selectedIDs: selectedIDs)
        renameWindow = controller; updateBadges()
        controller.onBusy = { [weak self] in
            guard let self else { return }
            self.renameBusy = true; self.viewer?.close(); self.imageGeneration = UUID(); self.request?.cancel()
            self.pipeline.suspendForFileChanges(); self.thumbnails.suspendForFileChanges(); self.updateBadges()
        }
        controller.onComplete = { [weak self] result in
            guard let self else { return }
            self.renameBusy = false
            if let paths = result.taggedPaths { self.taggedPaths = paths }
            if let customFolder = self.customFolder {
                self.customSortStore.remap(result.mapping, folder: customFolder, lease: lease) { [weak self] error in
                    if let error { self?.customSortError(error) }
                }
            }
            if let pending = self.pendingExit { self.pendingExit = nil; self.finishPendingTagWrites(completion: pending); return }
            let selected = self.selectedURL.flatMap { old in result.mapping.first { TagStore.key($0.key) == TagStore.key(old) }?.value ?? old }
            let renamedURLs = Dictionary(uniqueKeysWithValues: result.mapping.map { (TagStore.key($0.key), $0.value) })
            self.selectedPhotoIDs = Set(self.allEntries.filter { self.selectedPhotoIDs.contains($0.selectionID) }.map { entry in
                let newURL = renamedURLs[TagStore.key(entry.url)] ?? entry.url
                return BrowserEntry(url: newURL, isDirectory: entry.isDirectory, snapshot: entry.snapshot).selectionID
            })
            self.pipeline.remapFiles(result.mapping); self.thumbnails.remapFiles(result.mapping)
            self.sortMetadata.remapFiles(result.mapping)
            self.tree.refresh(url: folder)
            self.loadFolder(folder, lease: lease, preserving: selected, preserveImages: true)
        }
        controller.onClose = { [weak self] in self?.renameWindow = nil; self?.preparingRename = false; self?.updateBadges() }
        if let window, let sheet = controller.window { window.beginSheet(sheet) }
    }
    private func updateSortButtons() {
        for (index, button) in sortButtons.enumerated() {
            let criterion = PhotoSortCriterion.allCases[index]
            let active = sortOrder.criterion == criterion
            button.title = active ? sortOrder.title : criterion.title
            button.contentTintColor = active ? ProTheme.accent : ProTheme.secondary
            button.state = active ? .on : .off
        }
    }
    private var canChangeCustomOrder: Bool {
        customFolder != nil && !folderLoading && !sorting && !fileManagementActive && !isTrashing && !copyActive && !finishingTagWrites
    }

    @objc private func changeSort(_ sender: NSButton) {
        guard !fileManagementActive, !folderLoading else { return }
        let criterion = PhotoSortCriterion.allCases[sender.tag]
        if criterion == .custom {
            guard canChangeCustomOrder else { updateSortButtons(); return }
            if customNames == nil {
                setCustomOrder(CustomPhotoOrder.names(allEntries), undoable: true)
            } else {
                applyCustomOrder()
            }
        } else {
            if sortOrder.criterion == .custom, standardSort.criterion == criterion { sortOrder = standardSort }
            else { sortOrder.choose(criterion); sortOrder.customNames = [] }
            standardSort = sortOrder
            if let folder = customFolder { customActiveByFolder[folder.key] = false }
            updateSortButtons()
            applyCurrentSort()
        }
        window?.makeFirstResponder(grid)
    }

    private func customSortError(_ error: Error) {
        customStorageError = error.localizedDescription
        setStatus("사용자 정의 순서 저장소 오류: " + error.localizedDescription, error: true)
    }

    private func persistCustomOrder() {
        guard let folder = customFolder, let lease else { return }
        let token = generation
        customSortStore.save(customNames, entries: allEntries, folder: folder, lease: lease) { [weak self] error in
            guard let self, self.generation == token else { return }
            if let error { self.customSortError(error) }
            else { self.customStorageError = nil }
        }
    }

    private func setCustomOrder(_ names: [String], undoable: Bool) {
        if undoable { orderUndo = (customNames, appliedSortOrder) }
        customNames = names
        applyCustomOrder()
        persistCustomOrder()
    }

    private func applyCustomOrder() {
        guard let names = customNames else { return }
        sortGeneration = UUID()
        let order = PhotoSortOrder(criterion: .custom, customNames: names)
        sortOrder = order; appliedSortOrder = order
        if let folder = customFolder { customActiveByFolder[folder.key] = true }
        allEntries = order.arrange(allEntries)
        updateSortButtons()
        applyTagFilter(reordering: true)
    }

    @objc private func resetCustomSort() {
        guard canChangeCustomOrder, customNames != nil else { return }
        orderUndo = (customNames, appliedSortOrder)
        customNames = nil
        if let folder = customFolder { customActiveByFolder[folder.key] = false }
        sortOrder = standardSort; updateSortButtons(); persistCustomOrder(); applyCurrentSort()
        window?.makeFirstResponder(grid)
    }

    @discardableResult private func undoCustomSort() -> Bool {
        guard canChangeCustomOrder, let undo = orderUndo else { return false }
        orderUndo = nil; customNames = undo.names
        if undo.sort.criterion == .custom, customNames != nil { applyCustomOrder() }
        else {
            sortOrder = undo.sort; standardSort = undo.sort
            if let folder = customFolder { customActiveByFolder[folder.key] = false }
            updateSortButtons(); applyCurrentSort()
        }
        persistCustomOrder()
        return true
    }

    private func removeFromCustomOrder(_ names: Set<String>) {
        guard customNames != nil, !names.isEmpty else { return }
        customNames?.removeAll { names.contains($0) }
        sortOrder.customNames.removeAll { names.contains($0) }
        appliedSortOrder.customNames.removeAll { names.contains($0) }
        orderUndo = nil
        persistCustomOrder()
    }

    private func applyCurrentSort(restoreScroll: NSPoint? = nil) {
        sortRequest?.cancel(); sortGeneration = UUID(); let token = sortGeneration
        guard let lease else { appliedSortOrder = sortOrder; applyTagFilter(); return }
        if sortOrder.criterion == .custom, let customNames {
            sortOrder.customNames = CustomPhotoOrder.merge(customNames, with: CustomPhotoOrder.names(allEntries))
        }
        sorting = true; updateBadges()
        setStatus(sortOrder.criterion == .captured ? "촬영 시간 분석 중… 목록 순서는 분석 완료 후 한 번에 적용됩니다" : "사진 정렬 중…")
        sortRequest = sortMetadata.prepare(allEntries, order: sortOrder, lease: lease) { [weak self] prepared in
            guard let self, self.sortGeneration == token else { return }
            self.sorting = false; self.appliedSortOrder = self.sortOrder; self.allEntries = prepared; self.applyTagFilter()
            if let restoreScroll, let scroll = self.grid.enclosingScrollView {
                self.grid.layoutSubtreeIfNeeded()
                var rect = scroll.contentView.bounds; rect.origin = restoreScroll
                scroll.contentView.scroll(to: scroll.contentView.constrainBoundsRect(rect).origin)
                scroll.reflectScrolledClipView(scroll.contentView)
            }
        }
    }
    @objc private func changeTagFilter() {
        applyTagFilter()
        window?.makeFirstResponder(grid)
    }
    // Project only the already loaded folder. Never reload files or clear image caches.
    private func applyTagFilter(reordering: Bool = false) {
        reorderedThumbnails.removeAll(keepingCapacity: true)
        if reordering {
            for case let item as ThumbnailItem in grid.visibleItems() {
                if let url = item.representedURL, let image = item.imageView?.image { reorderedThumbnails[url] = image }
            }
        }
        let previousURL = selectedURL
        let previousIndex = list.selectedIndex ?? 0
        entries = taggedOnlyButton.state == .on
            ? allEntries.filter { $0.isPhoto && taggedPaths.contains(TagStore.key($0.url)) }
            : allEntries
        photoIndexByID = [:]; grid.photoPaths = []
        grid.itemPaths = Set(entries.indices.map { IndexPath(item: $0, section: 0) })
        photoIDByItem = entries.map { $0.isPhoto ? $0.selectionID : nil }
        for (index, entry) in entries.enumerated() {
            let path = IndexPath(item: index, section: 0)
            photoIndexByID[entry.selectionID] = path
            if entry.isPhoto { grid.photoPaths.insert(path) }
        }
        selectedOtherIDs.formIntersection(Set(photoIndexByID.keys))
        selectedPhotoIDs.formIntersection(Set(photoIndexByID.keys))
        if let anchor = selectionAnchorID, photoIndexByID[anchor] == nil { selectionAnchorID = nil }
        selectionPaths = Set(selectedPhotoIDs.union(selectedOtherIDs).compactMap { photoIndexByID[$0] })
        list.replace(with: entries.filter(\.isPhoto).map { Photo(url: $0.url) })
        if list.photos.isEmpty { viewer?.close() }
        if let index = list.photos.firstIndex(where: { $0.url == previousURL }) {
            list.select(index)
        } else if let previousURL, entries.contains(where: { $0.url == previousURL && !$0.isPhoto }) {
            list.clearSelection()
        } else if !list.photos.isEmpty {
            list.select(min(previousIndex, list.photos.count - 1))
        }
        selectedURL = list.selectedPhoto?.url ?? entries.first(where: { $0.url == previousURL })?.url
        previousPhotoIndex = list.selectedIndex
        synchronizeGrid(reload: true)
        if let index = list.selectedIndex {
            if previousURL != selectedURL || (displayed == nil && !loading && previewError == nil) { showPhoto(index) }
            else { updateHUD(); updateBadges(); if !reordering { prepareNeighbors() } }
        } else if let index = entries.firstIndex(where: { $0.url == selectedURL }) {
            selectEntry(at: index)
        } else if !entries.isEmpty {
            selectEntry(at: 0)
        } else {
            request?.cancel(); imageGeneration = UUID(); displayed = nil; previewError = nil
            viewer?.close(); preview.clear(); updateBadges()
        }
        updateSelectionStatus()
    }
    private func synchronizeGrid(reload: Bool = false) {
        guard !applyingGridInput else { return }
        syncingSelection = true
        if reload { grid.reloadData(); grid.captureNativeSelection() }
        grid.applySelection(selectionPaths)
        if let index = entries.firstIndex(where: { $0.url == selectedURL }) {
            grid.scrollToItems(at: [IndexPath(item: index, section: 0)], scrollPosition: .centeredVertically)
        }
        syncingSelection = false
    }
    func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int { entries.count }
    func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) {
        guard !syncingSelection, !grid.applyingSelection else { return }
        if let path = indexPaths.sorted().last, entries.indices.contains(path.item), !entries[path.item].isPhoto {
            applyingGridInput = true; selectEntry(at: path.item); applyingGridInput = false
        }
        if let clicked = grid.interactionPath ?? indexPaths.sorted().last,
           entries.indices.contains(clicked.item), entries[clicked.item].isPhoto {
            selectionAnchorID = entries[clicked.item].selectionID
        }
        let paths = grid.selectionIndexPaths.union(indexPaths)
        if paths != grid.selectionIndexPaths {
            syncingSelection = true; grid.selectionIndexPaths = paths; syncingSelection = false
        }
        let focus = grid.interactionPath ?? indexPaths.sorted().last
        let previewPhoto = focus.map { entries.indices.contains($0.item) && entries[$0.item].isPhoto } ?? false
        setGridSelection(paths, updatePreview: previewPhoto, focus: focus)
    }
    func collectionView(_ collectionView: NSCollectionView, didDeselectItemsAt indexPaths: Set<IndexPath>) {
        guard !syncingSelection, !grid.applyingSelection else { return }
        setGridSelection(grid.selectionIndexPaths, updatePreview: false)
    }
    private func setGridSelection(_ paths: Set<IndexPath>, updatePreview: Bool, focus: IndexPath? = nil) {
        guard !fileManagementActive else { return }
        grid.noteSelection(paths)
        let previous = selectionPaths
        selectionPaths = paths.intersection(grid.itemPaths)
        selectedOtherIDs = Set(selectionPaths.compactMap {
            entries.indices.contains($0.item) && !entries[$0.item].isPhoto ? entries[$0.item].selectionID : nil
        })
        for path in previous.subtracting(selectionPaths) where photoIDByItem.indices.contains(path.item) {
            if let id = photoIDByItem[path.item] { selectedPhotoIDs.remove(id) }
        }
        for path in selectionPaths.subtracting(previous) where photoIDByItem.indices.contains(path.item) {
            if let id = photoIDByItem[path.item] { selectedPhotoIDs.insert(id) }
        }
        if updatePreview { updateBadges() }
        else { trashButton.isEnabled = !selectedPhotoIDs.isEmpty && !isTrashing && !fileManagementActive && !copyActive }
        updateSelectionStatus()
        guard updatePreview, !grid.isMarqueeTracking else { return }
        let current = entries.firstIndex { $0.url == selectedURL }.map { IndexPath(item: $0, section: 0) }
        let path = focus.flatMap { selectionPaths.contains($0) ? $0 : nil }
            ?? current.flatMap { selectionPaths.contains($0) ? $0 : nil } ?? selectionPaths.sorted().first
        guard let path, entries.indices.contains(path.item), entries[path.item].url != selectedURL else { return }
        applyingGridInput = true; selectEntry(at: path.item); applyingGridInput = false
        if selectionPaths.count == 1, let frame = grid.collectionViewLayout?.layoutAttributesForItem(at: path)?.frame,
           !grid.visibleRect.intersects(frame) { grid.scrollToItems(at: [path], scrollPosition: .centeredVertically) }
        updateSelectionStatus()
    }
    private func updateSelectionStatus() {
        if !selectionPaths.isEmpty { setStatus("\(selectionPaths.count)개 선택") }
        else { setStatus(taggedOnlyButton.state == .on ? "태그된 사진만 보기" : "모든 항목") }
    }
    func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt path: IndexPath) -> NSCollectionViewItem {
        let item = collectionView.makeItem(withIdentifier: NSUserInterfaceItemIdentifier("thumbnail"), for: path) as! ThumbnailItem
        let entry = entries[path.item]
        item.isCurrent = entry.url == selectedURL
        let photo = Photo(url: entry.url); let token = generation
        item.request?.cancel(); item.request = nil
        item.imageView?.imageScaling = entry.isPhoto ? .scaleProportionallyUpOrDown : .scaleProportionallyDown
        item.representedURL = photo.url; item.textField?.stringValue = photo.url.lastPathComponent
        item.textField?.toolTip = photo.url.lastPathComponent; item.view.toolTip = photo.url.lastPathComponent
        item.imageView?.image = nil; item.tagMarker.isHidden = !taggedPaths.contains(TagStore.key(photo.url))
        guard entry.isPhoto else {
            item.imageView?.image = entryIcon(entry)
            item.tagMarker.isHidden = true
            return item
        }
        if let image = reorderedThumbnails.removeValue(forKey: photo.url) {
            item.imageView?.image = image
        } else if let lease {
            item.request = thumbnails.load(photo, lease: lease, quality: .thumbnail) { [weak self, weak item] result, _ in
                guard let self, self.generation == token, let item, item.representedURL == photo.url else { return }
                switch result {
                case .success(let decoded): item.imageView?.image = NSImage(cgImage: decoded.image, size: .zero)
                case .failure(let error):
                    item.imageView?.image = NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: "읽기 실패")
                    item.view.toolTip = error.localizedDescription
                }
            }
        }
        return item
    }
    @objc private func openPhoto(_ sender: NSClickGestureRecognizer) {
        guard let path = grid.indexPathForItem(at: sender.location(in: grid)), entries.indices.contains(path.item) else { return }
        selectEntry(at: path.item)
        openSelectedPhoto()
    }
    private func selectEntry(at index: Int) {
        guard entries.indices.contains(index) else { return }
        let entry = entries[index]
        if entry.isPhoto, let photoIndex = list.photos.firstIndex(where: { $0.url == entry.url }) {
            showPhoto(photoIndex); return
        }
        request?.cancel(); imageGeneration = UUID(); displayed = nil; previewError = nil
        selectedURL = entry.url; list.clearSelection()
        preview.clear()
        preview.imageView.imageScaling = .scaleProportionallyDown
        preview.imageView.image = entryIcon(entry)
        preview.filename.stringValue = entry.url.lastPathComponent
        preview.filename.toolTip = entry.url.path
        preview.detail.stringValue = entry.isDirectory ? "폴더 · 더블클릭 또는 Return으로 열기" :
            (entry.url.pathExtension.isEmpty ? "파일" : entry.url.pathExtension.uppercased() + " 파일")
        synchronizeGrid(); updateBadges(); setStatus(entry.url.lastPathComponent)
    }
    private func entryIcon(_ entry: BrowserEntry) -> NSImage {
        if !entry.isDirectory, ["txt", "xmp", "json"].contains(entry.url.pathExtension.lowercased()),
           let document = NSImage(systemSymbolName: "doc.text.fill", accessibilityDescription: "문서") {
            let style = NSImage.SymbolConfiguration(pointSize: 48, weight: .regular)
                .applying(NSImage.SymbolConfiguration(paletteColors: [ProTheme.secondary]))
            return document.withSymbolConfiguration(style) ?? document
        }
        let icon = NSWorkspace.shared.icon(forFile: entry.url.path).copy() as! NSImage
        icon.size = NSSize(width: 64, height: 64)
        return icon
    }
    private func openViewer(at index: Int) {
        if viewer == nil {
            let viewer = ViewerController(); self.viewer = viewer
            viewer.canvas.navigate = { [weak self] step in
                guard let self, let index = self.list.selectedIndex else { return }
                self.showPhoto(index + step)
            }
            viewer.canvas.zoomChanged = { [weak self] _ in self?.updateHUD() }
            viewer.canvas.magnificationChanged = { [weak self] in self?.updateHUD() }
            viewer.canvas.trashCurrent = { [weak self] in self?.trashCurrentPhoto() }
            viewer.canvas.toggleTag = { [weak self] in self?.toggleCurrentTag() }
            viewer.didClose = { [weak self] in
                guard let self else { return }
                // Keep the decoded image, thumbnail views and scroll position on return.
                self.viewer = nil
                self.window?.makeKeyAndOrderFront(nil); self.window?.makeFirstResponder(self.grid)
            }
        }
        viewer?.window?.title = (list.photos.indices.contains(index) ? list.photos[index].url.lastPathComponent + " — " : "") + AppBranding.displayName
        viewer?.present(on: window?.screen)
        if list.selectedIndex == index {
            viewer?.canvas.decoded = displayed
            if displayed == nil { viewer?.hud.stringValue = previewError.map { $0 + " — ←/→ 계속 탐색 · Esc 복귀" } ?? ((list.selectedPhoto?.url.lastPathComponent ?? "") + " — 읽는 중…") }
            updateHUD(); updateBadges()
        } else { showPhoto(index) }
    }
    private func showPhoto(_ index: Int) {
        guard !renameBusy, let lease, list.select(index), let photo = list.selectedPhoto else { return }
        let start = ProcessInfo.processInfo.systemUptime
        selectedURL = photo.url
        // Keep useful neighboring work alive. Only this UI subscriber is canceled.
        request?.cancel()
        imageGeneration = UUID(); let token = imageGeneration
        if let previousPhotoIndex, previousPhotoIndex != index { navigationDirection = index > previousPhotoIndex ? 1 : -1 }
        previousPhotoIndex = index
        let neighbors = neighborPhotos(index)
        loading = false; previewError = nil; actionMessage = nil
        preview.filename.stringValue = photo.url.lastPathComponent
        preview.filename.toolTip = photo.url.path
        viewer?.window?.title = photo.url.lastPathComponent + " — " + AppBranding.displayName
        if let cached = pipeline.cached(photo, quality: .preview) {
            displayed = cached; updateHUD(); updateBadges()
            viewer?.canvas.present(cached, requestedAt: start); preview.display(cached)
            recordNavigation(start: start, hit: true)
            logger.info("preview cacheHit=true latencyMs=\((ProcessInfo.processInfo.systemUptime - start) * 1000)")
        } else {
            // A loading state is preferable to enlarging a thumbnail or showing
            // a different source that would change sharpness/color a moment later.
            pipeline.retain(photos: [photo] + neighbors)
            loading = true; preview.select(photo)
            preview.detail.stringValue = "읽는 중…" + (displayed != nil ? " · 이전 사진 유지" : "")
            updateHUD(); updateBadges()
            request = pipeline.load(photo, lease: lease, quality: .preview) { [weak self] result, hit in
                guard let self, self.imageGeneration == token else { return }
                let ms = (ProcessInfo.processInfo.systemUptime - start) * 1000
                self.logger.info("preview cacheHit=\(hit) latencyMs=\(ms)")
                switch result {
                case .success(let image):
                    self.loading = false
                    self.displayed = image; self.updateHUD(); self.updateBadges()
                    self.viewer?.canvas.present(image, requestedAt: start)
                    self.preview.display(image)
                    self.recordNavigation(start: start, hit: hit)
                case .failure(let error):
                    self.loading = false
                    self.previewError = error.localizedDescription
                    self.preview.detail.stringValue = error.localizedDescription
                    self.updateHUD(); self.updateBadges()
                }
            }
        }
        // Apply the cached frame before grid layout, cache pinning or speculative work.
        synchronizeGrid(); updateBadges()
        updateSelectionStatus()
        prepareNeighbors()
    }
    private func neighborPhotos(_ index: Int) -> [Photo] {
        [index + navigationDirection, index + 2 * navigationDirection, index - navigationDirection]
            .filter { list.photos.indices.contains($0) }.map { list.photos[$0] }
    }
    private func prepareNeighbors() {
        guard !renameBusy, let lease, let index = list.selectedIndex, let photo = list.selectedPhoto else { return }
        let neighbors = neighborPhotos(index)
        pipeline.retain(photos: [photo] + neighbors)
        for neighbor in neighbors { pipeline.load(neighbor, lease: lease, quality: .preview, prefetch: true) { _, _ in } }
    }
    private func recordNavigation(start: TimeInterval, hit: Bool) {
        navigationSamples.append(["requestToApplyMs": (ProcessInfo.processInfo.systemUptime - start) * 1000,
                                  "cacheHit": hit ? 1 : 0, "index": Double(list.selectedIndex ?? -1)])
        if navigationSamples.count > 256 { navigationSamples.removeFirst() }
    }
    private func updateHUD() {
        guard let photo = list.selectedPhoto, let index = list.selectedIndex else { return }
        if loading || previewError != nil {
            viewer?.hud.stringValue = photo.url.lastPathComponent + " — " + (previewError ?? "읽는 중…") +
                (displayed != nil ? " · 이전 사진 유지" : "") + " — ←/→ 탐색 · Esc 복귀"
            return
        }
        guard let displayed else { return }
        let quality = displayed.qualityDescription
        viewer?.hud.stringValue = "\(index + 1)/\(list.photos.count)  \(photo.url.lastPathComponent)  \(quality)\n←/→ 탐색 · 누르는 동안 \(ClickZoomPreference.percent())% · +/- 배율 · \\ 태그 · Delete 휴지통 · Esc/더블클릭 복귀" + (actionMessage.map { "\n" + $0 } ?? "")
    }
    private func updateBadges() {
        showButton.isEnabled = list.selectedPhoto != nil && !fileManagementActive
        tagButton.isEnabled = list.selectedPhoto != nil && !finishingTagWrites && !fileManagementActive
        trashButton.isEnabled = !selectedPhotoIDs.isEmpty && !isTrashing && !fileManagementActive && !copyActive
        renameButton.isEnabled = currentFolder != nil && !fileManagementActive && !sorting && !folderLoading && !finishingTagWrites && !isTrashing && !copyActive
        for button in sortButtons {
            let custom = PhotoSortCriterion.allCases[button.tag] == .custom
            button.isEnabled = custom ? canChangeCustomOrder : !fileManagementActive && !folderLoading && !finishingTagWrites
        }
        resetCustomSortButton.isHidden = customNames == nil
        resetCustomSortButton.isEnabled = canChangeCustomOrder
        taggedOnlyButton.isEnabled = !fileManagementActive
        let tagged = list.selectedPhoto.map { taggedPaths.contains(TagStore.key($0.url)) } ?? false
        tagButton.contentTintColor = tagged ? ProTheme.accent : nil
        tagButton.state = tagged ? .on : .off
        preview.tagMarker.isHidden = !tagged || loading || previewError != nil; viewer?.tagMarker.isHidden = preview.tagMarker.isHidden
        for case let item as ThumbnailItem in grid.visibleItems() {
            item.isCurrent = item.representedURL == selectedURL
            item.tagMarker.isHidden = !(item.representedURL.map { taggedPaths.contains(TagStore.key($0)) } ?? false)
        }
    }
    private func toggleCurrentTag() {
        guard !finishingTagWrites, !fileManagementActive, let photo = list.selectedPhoto else { return }
        tagStore.toggle(photo.url) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let tagged):
                if tagged { self.taggedPaths.insert(TagStore.key(photo.url)) }
                else { self.taggedPaths.remove(TagStore.key(photo.url)) }
                if self.taggedOnlyButton.state == .on { self.applyTagFilter() }
                else { self.updateBadges() }
                self.setStatus("\(photo.url.lastPathComponent) · \(tagged ? "태그 지정됨" : "태그 해제됨")")
            case .failure(let error): self.reportActionError("태그 저장 실패: \(error.localizedDescription)", target: photo.url)
            }
        }
    }
    private func trashBrowserSelection() {
        guard !copyActive else { return }
        guard !isTrashing, !fileManagementActive, !finishingTagWrites, let lease else { return }
        let targets = entries.filter { $0.isPhoto && selectedPhotoIDs.contains($0.selectionID) }
        guard !targets.isEmpty else { return }
        guard targets.count > 1 else {
            if let target = targets.first, let index = list.photos.firstIndex(where: { $0.url == target.url }) { showPhoto(index) }
            trashCurrentPhoto(); return
        }
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = "선택한 사진 \(targets.count)장을 휴지통으로 옮길까요?"
        alert.informativeText = "원본을 macOS 휴지통으로 옮깁니다. 휴지통을 지원하지 않는 저장장치에서는 실패를 알리며 영구 삭제하지 않습니다."
        alert.addButton(withTitle: "취소"); alert.addButton(withTitle: "\(targets.count)장 휴지통으로 이동")
        confirmingTrash = true; updateBadges()
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            self.confirmingTrash = false; self.updateBadges()
            guard response == .alertSecondButtonReturn else { return }
            self.bulkTrashActive = true; self.isTrashing = true; self.updateBadges()
            self.setStatus("\(targets.count)장 휴지통으로 이동 중…")
            let token = self.generation
            self.trashService.trashSelection(targets, lease: lease) { [weak self] results in
                guard let self else { return }
                self.isTrashing = false; self.bulkTrashActive = false
                if let pending = self.pendingExit { self.pendingExit = nil; self.finishPendingTagWrites(completion: pending); return }
                guard self.generation == token else { self.updateBadges(); return }
                let succeeded = Set(results.compactMap { url, result -> String? in
                    if case .success = result { return TagStore.key(url) }; return nil
                })
                let failures = results.compactMap { url, result -> String? in
                    if case .failure(let error) = result { return url.lastPathComponent + ": " + PhotoTrash.errorMessage(for: error) }; return nil
                }
                let removed = self.allEntries.filter { succeeded.contains(TagStore.key($0.url)) }
                self.allEntries.removeAll { succeeded.contains(TagStore.key($0.url)) }
                self.removeFromCustomOrder(Set(CustomPhotoOrder.names(removed)))
                if let folder = self.currentFolder { self.tree.refresh(url: folder) }
                self.applyTagFilter()
                let message = "휴지통 이동 완료 \(succeeded.count)장 · 실패 \(failures.count)장"
                self.setStatus(message, error: !failures.isEmpty)
                if !failures.isEmpty, let window = self.window {
                    let report = NSAlert(); report.messageText = message
                    report.informativeText = "실패한 파일은 선택을 유지합니다. 파일별 결과를 확인하세요."
                    let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 540, height: 200)); text.isEditable = false
                    text.isVerticallyResizable = true; text.isHorizontallyResizable = false
                    text.autoresizingMask = .width
                    text.textContainer?.widthTracksTextView = true
                    text.textContainer?.containerSize = NSSize(width: 540, height: CGFloat.greatestFiniteMagnitude)
                    text.string = results.map { url, result in
                        switch result {
                        case .success: return "완료 · " + url.lastPathComponent
                        case .failure(let error): return "실패 · " + url.lastPathComponent + " — " + PhotoTrash.errorMessage(for: error)
                        }
                    }.joined(separator: "\n")
                    let scroll = NSScrollView(frame: text.frame); scroll.documentView = text; scroll.hasVerticalScroller = true
                    report.accessoryView = scroll; report.addButton(withTitle: "확인"); report.beginSheetModal(for: window)
                }
            }
        }
    }
    private func trashCurrentPhoto() {
        guard !isTrashing, !fileManagementActive, !copyActive, let photo = list.selectedPhoto, let lease else { return }
        isTrashing = true; updateBadges(); let token = generation
        actionMessage = "휴지통으로 옮기는 중…"; updateHUD()
        trashService.trash(photo, lease: lease) { [weak self] result in
            guard let self else { return }
            self.isTrashing = false; self.updateBadges()
            switch result {
            case .failure(let error): self.reportActionError(PhotoTrash.errorMessage(for: error), target: photo.url)
            case .success(let receipt):
                guard self.generation == token else { return }
                self.allEntries.removeAll { $0.url == photo.url }
                self.removeFromCustomOrder([photo.url.lastPathComponent])
                self.actionMessage = nil
                if let folder = self.currentFolder { self.tree.refresh(url: folder) }
                self.applyTagFilter()
                let completion = "\(photo.url.lastPathComponent) 휴지통 이동 완료" + (receipt.storageNotice.map { " · " + $0 } ?? "")
                self.actionMessage = receipt.storageNotice; self.updateHUD()
                self.setStatus(completion)
            }
        }
    }
    private var canBeginCopy: Bool {
        !copyActive && !fileManagementActive && !isTrashing && !finishingTagWrites && !folderLoading && tagsLoaded && tagStorageError == nil
    }
    private var copySelection: [URL] {
        grid.selectionIndexPaths.sorted().compactMap { entries.indices.contains($0.item) ? entries[$0.item].url : nil }
    }
    @objc func copyFiles(_ sender: Any?) {
        guard canBeginCopy, NSApp.keyWindow === window else { return }
        if FileClipboard.write(copySelection) { setStatus("선택 항목을 복사했습니다. Finder 또는 대상 폴더에서 ⌘V") }
    }
    @objc func pasteFiles(_ sender: Any?) {
        guard NSApp.keyWindow === window, let folder = currentFolder else { return }
        _ = beginCopy(FileClipboard.read(.general), to: folder)
    }
    @discardableResult private func beginCopy(_ urls: [URL], to destination: URL, retaining targetLease: FolderLease? = nil) -> Bool {
        guard canBeginCopy, !urls.isEmpty else { return false }
        let cancellation = FileCopyCancellation()
        copyCancellation = cancellation
        let progress = CopyProgressController(destination: destination, cancellation: cancellation)
        copyProgress = progress; progress.showWindow(nil); updateBadges()
        copyEngine.start(urls, to: destination, cancellation: cancellation,
                         retaining: [lease, targetLease].compactMap { $0 }, progress: { [weak progress] value in
            progress?.update(value)
        }) { [weak self] report in
            guard let self else { return }
            // Clear stale path tags only for destinations created by this operation.
            let keys = self.taggedPaths.filter { key in
                report.createdTargets.contains { root in key == TagStore.key(root) || key.hasPrefix(TagStore.key(root) + "/") }
            }
            self.tagStore.clearTagsForCopiedRoots(report.createdTargets) { result in
                var finalReport = report
                switch result {
                case .success(let paths): self.taggedPaths = paths
                case .failure(let error):
                    self.taggedPaths.subtract(keys)
                    self.tagStorageError = error.localizedDescription
                    self.setStatus("복사본 태그 정리 실패: " + error.localizedDescription, error: true)
                    finalReport.failures.append(FileCopyFailure(source: destination, destination: destination,
                        message: "파일 복사는 완료됐으나 복사본의 과거 경로 태그를 저장소에서 제거하지 못했습니다. 태그 저장 권한을 복구한 뒤 다시 확인하세요: " + error.localizedDescription,
                        retainedTemporaryURL: nil))
                }
                self.copyCancellation = nil; self.copyProgress = nil; self.updateBadges()
                if let pending = self.pendingExit {
                    progress.close()
                    self.pendingExit = nil; self.finishPendingTagWrites(completion: pending); return
                }
                self.tree.refresh()
                if let folder = self.currentFolder, TagStore.key(folder) == TagStore.key(destination), let lease = self.lease {
                    // Read the new list without suspending or emptying decoded caches.
                    let token = self.generation, sortToken = self.sortGeneration, showHidden = self.tree.showHidden
                    let customFolder = self.customFolder
                    DispatchQueue.global(qos: .utility).async {
                        let result = Result {
                            try withExtendedLifetime(lease) {
                                let entries = try BrowserEntry.read(folder, showHidden: showHidden)
                                let names = Result { try customFolder.flatMap {
                                    try self.customSortStore.restore($0, entries: entries, includesHidden: showHidden, update: true) {
                                        try !self.renameEngine.pending(in: folder).isEmpty
                                    }
                                } }
                                return (entries, names)
                            }
                        }
                        DispatchQueue.main.async {
                            guard self.generation == token else { return }
                            if case .success(let (entries, names)) = result {
                                self.allEntries = entries
                                if self.sortGeneration == sortToken, let restored = try? names.get() { self.customNames = restored }
                                else if let existing = self.customNames {
                                    self.customNames = CustomPhotoOrder.merge(existing, with: CustomPhotoOrder.names(entries))
                                    self.persistCustomOrder()
                                }
                                if case .failure(let error) = names { self.customSortError(error) }
                                self.applyCurrentSort(restoreScroll: self.grid.enclosingScrollView?.contentView.bounds.origin)
                            }
                            else if case .failure(let error) = result { self.setStatus(error.localizedDescription, error: true) }
                        }
                    }
                }
                progress.finish(finalReport, parent: self.window)
            }
        }
        return true
    }
    private func gridDropTarget(_ dragging: NSDraggingInfo) -> (IndexPath, URL)? {
        guard canBeginCopy, FileClipboard.containsFiles(dragging.draggingPasteboard) else { return nil }
        let point = grid.convert(dragging.draggingLocation, from: nil)
        if let path = grid.indexPathForItem(at: point) {
            guard entries.indices.contains(path.item), entries[path.item].isDirectory else { return nil }
            return (path, entries[path.item].url)
        }
        guard let currentFolder else { return nil }
        return (IndexPath(item: entries.count, section: 0), currentFolder)
    }
    func isOrderDrop(at windowPoint: NSPoint, source: Any?) -> Bool {
        guard (source as? PhotoOrderDragSource) === grid.orderDragSource else { return false }
        let point = grid.convert(windowPoint, from: nil)
        guard grid.visibleRect.contains(point) else { return false }
        if let path = grid.indexPathForItem(at: point) {
            return grid.photoPaths.contains(path)
        }
        return true
    }

    private func activeOrderDrag() -> Set<String>? {
        guard canChangeCustomOrder, let drag = orderDrag, drag.folder == generation, drag.sort == sortGeneration else { return nil }
        return drag.names
    }

    @discardableResult
    func reorderPhotos(_ moving: Set<String>, relativeTo anchor: String, after: Bool) -> Bool {
        guard canChangeCustomOrder else { return false }
        let visible = Set(CustomPhotoOrder.names(entries))
        guard moving.isSubset(of: visible), visible.contains(anchor) else { return false }
        let current = CustomPhotoOrder.names(allEntries)
        let base: [String]
        if appliedSortOrder.criterion == .custom {
            base = CustomPhotoOrder.merge(customNames ?? [], with: current)
        } else {
            let loaded = Set(current)
            // Keep positions from the displayed standard sort. Retain existing
            // hidden-on-disk entries outside this projection.
            base = current + (customNames ?? []).filter { !loaded.contains($0) }
        }
        guard let index = base.firstIndex(of: anchor) else { return false }
        let changed = CustomPhotoOrder.move(base, names: moving, at: index + (after ? 1 : 0))
        guard changed != base else { return false }
        setCustomOrder(changed, undoable: true)
        return true
    }

    func collectionView(_ collectionView: NSCollectionView, validateDrop draggingInfo: NSDraggingInfo,
                        proposedIndexPath proposedDropIndexPath: AutoreleasingUnsafeMutablePointer<NSIndexPath>,
                        dropOperation proposedDropOperation: UnsafeMutablePointer<NSCollectionView.DropOperation>) -> NSDragOperation {
        grid.copyDropOutline = false
        if isOrderDrop(at: draggingInfo.draggingLocation, source: draggingInfo.draggingSource) {
            guard activeOrderDrag() != nil, let insertion = grid.orderInsertion(at: draggingInfo.draggingLocation) else {
                grid.clearOrderDrop(); return []
            }
            grid.showOrderDrop(at: draggingInfo.draggingLocation, guide: insertion.guide)
            proposedDropIndexPath.pointee = IndexPath(item: insertion.path.item + (insertion.after ? 1 : 0), section: 0) as NSIndexPath
            proposedDropOperation.pointee = .before
            return .move
        }
        grid.clearOrderDrop()
        guard let (path, target) = gridDropTarget(draggingInfo) else { return [] }
        grid.copyDropOutline = path.item == entries.count
        proposedDropIndexPath.pointee = path as NSIndexPath
        proposedDropOperation.pointee = path.item < entries.count ? .on : .before
        setStatus("복사 대상: " + target.path)
        return .copy
    }

    func collectionView(_ collectionView: NSCollectionView, acceptDrop draggingInfo: NSDraggingInfo,
                        indexPath: IndexPath, dropOperation: NSCollectionView.DropOperation) -> Bool {
        grid.copyDropOutline = false
        grid.clearOrderDrop()
        if isOrderDrop(at: draggingInfo.draggingLocation, source: draggingInfo.draggingSource) {
            guard let moving = activeOrderDrag(), let insertion = grid.orderInsertion(at: draggingInfo.draggingLocation),
                  entries.indices.contains(insertion.path.item) else { return false }
            let anchor = entries[insertion.path.item].url.lastPathComponent
            return reorderPhotos(moving, relativeTo: anchor, after: insertion.after)
        }
        guard let (_, target) = gridDropTarget(draggingInfo) else { return false }
        return beginCopy(FileClipboard.read(draggingInfo.draggingPasteboard), to: target)
    }
    private func reportActionError(_ message: String, target: URL) {
        setStatus(message, error: true)
        if list.selectedPhoto?.url == target {
            actionMessage = message; preview.detail.stringValue = message; updateHUD()
        }
    }
}
