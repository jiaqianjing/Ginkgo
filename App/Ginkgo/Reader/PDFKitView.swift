import PDFKit
import PencilKit
import SwiftUI

/// PDFKit's view in SwiftUI. Reports page, selection, scroll and zoom changes to the model, and routes taps:
/// a tap on a highlight focuses it, a tap elsewhere ends a selection or toggles the chrome.
struct PDFKitView: UIViewRepresentable {
    let model: ReaderModel
    var onPageChange: (Int) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(model: model, onPageChange: onPageChange) }

    func makeUIView(context: Context) -> ReaderPDFView {
        let view = ReaderPDFView()
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        view.displaysPageBreaks = true
        view.pageShadowsEnabled = true
        view.backgroundColor = UIColor(Theme.desk)
        view.pageOverlayViewProvider = model.pageInk
        view.document = model.document
        model.pdfView = view
        view.pencilInteraction.delegate = context.coordinator
        view.addInteraction(view.pencilInteraction)
        let hover = UIHoverGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.hovered(_:)))
        hover.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.pencil.rawValue)]
        view.addGestureRecognizer(hover)
        let doc = model.document
        if let page = doc.page(at: min(model.book.lastPageIndex, max(doc.pageCount - 1, 0))) {
            view.go(to: page)
        }

        let c = context.coordinator
        view.onLayout = { [weak c] in c?.layoutChanged() }
        let center = NotificationCenter.default
        center.addObserver(c, selector: #selector(Coordinator.pageChanged), name: .PDFViewPageChanged, object: view)
        center.addObserver(c, selector: #selector(Coordinator.geometryChanged), name: .PDFViewScaleChanged, object: view)
        center.addObserver(c, selector: #selector(Coordinator.geometryChanged), name: .PDFViewVisiblePagesChanged, object: view)
        center.addObserver(c, selector: #selector(Coordinator.selectionChanged), name: .PDFViewSelectionChanged, object: view)

        let mark = UIPanGestureRecognizer(target: c, action: #selector(Coordinator.marking(_:)))
        mark.maximumNumberOfTouches = 1
        mark.delegate = c
        mark.name = "ginkgo.mark"
        view.addGestureRecognizer(mark)
        c.markGesture = mark

        let twoFinger = UndoTap(target: c, action: #selector(Coordinator.twoFingerTapped(_:)))
        twoFinger.numberOfTouchesRequired = 2
        twoFinger.allowedTouchTypes = [UITouch.TouchType.direct, .pencil].map { NSNumber(value: $0.rawValue) }
        twoFinger.requiresExclusiveTouchType = false
        twoFinger.cancelsTouchesInView = false
        twoFinger.delaysTouchesEnded = false
        twoFinger.delegate = c
        view.addGestureRecognizer(twoFinger)
        for name in [Notification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange, .NSUndoManagerDidCloseUndoGroup] {
            center.addObserver(c, selector: #selector(Coordinator.undoChanged), name: name, object: nil)
        }

        // A finger swiped in from the right edge of the page opens the side column. A plain pan that only starts
        // near the edge and moving left: the system's edge pan needs touches the digitizer marks as edge touches,
        // which also left the swipe unreliable just inside the bezel.
        let edge = UIPanGestureRecognizer(target: c, action: #selector(Coordinator.edgeSwiped(_:)))
        edge.maximumNumberOfTouches = 1
        edge.name = "ginkgo.edge"
        #if !targetEnvironment(simulator)
        edge.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]  // fingers; a Pencil at the edge writes
        #endif
        edge.delegate = c
        view.addGestureRecognizer(edge)
        c.edgeGesture = edge

        let tap = UITapGestureRecognizer(target: c, action: #selector(Coordinator.tapped(_:)))
        tap.cancelsTouchesInView = false
        tap.delegate = c
        view.addGestureRecognizer(tap)
        DispatchQueue.main.async {
            c.attachScrollObserver(view)
            view.reserveTouches(tool: model.tool != nil, fingersDraw: model.fingersDraw)
        }
        return view
    }

    func updateUIView(_ view: ReaderPDFView, context: Context) {
        context.coordinator.onPageChange = onPageChange
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate, UIPencilInteractionDelegate {
        let model: ReaderModel
        var onPageChange: (Int) -> Void
        private var observations: [NSKeyValueObservation] = []
        weak var markGesture: UIPanGestureRecognizer?
        weak var edgeGesture: UIPanGestureRecognizer?
        private var edgeHandled = false
        private var markStart: (page: PDFPage, point: CGPoint)?

        init(model: ReaderModel, onPageChange: @escaping (Int) -> Void) {
            self.model = model
            self.onPageChange = onPageChange
        }

        /// PDFKit scrolls an internal UIScrollView; follow it so margin notes move with the text.
        func attachScrollObserver(_ view: PDFView) {
            guard let scroll = view.firstSubview(of: UIScrollView.self) else { return }
            // A live mark wins over scrolling; it fails at once when no marking tool is chosen, so scrolling is not delayed.
            if let markGesture { scroll.panGestureRecognizer.require(toFail: markGesture) }
            observations = [
                scroll.observe(\.contentOffset, options: [.old, .new]) { [weak self] _, change in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        if let old = change.oldValue, let now = change.newValue,
                           abs(now.y - old.y) > 0.5 || abs(now.x - old.x) > 0.5 {
                            self.model.wakeFolio()
                        }
                        self.model.recompute()
                    }
                },
                scroll.observe(\.contentSize, options: [.new]) { [weak self] _, _ in
                    MainActor.assumeIsolated { self?.model.recompute() }
                },
            ]
            model.recompute()
        }

        func layoutChanged() { model.recompute() }

        @objc func geometryChanged() { model.recompute() }

        @objc func selectionChanged(_ note: Notification) {
            let selection = (note.object as? PDFView)?.currentSelection
            // In writing mode PDFKit drops selections we set from a Pencil loop; keep ours until the reader acts.
            if model.selectionFromPencil && selection == nil && model.selection != nil { return }
            model.selectionChanged(selection)
        }

        @objc func pageChanged(_ note: Notification) {
            guard let view = note.object as? PDFView, let page = view.currentPage,
                  let index = view.document?.index(for: page) else { return }
            onPageChange(index)
            model.recompute()
        }

        @objc func undoChanged() { model.refreshUndoState() }

        /// Two-finger tap undoes while a Pencil tool is in hand (a common note-app gesture; can be turned off).
        @objc func twoFingerTapped(_ gesture: UndoTap) {
            guard UserDefaults.standard.bool(forKey: "gesture.twoFingerUndo"), model.tool != nil,
                  let start = gesture.firstContact, model.fingersDraw || model.pageInk.allowsFingerUndo(startedAt: start) else { return }
            withAnimation(.smooth(duration: 0.2)) { model.undo() }
        }

        /// Opens the side column once the swipe has come far enough in from the edge (once per swipe).
        @objc func edgeSwiped(_ gesture: UIPanGestureRecognizer) {
            switch gesture.state {
            case .began:
                edgeHandled = false
            case .changed, .ended:
                if !edgeHandled, gesture.translation(in: gesture.view).x < -Theme.Conversation.edgeSwipe {
                    edgeHandled = true
                    withAnimation(.smooth(duration: 0.3)) { model.revealSideColumn() }
                }
            default:
                break
            }
        }

        @objc func tapped(_ gesture: UITapGestureRecognizer) {
            guard let view = gesture.view as? PDFView else { return }
            let point = gesture.location(in: view)
            if let id = model.annotation(at: point) {
                model.tapMark(id)
                return
            }
            if model.selection != nil || view.currentSelection != nil {
                model.clearSelection()
                return
            }
            if model.expanded != nil || (model.mode == .reading && !model.peeked.isEmpty) {
                withAnimation(.smooth(duration: 0.25)) { _ = model.foldAll() }
                return
            }
            if model.focused != nil {
                withAnimation(.smooth(duration: 0.2)) { model.focused = nil }
                return
            }
            if let page = view.page(for: point, nearest: false) {
                let annotation = page.annotation(at: view.convert(point, to: page))
                if annotation?.url != nil || annotation?.destination != nil { return }
            }
            withAnimation(.easeInOut(duration: 0.2)) { model.chromeVisible.toggle() }
        }

        func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            g !== markGesture && other !== markGesture
        }

        func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
            if g === edgeGesture, let pan = g as? UIPanGestureRecognizer, let view = g.view {
                let start = pan.location(in: view).x - pan.translation(in: view).x
                let v = pan.velocity(in: view)
                return model.expanded == nil && start > view.bounds.width - Theme.Conversation.edgeZone
                    && v.x < 0 && abs(v.x) > abs(v.y)
            }
            return g === markGesture ? model.marksLive : true
        }

        func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            if g is UndoTap {
                return UserDefaults.standard.bool(forKey: "gesture.twoFingerUndo") && model.tool != nil
            }
            if touch.type == .direct, model.pageInk.isUsingTool, g is UITapGestureRecognizer || g === edgeGesture { return false }
            if g is UITapGestureRecognizer, inkCanvasTakes(touch) {
                return false  // the page canvas has it; a tap on a mark comes back from `PageInk.interpret`
            }
            guard g === markGesture else { return true }
            #if targetEnvironment(simulator)
            return true
            #else
            return touch.type == .pencil || (model.fingersDraw && touch.type == .direct)
            #endif
        }

        /// Whether the tool's PencilKit canvas is taking this touch (pen, lasso, eraser, freehand marker).
        private func inkCanvasTakes(_ touch: UITouch) -> Bool {
            guard model.tool != nil, !model.marksLive else { return false }
            #if targetEnvironment(simulator)
            return true
            #else
            return touch.type == .pencil || (model.fingersDraw && touch.type == .direct)
            #endif
        }

        // MARK: Live marks

        /// Highlighter and underline follow the text from where the Pencil landed to where it is now, like dragging
        /// a text selection, and the mark is shown as it will be saved. Lifting the Pencil keeps it.
        @objc func marking(_ g: UIPanGestureRecognizer) {
            guard let view = g.view as? PDFView, let tool = model.tool else { return }
            let underline = tool == .underline
            switch g.state {
            case .began:
                let p = g.location(in: view)
                guard let page = view.page(for: p, nearest: true) else { return }
                markStart = (page, textPoint(near: view.convert(p, to: page), on: page, underline: underline))
                update(g, in: view, underline: underline)
            case .changed:
                update(g, in: view, underline: underline)
            case .ended:
                update(g, in: view, underline: underline)
                if let preview = model.markPreview {
                    withAnimation(.smooth(duration: 0.15)) {
                        _ = model.highlight(preview.selection, color: preview.color, style: preview.style)
                    }
                }
                model.markPreview = nil
                markStart = nil
            default:
                model.markPreview = nil
                markStart = nil
            }
        }

        private func update(_ g: UIPanGestureRecognizer, in view: PDFView, underline: Bool) {
            guard let start = markStart else { return }
            let end = textPoint(near: view.convert(g.location(in: view), to: start.page), on: start.page, underline: underline)
            guard let selection = start.page.selection(from: start.point, to: end) else { model.markPreview = nil; return }
            // Whole words at both ends, as text selection does; a mark never stops mid-word.
            for point in [start.point, end] {
                if let word = start.page.selectionForWord(at: point), word.string?.trimmingCharacters(in: .whitespaces).isEmpty == false {
                    selection.add(word)
                }
            }
            guard selection.string?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else {
                model.markPreview = nil
                return
            }
            let lines = selection.selectionsByLine().map { view.convert($0.bounds(for: start.page), from: start.page) }
                .filter { $0.width > 0.5 && $0.height > 0.5 }
            model.markPreview = MarkPreview(lines: lines, style: underline ? model.underlineStyle : .highlight,
                                            color: model.markColor, selection: selection)
        }

        /// The nearest point on text: an underline is drawn under its line, so look a little above the tip first.
        private func textPoint(near p: CGPoint, on page: PDFPage, underline: Bool) -> CGPoint {
            // Page space has y growing up: positive offsets look above the tip.
            let offsets: [CGFloat] = underline ? [4, 7, 10, 2, 13, 0, 16] : [0, 3, -3, 6, -6]
            for dy in offsets {
                let q = CGPoint(x: p.x, y: p.y + dy)
                let index = page.characterIndex(at: q)
                if index >= 0, index != NSNotFound { return q }
            }
            return underline ? CGPoint(x: p.x, y: p.y + 6) : p
        }

        // MARK: Apple Pencil

        func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveTap tap: UIPencilInteraction.Tap) {
            withAnimation(.smooth(duration: 0.2)) { model.pencilTapped(UIPencilInteraction.preferredTapAction) }
        }

        func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveSqueeze squeeze: UIPencilInteraction.Squeeze) {
            guard squeeze.phase == .ended, let view = interaction.view else { return }
            let point = squeeze.hoverPose.map { view.convert($0.location, to: model.pdfView) }
            withAnimation(.smooth(duration: 0.2)) {
                model.pencilSqueezed(at: point, action: UIPencilInteraction.preferredSqueezeAction)
            }
        }

        @objc func hovered(_ g: UIHoverGestureRecognizer) {
            switch g.state {
            case .began, .changed: model.hoverPoint = model.tool == nil ? nil : g.location(in: g.view)
            default: model.hoverPoint = nil
            }
        }
    }
}

/// A two-finger tap must contain fingers alone, even when fingers and Pencil can both draw.
final class UndoTap: UITapGestureRecognizer {
    private(set) var firstContact: TimeInterval?

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        if touches.contains(where: { $0.type == .pencil }) {
            state = .failed
            return
        }
        if firstContact == nil { firstContact = touches.map(\.timestamp).min() }
        super.touchesBegan(touches, with: event)
    }

    override func reset() {
        super.reset()
        firstContact = nil
    }
}

/// Keeps pages fitted to the width when the view is resized (rotation, Split View, Stage Manager), and tells the
/// model so margin notes can follow.
final class ReaderPDFView: PDFView {
    var onLayout: (() -> Void)?
    private var lastWidth: CGFloat = 0
    /// User pinch-zoom relative to the comfortable fitted width, preserved across sidebar and window resizes.
    private(set) var zoomMultiplier: CGFloat = 1
    private var baseFitScale: CGFloat = 0
    private var applyingScale = false
    private var scaleObserver: NSObjectProtocol?
    /// The line kept at the top while the width animates (see `layoutSubviews`).
    private var resizeAnchor: (PDFPage, CGPoint)?
    private var anchorRelease: DispatchWorkItem?
    let pencilInteraction = UIPencilInteraction()

    /// Caps portrait-shaped book pages to a comfortable reading column on wide landscape screens while letting
    /// portrait windows fill their width and landscape slides use a wider column.
    static func comfortableFitScale(rawFit: CGFloat, viewWidth: CGFloat, pageSize: CGSize) -> CGFloat {
        guard rawFit > 0, viewWidth > 0 else { return rawFit }
        let isSlide = pageSize.width > pageSize.height * 1.05
        let maxColumn = isSlide ? Theme.Reader.maxSlideWidth : Theme.Reader.maxPageWidth
        return rawFit * min(1, maxColumn / viewWidth)
    }

    // First responder, so ⌘Z and the system three-finger undo gestures reach the window's undo manager.
    override var canBecomeFirstResponder: Bool { true }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { DispatchQueue.main.async { [weak self] in self?.becomeFirstResponder() } }
        guardKeyboard(window != nil)
        observeUserZoom(window != nil)
    }

    private func observeUserZoom(_ on: Bool) {
        if !on {
            scaleObserver.map(NotificationCenter.default.removeObserver)
            scaleObserver = nil
            return
        }
        guard scaleObserver == nil else { return }
        scaleObserver = NotificationCenter.default.addObserver(forName: .PDFViewScaleChanged, object: self, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.noteUserZoom() }
        }
    }

    func noteUserZoom() {
        guard !applyingScale, resizeAnchor == nil, baseFitScale > 0, bounds.width > 0 else { return }
        let ratio = scaleFactor / baseFitScale
        zoomMultiplier = abs(ratio - 1) < 0.02 ? 1 : min(max(ratio, 0.5), 5)
    }

    private var keyboardGuard: NSObjectProtocol?

    /// PDFKit's page view is a text-input responder (for selecting text). When focus lands back on it, e.g. after
    /// a card's menu closes, iPadOS raises the software keyboard though nothing here takes typing. Focus goes back
    /// to the reader, which keeps ⌘Z and the undo gestures working, and the keyboard stays down.
    private func guardKeyboard(_ on: Bool) {
        if !on {
            keyboardGuard.map(NotificationCenter.default.removeObserver)
            keyboardGuard = nil
            return
        }
        guard keyboardGuard == nil else { return }
        keyboardGuard = NotificationCenter.default.addObserver(forName: UIResponder.keyboardWillShowNotification, object: nil,
                                                               queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let responder = UIResponder.firstResponder as? UIView, responder !== self,
                      responder.isDescendant(of: self) else { return }
                self.becomeFirstResponder()
            }
        }
    }
    private var savedTouchTypes: [ObjectIdentifier: [NSNumber]] = [:]

    /// While a tool is chosen, PDFKit's own gestures (scrolling, text selection) leave the drawing input to the tool:
    /// with Pencil-only drawing they take only fingers; when fingers draw too, one finger belongs to the tool, so
    /// scrolling needs two fingers and text selection waits until the tool is put down. Pinch-zoom always works.
    /// The simulator's mouse is both finger and Pencil, so it is left alone there.
    func reserveTouches(tool: Bool, fingersDraw: Bool) {
        #if !targetEnvironment(simulator)
        let fingers = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        let none = [NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]
        let scroll = firstSubview(of: UIScrollView.self)
        func visit(_ view: UIView) {
            if view is PKCanvasView { return }
            for g in view.gestureRecognizers ?? [] where !(g is UIHoverGestureRecognizer) && !(g.delegate is PDFKitView.Coordinator) {
                let key = ObjectIdentifier(g)
                if savedTouchTypes[key] == nil { savedTouchTypes[key] = g.allowedTouchTypes }
                guard tool else { g.allowedTouchTypes = savedTouchTypes[key] ?? g.allowedTouchTypes; continue }
                if g === scroll?.panGestureRecognizer || g === scroll?.pinchGestureRecognizer {
                    g.allowedTouchTypes = fingers
                } else {
                    g.allowedTouchTypes = fingersDraw ? none : fingers
                }
            }
            view.subviews.forEach(visit)
        }
        visit(self)
        scroll?.panGestureRecognizer.minimumNumberOfTouches = tool && fingersDraw ? 2 : 1
        if !tool { savedTouchTypes.removeAll() }
        #endif
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if bounds.width > 0, abs(bounds.width - lastWidth) > 0.5 {
            let first = lastWidth == 0
            lastWidth = bounds.width
            // Keep the line at the top of the view where it is while the side column opens or closes. The width
            // changes over several layout passes as it animates, so the line is taken once, at the start, and the
            // scroll offset is set directly (`go(to:)` lands a pass late, so the text drifted and jumped).
            let top = CGPoint(x: bounds.midX, y: bounds.minY + safeAreaInsets.top)
            if !first, resizeAnchor == nil, let page = page(for: top, nearest: true) {
                resizeAnchor = (page, convert(top, to: page))
            }
            let page = currentPage
            let rawFit = scaleFactorForSizeToFit
            let pageBounds = (page ?? document?.page(at: 0))?.bounds(for: displayBox) ?? .zero
            let base = Self.comfortableFitScale(rawFit: rawFit, viewWidth: bounds.width, pageSize: pageBounds.size)
            if base > 0 {
                applyingScale = true
                minScaleFactor = base * 0.5
                maxScaleFactor = max(rawFit, base) * 5
                baseFitScale = base
                scaleFactor = min(max(base * zoomMultiplier, minScaleFactor), maxScaleFactor)
                applyingScale = false
            }
            if let (anchorPage, point) = resizeAnchor, let scroll = firstSubview(of: UIScrollView.self) {
                let now = convert(point, from: anchorPage)
                var offset = scroll.contentOffset
                offset.y += now.y - top.y
                let maxY = max(scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom, -scroll.adjustedContentInset.top)
                offset.y = min(max(offset.y, -scroll.adjustedContentInset.top), maxY)
                scroll.setContentOffset(offset, animated: false)
                anchorRelease?.cancel()
                let release = DispatchWorkItem { [weak self] in self?.resizeAnchor = nil }
                anchorRelease = release
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: release)
            } else if first, let page {
                go(to: page)
            }
        }
        onLayout?()
    }
}

extension UIView {
    func firstSubview<T: UIView>(of type: T.Type) -> T? {
        for sub in subviews {
            if let match = sub as? T { return match }
            if let match = sub.firstSubview(of: type) { return match }
        }
        return nil
    }
}

extension UIResponder {
    nonisolated(unsafe) private static weak var found: UIResponder?

    /// The window's current first responder, found by sending an action down the responder chain.
    static var firstResponder: UIResponder? {
        found = nil
        UIApplication.shared.sendAction(#selector(captureFirstResponder), to: nil, from: nil, for: nil)
        return found
    }

    @objc private func captureFirstResponder() { UIResponder.found = self }
}

