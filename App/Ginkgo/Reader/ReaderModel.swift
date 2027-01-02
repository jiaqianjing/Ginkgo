import GinkgoAI
import GinkgoCore
import Observation
import OSLog
import PDFKit
import PencilKit
import SwiftData
import SwiftUI

/// Where the contents & page-jump popover was opened from.
enum NavigatorAnchor: Equatable {
    case top, bottom
}

/// Reading mode keeps annotations nearly invisible; review mode opens every note.
enum ViewMode: String, CaseIterable, Identifiable {
    case reading, review
    var id: String { rawValue }
    var label: String { self == .reading ? String(localized: "阅读") : String(localized: "回顾") }
}

/// Screen geometry of one annotation, in reader coordinates (the PDF view's coordinate space).
struct NoteGeometry {
    var lines: [CGRect]
    var first: CGRect { lines.first ?? .zero }
    var union: CGRect { lines.reduce(CGRect.null) { $0.union($1) } }
}

/// A highlight or rule in progress.
struct MarkPreview {
    var lines: [CGRect]
    var style: MarkStyle
    var color: HighlightColor
    var selection: PDFSelection
}

/// What the question sheet is asking about.
enum AskTarget: Identifiable {
    case selection(PDFSelection)
    case annotation(UUID)

    var id: String {
        switch self {
        case .selection(let s): "sel-\(s.string?.hashValue ?? 0)"
        case .annotation(let id): id.uuidString
        }
    }
}

/// State of one open book: its annotations, where they are on screen, and the AI requests in flight.
@Observable
final class ReaderModel {
    static let log = Logger(subsystem: "com.kenjia.ginkgo", category: "ai")
    let book: Book
    let document: PDFDocument
    let outline: [OutlineEntry]
    let aiSettings: AISettings
    @ObservationIgnored weak var pdfView: PDFView?
    @ObservationIgnored let context: ModelContext
    @ObservationIgnored var tasks: [UUID: Task<Void, Never>] = [:]
    /// What each note is waiting for from the AI beyond its first answer (key expressions, analysis, a follow-up).
    var busy: [UUID: NoteActivity] = [:]
    /// Requests waiting for permission, in the order their services should be presented.
    var held: [(provider: AIProviderKind, request: HeldRequest)] = []
    var askingConsent: AIProviderKind? { held.first?.provider }
    @ObservationIgnored let pageInk = PageInk()

    private(set) var annotations: [AnnotationRecord] = []
    /// Each annotation's passage, decoded once per reload (see Nesting.swift).
    private(set) var passages: [UUID: PDFAnchor] = [:]
    var mode: ViewMode = .reading
    var chromeVisible = true {
        didSet { if chromeVisible { wakeFolio() } }
    }

    private(set) var geometry: [UUID: NoteGeometry] = [:]
    private(set) var pageFrames: [CGRect] = []
    var cardHeights: [UUID: CGFloat] = [:]
    /// Heights of the same cards cut down to a digest (review mode without a margin column).
    var digestHeights: [UUID: CGFloat] = [:]
    /// Cards float on the page instead of standing in the margin column. Set by the view from its layout.
    @ObservationIgnored var cardsFloat = false

    private(set) var selection: PDFSelection?
    private(set) var selectionRect: CGRect?
    /// Line rectangles of the selection, drawn by us in writing mode where PDFKit does not show it.
    private(set) var selectionLines: [CGRect] = []
    /// The annotation whose menu is showing (tapped highlight) or whose card is active.
    var focused: UUID?
    /// Notes opened in reading mode, or folded away in review mode. Reading shows one floating card at a time:
    /// opening a note closes the one before, so cards never pile up over each other or the page.
    var peeked: Set<UUID> = [] {
        didSet {
            let opened = peeked.subtracting(oldValue)
            if let newest = opened.first { lastOpened = newest }
            if let newest = opened.first, peeked.count > 1 {
                peeked = [newest]
                if let expanded, expanded != newest { self.expanded = nil }
            }
        }
    }
    var collapsed: Set<UUID> = []
    /// The note whose conversation is open in the side column (a floating panel in narrow windows).
    var expanded: UUID?
    /// The conversation was opened to ask something: its box takes the cursor.
    var composeOnOpen = false
    /// The note last opened as a card or conversation, for the swipe in from the right edge.
    @ObservationIgnored var lastOpened: UUID?
    var asking: AskTarget?
    var showSettings = false
    /// Requests that failed over the API key, asked again once Settings closes with a different one.
    @ObservationIgnored var blocked: [UUID: BlockedRequest] = [:]
    /// Transient line at the bottom of the page (see `show(notice:)`).
    var notice: String?
    @ObservationIgnored private var noticeTask: Task<Void, Never>?
    var showNotes = false
    /// Whether the bottom page pill is awake; fades after scrolling stops so it does not sit over the bottom line.
    var folioAwake = true
    @ObservationIgnored private var folioTask: Task<Void, Never>?
    var navigator: NavigatorAnchor? {
        didSet {
            if navigator != nil {
                folioTask?.cancel()
                folioAwake = true
            } else {
                wakeFolio()
            }
        }
    }
    var showNavigator: Bool { navigator != nil }
    /// Page the reader jumped away from (via contents, page slider or notes list), offered as a quick jump back.
    var jumpOriginPage: Int?
    /// The scratch sheet beside the book. While it is open, undo and redo act on it.
    var showScratch = false {
        didSet { scratchToggled() }
    }
    var scratchWidth: CGFloat = CGFloat(UserDefaults.standard.object(forKey: "scratch.width") as? Double ?? 360) {
        didSet { UserDefaults.standard.set(Double(scratchWidth), forKey: "scratch.width") }
    }
    @ObservationIgnored let scratchUndo = UndoManager()
    @ObservationIgnored weak var scratchCanvas: ScratchCanvasView?
    /// The Pencil's tool. Nil: the Pencil selects text like a finger. Fingers never draw (except the mouse in the
    /// simulator, which draws whenever a tool is chosen).
    var tool: PenTool? = ToolSettings.tool {
        didSet {
            ToolSettings.tool = tool
            if let oldValue, oldValue != tool { previousTool = oldValue }
            pageInk.toolChanged()
            applyTouchRules()
            if tool == nil { pageInk.saveAll() }
            paletteAt = nil
        }
    }
    /// For the Pencil's "switch to previous tool" double-tap.
    @ObservationIgnored private var previousTool: PenTool?
    var markColor = ToolSettings.markColor { didSet { ToolSettings.markColor = markColor; pageInk.toolChanged() } }
    var inkColor = ToolSettings.inkColor { didSet { ToolSettings.inkColor = inkColor; pageInk.toolChanged() } }
    var underlineStyle = ToolSettings.underlineStyle { didSet { ToolSettings.underlineStyle = underlineStyle } }
    var highlighterFreehand = ToolSettings.highlighterFreehand {
        didSet { ToolSettings.highlighterFreehand = highlighterFreehand; pageInk.toolChanged() }
    }
    /// The mark being drawn: lines in reader coordinates, shown live under the Pencil.
    var markPreview: MarkPreview?
    /// Whether the current tool marks text live (so the page canvas stays out of the way).
    var marksLive: Bool { tool?.snapsToText(freehand: highlighterFreehand) ?? false }
    /// Fingers use the tool too (no Pencil at hand). From Settings, by default the system's "Only Draw with
    /// Apple Pencil"; re-read when Settings closes or the app comes back, since either may have changed it.
    private(set) var fingersDraw = ToolSettings.fingersDraw {
        didSet { applyTouchRules() }
    }

    func refreshFingerInput() {
        let now = ToolSettings.fingersDraw
        if now != fingersDraw { fingersDraw = now }
    }

    func applyTouchRules() {
        (pdfView as? ReaderPDFView)?.reserveTouches(tool: tool != nil, fingersDraw: fingersDraw)
        pageInk.toolChanged()
    }

    var showToolHint = !ToolSettings.seenHint
    /// Mirrors the undo manager for the tray's buttons.
    var canUndo = false
    var canRedo = false
    /// Where a Pencil squeeze opened the tool palette, in reader coordinates.
    var paletteAt: CGPoint?
    /// Pencil hover position, for the tool preview ring.
    var hoverPoint: CGPoint?
    /// The selection came from a lasso; we draw it ourselves since PDFKit may not show selections set in code.
    private(set) var selectionFromPencil = false

    /// Tapping the current tool puts it down; tapping another picks it up.
    func select(_ tool: PenTool) {
        self.tool = self.tool == tool ? nil : tool
        dismissToolHint()
    }

    func dismissToolHint() {
        guard showToolHint else { return }
        showToolHint = false
        ToolSettings.seenHint = true
    }

    /// Double-tap on the Pencil barrel, following the system setting.
    func pencilTapped(_ action: UIPencilPreferredAction) {
        switch action {
        case .switchEraser: tool = tool == .eraser ? (previousTool ?? .pen) : .eraser
        case .switchPrevious: tool = previousTool ?? (tool == nil ? .highlighter : nil)
        case .showColorPalette, .showContextualPalette: paletteAt = paletteAt == nil ? hoverPoint ?? defaultPalettePoint : nil
        default: break
        }
    }

    /// Squeeze on Apple Pencil Pro: the tool palette at the tip, or the system's other squeeze actions.
    func pencilSqueezed(at point: CGPoint?, action: UIPencilPreferredAction) {
        switch action {
        case .showContextualPalette, .showColorPalette: paletteAt = paletteAt == nil ? (point ?? defaultPalettePoint) : nil
        case .switchEraser, .switchPrevious: pencilTapped(action)
        default: break
        }
    }

    private var defaultPalettePoint: CGPoint {
        CGPoint(x: (pdfView?.bounds.width ?? 600) / 2, y: (pdfView?.bounds.height ?? 800) / 3)
    }

    /// The selection a lasso made: shows the selection menu.
    func selectFromPencil(_ selection: PDFSelection) {
        pdfView?.currentSelection = selection
        selectionChanged(selection)
        selectionFromPencil = true
    }

    /// The eraser passed over a point: remove plain marks there. A mark with a note keeps its answer (the
    /// eraser is too easy to sweep across a paid-for reply); the reader is told where to delete it instead.
    func eraseMark(at point: CGPoint) {
        guard let id = annotation(at: point), let record = annotation(id), record.kind != .ink else { return }
        guard !record.hasNote else {
            show(notice: String(localized: "带批注的划线不会被擦掉，点开卡片用垃圾桶删除"))
            return
        }
        withAnimation(.smooth(duration: 0.15)) { delete(id) }
    }

    /// A short line at the bottom of the page that fades on its own. Repeats while it shows are ignored.
    func show(notice text: String) {
        guard notice != text else { return }
        withAnimation(.smooth(duration: 0.2)) { notice = text }
        AccessibilityNotification.Announcement(text).post()
        noticeTask?.cancel()
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.5))
            guard !Task.isCancelled else { return }
            withAnimation(.smooth(duration: 0.3)) { self?.notice = nil }
        }
    }

    init(book: Book, document: PDFDocument, context: ModelContext, aiSettings: AISettings = .shared) {
        self.book = book
        self.document = document
        self.outline = OutlineEntry.extract(from: document)
        self.context = context
        self.aiSettings = aiSettings
        reload()
        pageInk.model = self
    }

    // MARK: - Annotations

    func reload() {
        annotations = (book.annotations ?? []).sorted {
            guard let a = $0.anchor, let b = $1.anchor else { return $0.createdAt < $1.createdAt }
            return a.readingOrder < b.readingOrder
        }
        passages = Dictionary(uniqueKeysWithValues: annotations.compactMap { record in
            guard case .pdf(let a)? = record.anchor else { return nil }
            return (record.id, a)
        })
        recompute()
    }

    func annotation(_ id: UUID) -> AnnotationRecord? { annotations.first { $0.id == id } }

    var notes: [AnnotationRecord] { annotations.filter(\.hasNote) }

    func isOpen(_ id: UUID) -> Bool {
        switch mode {
        case .review: !collapsed.contains(id)
        case .reading: peeked.contains(id)
        }
    }

    func toggle(_ id: UUID) {
        // With a conversation open, another note's tab switches the conversation to that note.
        if let expanded, expanded != id, annotation(id)?.hasNote == true {
            openConversation(id)
            return
        }
        // A digest opens up first; only the card shown in full folds away.
        if isDigest(id) {
            focused = id
            return
        }
        switch mode {
        case .review: if collapsed.contains(id) { collapsed.remove(id) } else { collapsed.insert(id) }
        case .reading: if peeked.contains(id) { peeked.remove(id) } else { peeked.insert(id) }
        }
        if !isOpen(id), expanded == id { expanded = nil }
        focused = isOpen(id) ? id : nil
    }

    /// In review, cards floating on the page are cut down to a few lines, except the one in focus, so a page's notes
    /// can be read together without covering each other.
    func isDigest(_ id: UUID) -> Bool { mode == .review && cardsFloat && isOpen(id) && focused != id }

    /// Folds a card down to its tab.
    func fold(_ id: UUID) {
        switch mode {
        case .review: collapsed.insert(id)
        case .reading: peeked.remove(id)
        }
        if focused == id { focused = nil }
    }

    /// Opens a note in full: its conversation in the side column.
    func expand(_ id: UUID) { openConversation(id) }

    /// Closes floating cards and the side column opened while reading. Returns false if nothing was open.
    @discardableResult
    func foldAll() -> Bool {
        guard expanded != nil || (mode == .reading && !peeked.isEmpty) else { return false }
        expanded = nil
        composeOnOpen = false
        if mode == .reading { peeked.removeAll() }
        focused = nil
        return true
    }

    /// Marks the selection. The same words in the same style keep their one mark (recoloured if needed), and with
    /// `merge` plain marks of this colour and style that it overlaps join it.
    @discardableResult
    func highlight(_ selection: PDFSelection, color: HighlightColor, style: MarkStyle = .highlight,
                   merge: Bool = true) -> AnnotationRecord? {
        guard let anchor = Self.anchor(for: selection, in: document) else { return nil }
        if case .pdf(let passage) = anchor {
            if let same = mark(sameTextAs: passage, style: style) {
                if same.color != color { recolor(same.id, color) }
                if selection === self.selection { clearSelection() }
                return same
            }
            if merge, let merged = mergePlainMarks(with: passage, color: color, style: style) {
                if selection === self.selection { clearSelection() }
                return merged
            }
        }
        let record = AnnotationRecord(kind: .highlight, anchor: anchor, color: color)
        if style != .highlight { record.styleRaw = style.rawValue }
        record.book = book
        context.insert(record)
        registerRemoval(of: record.id, name: style == .highlight ? String(localized: "高亮") : String(localized: "划线"))
        // Only end the selection this highlight came from (a margin note may land while another is showing).
        if selection === self.selection { clearSelection() }
        reload()
        return record
    }

    func recolor(_ id: UUID, _ color: HighlightColor) {
        guard let record = annotation(id), record.color != color else { return }
        let old = record.color
        record.colorRaw = color.rawValue
        registerUndo(String(localized: "换颜色")) { $0.recolor(id, old) }
        reload()
    }

    func delete(_ id: UUID) {
        cancelTask(id)
        if let record = annotation(id) {
            let snapshot = AnnotationSnapshot(record)
            registerUndo(String(localized: "删除批注")) { $0.restore(snapshot) }
            context.delete(record)
        }
        focused = nil
        peeked.remove(id)
        if expanded == id { expanded = nil }
        try? context.save()
        // The relationship array updates on save; drop the record locally right away.
        annotations.removeAll { $0.id == id }
        geometry[id] = nil
    }

    /// Takes the AI note off a mark and keeps the mark. Undo brings the note back as it was, without asking again.
    func removeNote(_ id: UUID) {
        guard let record = annotation(id), record.kind == .highlight, record.hasNote else { return }
        cancelTask(id)
        let before = AnnotationSnapshot(record)
        registerUndo(String(localized: "删除批注")) { $0.revert(to: before, name: String(localized: "删除批注")) }
        record.taskRaw = nil
        record.question = nil
        record.replyText = nil
        record.replyStateRaw = nil
        record.replyError = nil
        record.replyModel = nil
        record.thread = []
        record.study = StudyNote()
        peeked.remove(id)
        collapsed.remove(id)
        if expanded == id { expanded = nil }
        focused = nil
        try? context.save()
        reload()
    }

    /// Scrolls to an annotation, closes the notes modal if open, and opens its note. Stepping from note to note
    /// passes `recordOrigin: false`, so it keeps the page the reader first jumped from.
    func reveal(_ id: UUID, recordOrigin: Bool = true) {
        showNotes = false
        guard case .pdf(let a)? = annotation(id)?.anchor else { return }
        if recordOrigin { recordJumpOriginIfNeeded(goingTo: a.pageIndex) }
        focused = id
        if annotation(id)?.hasNote == true {
            if expanded != nil {
                openConversation(id)
            } else {
                peeked.insert(id)
                collapsed.remove(id)
            }
        }
        guard let pdfView, let page = document.page(at: a.pageIndex) else { return }
        let target = a.bounds.isNull ? page.bounds(for: pdfView.displayBox) : a.bounds.insetBy(dx: 0, dy: -120)
        pdfView.go(to: target, on: page)
        wakeFolio()
        DispatchQueue.main.async { self.recompute() }
    }

    var currentPageIndex: Int {
        if let pdfView, let page = pdfView.currentPage {
            let idx = document.index(for: page)
            if idx != NSNotFound { return idx }
        }
        return min(max(book.lastPageIndex, 0), max(document.pageCount - 1, 0))
    }

    private func recordJumpOriginIfNeeded(goingTo destination: Int) {
        let current = currentPageIndex
        if abs(destination - current) >= 1 { jumpOriginPage = current }
    }

    /// Jumps to a zero-based page index, recording the page left behind. Stepping one page at a time passes
    /// `recordOrigin: false`, so it keeps the page the reader first jumped from.
    func goToPage(_ index: Int, recordOrigin: Bool = true) {
        let clamped = min(max(index, 0), max(document.pageCount - 1, 0))
        if recordOrigin { recordJumpOriginIfNeeded(goingTo: clamped) }
        book.lastPageIndex = clamped
        if let pdfView, let page = document.page(at: clamped) {
            let box = page.bounds(for: pdfView.displayBox)
            pdfView.go(to: CGRect(x: box.minX, y: box.maxY - 2, width: box.width, height: 2), on: page)
        }
        wakeFolio()
        DispatchQueue.main.async { self.recompute() }
    }

    /// Returns to the page before the last jump and swaps the origin so the reader can toggle back if needed.
    func returnToOriginPage() {
        guard let origin = jumpOriginPage else { return }
        let here = currentPageIndex
        jumpOriginPage = here == origin ? nil : here
        goToPage(origin, recordOrigin: false)
    }

    /// Keeps the bottom page pill visible while scrolling or tapping, then lets it fade out of the text's way.
    func wakeFolio() {
        if !folioAwake { withAnimation(.easeOut(duration: 0.18)) { folioAwake = true } }
        folioTask?.cancel()
        folioTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Theme.Reader.folioRestDelay))
            guard !Task.isCancelled, let self, !self.showNavigator else { return }
            withAnimation(.easeInOut(duration: 0.35)) { self.folioAwake = false }
        }
    }

    // MARK: - Ink

    /// Free ink on a page (not interpreted as a gesture), stored as one record per page.
    func inkDrawing(page: Int) -> PKDrawing? {
        inkRecord(page: page)?.inkData.flatMap { try? PKDrawing(data: $0) }
    }

    func saveInk(_ drawing: PKDrawing, page: Int) {
        let existing = inkRecord(page: page)
        if drawing.strokes.isEmpty {
            if let existing { context.delete(existing) }
            return
        }
        let record = existing ?? {
            let r = AnnotationRecord(kind: .ink, anchor: .pdf(PDFAnchor(pageIndex: page, rects: [], quote: "")))
            r.book = book
            context.insert(r)
            return r
        }()
        record.inkData = drawing.dataRepresentation()
    }

    private func inkRecord(page: Int) -> AnnotationRecord? {
        allRecords.first { record in
            guard record.kind == .ink, case .pdf(let a)? = record.anchor else { return false }
            return a.pageIndex == page
        }
    }

    /// A question written by hand beside a line: keep the ink on the card and ask about the line.
    func addHandwrittenQuestion(_ ink: PKDrawing, recognized: String, on line: PDFSelection) {
        guard let record = highlight(line, color: .blue, merge: false) else { return }
        record.inkData = ink.dataRepresentation()
        let text = recognized.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty {
            record.question = String(localized: "（没认出手写内容）")
            run(.explain, on: record.id)
            record.question = String(localized: "（没认出手写内容）")
        } else {
            run(.handwritten(text), on: record.id)
        }
    }

    // MARK: - Selection

    func selectionChanged(_ selection: PDFSelection?) {
        let text = selection?.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.selection = text.isEmpty ? nil : selection
        selectionFromPencil = false
        if self.selection != nil { focused = nil }
        recomputeSelectionRect()
    }

    func clearSelection() {
        pdfView?.clearSelection()
        selection = nil
        selectionRect = nil
        selectionLines = []
        selectionFromPencil = false
    }

    // MARK: - Geometry

    /// Converts every anchor and visible page into reader coordinates. Called on scroll, zoom and layout.
    func recompute() {
        guard let pdfView else { return }
        var out: [UUID: NoteGeometry] = [:]
        let visible = Set((pdfView.visiblePages).compactMap { document.index(for: $0) })
        for record in annotations {
            guard case .pdf(let a)? = record.anchor, visible.contains(a.pageIndex),
                  let page = document.page(at: a.pageIndex) else { continue }
            out[record.id] = NoteGeometry(lines: a.rects.map { pdfView.convert($0, from: page) })
        }
        geometry = out
        pageFrames = pdfView.visiblePages.map { pdfView.convert($0.bounds(for: pdfView.displayBox), from: $0) }
        recomputeSelectionRect()
    }

    private func recomputeSelectionRect() {
        guard let pdfView, let selection, let page = selection.pages.first else {
            selectionRect = nil
            selectionLines = []
            return
        }
        selectionRect = pdfView.convert(selection.bounds(for: page), from: page)
        selectionLines = selection.selectionsByLine().filter { $0.pages.first == page }
            .map { pdfView.convert($0.bounds(for: page), from: page) }
    }

    /// A tap on a mark, by finger or Pencil: a note opens or folds its card; a plain mark shows or hides its
    /// actions (colours, translate, explain, ask, delete).
    func tapMark(_ id: UUID) {
        withAnimation(.smooth(duration: 0.25)) {
            if annotation(id)?.hasNote == true {
                toggle(id)
            } else {
                focused = focused == id ? nil : id
            }
        }
    }

    /// The annotation under a point in reader coordinates, if any.
    /// Where marks overlap, the innermost (shortest passage) wins: a word inside its sentence.
    func annotation(at point: CGPoint) -> UUID? {
        geometry.filter { $0.value.lines.contains { $0.insetBy(dx: -4, dy: -4).contains(point) } }
            .map(\.key)
            .min { passageLength($0) < passageLength($1) }
    }

    // MARK: - Helpers

    static func anchor(for selection: PDFSelection, in document: PDFDocument) -> GinkgoCore.Anchor? {
        guard let page = selection.pages.first, let quote = selection.string?.trimmingCharacters(in: .whitespacesAndNewlines),
              !quote.isEmpty else { return nil }
        let lines = selection.selectionsByLine().filter { $0.pages.first == page }
        let rects = lines.map { $0.bounds(for: page) }.filter { $0.width > 0.5 && $0.height > 0.5 }
        let range = selection.range(at: 0, on: page)
        return .pdf(PDFAnchor(pageIndex: document.index(for: page),
                              rects: rects.isEmpty ? [selection.bounds(for: page)] : rects,
                              range: range.location == NSNotFound ? nil : range, quote: quote))
    }

    /// About a paragraph of page text on either side of the passage, for the prompt.
    func surroundingText(of anchor: GinkgoCore.Anchor) -> String {
        guard case .pdf(let a) = anchor, let range = a.range, let page = document.page(at: a.pageIndex),
              let text = page.string as NSString? else { return "" }
        let start = max(0, range.location - 400)
        let end = min(text.length, range.location + range.length + 400)
        return text.substring(with: NSRange(location: start, length: end - start))
            .replacingOccurrences(of: "\n", with: " ")
    }
}

extension HighlightColor {
    var fill: Color { Theme.highlight(self) }

    /// Adaptive ink for labels and connectors, separate from the marker on white PDF paper.
    var ink: Color { Theme.highlightInk(self) }

    var name: String {
        switch self {
        case .yellow: String(localized: "黄")
        case .green: String(localized: "绿")
        case .blue: String(localized: "蓝")
        case .pink: String(localized: "粉")
        case .violet: String(localized: "紫")
        }
    }
}
