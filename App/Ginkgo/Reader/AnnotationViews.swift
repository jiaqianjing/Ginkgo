import GinkgoAI
import GinkgoCore
import PencilKit
import SwiftUI

// MARK: - Marks on the text

/// Highlight marks drawn over the page: a soft marker stroke per line, stronger for the focused annotation and
/// fainter in reading mode.
struct MarksLayer: View {
    let model: ReaderModel

    var body: some View {
        Canvas { ctx, _ in
            if model.selectionFromPencil {
                for line in model.selectionLines {
                    ctx.fill(Path(roundedRect: line.insetBy(dx: -1, dy: -1), cornerRadius: Theme.markRadius),
                             with: .color(Theme.accent.opacity(Theme.Mark.selectionOpacity)))
                }
            }
            for record in model.annotations {
                guard let g = model.geometry[record.id] else { continue }
                let focused = model.focused == record.id
                let opacity = focused ? Theme.markFocusOpacity : (model.mode == .reading ? Theme.markReadingOpacity : Theme.markReviewOpacity)
                // A highlight inside this one keeps its own colour: this one is drawn as separate strokes around it.
                let holes = record.style == .highlight ? model.innerHighlights(of: record.id).flatMap { model.geometry[$0]?.lines ?? [] } : []
                // A rule inside a highlight skips its focus wash, which would double the colour under the word.
                let insideHighlight = record.style != .highlight
                    && model.passages[record.id].flatMap { model.enclosingMark(of: $0, style: .highlight) } != nil
                MarkPainter.paint(&ctx, lines: MarkPainter.segments(of: g.lines, around: holes), style: record.style,
                                  color: record.color, opacity: opacity, focused: focused && !insideHighlight)
                if record.style == .highlight, focused || (record.hasNote && model.isOpen(record.id)) {
                    for line in g.lines {
                        var p = Path()
                        p.move(to: CGPoint(x: line.minX, y: line.maxY + 1))
                        p.addLine(to: CGPoint(x: line.maxX, y: line.maxY + 1))
                        ctx.stroke(p, with: .color(record.color.ink.opacity(Theme.Mark.underlineOpacity)), lineWidth: Theme.Mark.underlineWidth)
                    }
                }
            }
            // The mark being drawn, following the text under the Pencil.
            if let preview = model.markPreview {
                MarkPainter.paint(&ctx, lines: preview.lines, style: preview.style, color: preview.color,
                                  opacity: Theme.markFocusOpacity, focused: false)
            }
        }
        .blendMode(.multiply)
        .overlay {
            // PencilKit previews its pen tip and eraser directly on the page canvas.
            if let tool = model.tool, tool != .pen, tool != .eraser, let p = model.hoverPoint {
                Circle()
                    .strokeBorder(tool.usesMarkColor ? Theme.markLine(model.markColor) : Theme.accent, lineWidth: 1.5)
                    .frame(width: Theme.hoverRing, height: Theme.hoverRing)
                    .position(p)
            }
        }
    }
}

/// How marks look on the page, sized from the line height so they scale with zoom. A highlight is a marker pass:
/// a soft band over the x-height with rounded ends. Rules sit on the baseline, not at the bottom of the line box.
enum MarkPainter {
    /// An outer highlight's lines split around the inner highlights on them, so the outer stroke stops just short
    /// of each inner one, rounded like any marker end, instead of the two overlapping at the join.
    static func segments(of lines: [CGRect], around holes: [CGRect]) -> [CGRect] {
        guard !holes.isEmpty else { return lines }
        return lines.flatMap { line -> [CGRect] in
            let h = line.height
            // Room for both strokes' overhang at the join, plus a hairline gap.
            let clearance = h * Theme.Marker.overhang * 2 + Theme.Marker.joinGap
            let onLine = holes.filter { $0.intersection(line).height > min($0.height, h) / 2 }.sorted { $0.minX < $1.minX }
            var pieces: [CGRect] = []
            var start = line.minX
            for hole in onLine {
                let end = hole.minX - clearance
                if end - start > Theme.Marker.minPiece { pieces.append(CGRect(x: start, y: line.minY, width: end - start, height: h)) }
                start = max(start, hole.maxX + clearance)
            }
            if line.maxX - start > Theme.Marker.minPiece { pieces.append(CGRect(x: start, y: line.minY, width: line.maxX - start, height: h)) }
            return pieces
        }
    }

    static func paint(_ ctx: inout GraphicsContext, lines: [CGRect], style: MarkStyle, color: HighlightColor,
                      opacity: Double, focused: Bool) {
        for line in lines {
            let h = line.height
            switch style {
            case .highlight:
                let band = CGRect(x: line.minX - h * Theme.Marker.overhang, y: line.minY + h * Theme.Marker.topInset,
                                  width: line.width + h * Theme.Marker.overhang * 2,
                                  height: h * (1 - Theme.Marker.topInset - Theme.Marker.bottomInset))
                ctx.fill(Path(roundedRect: band, cornerRadius: band.height * Theme.Marker.roundness),
                         with: .color(color.fill.opacity(opacity)))
            case .underline, .squiggly:
                if focused {
                    ctx.fill(Path(roundedRect: line.insetBy(dx: -1.5, dy: -0.5), cornerRadius: Theme.markRadius),
                             with: .color(color.fill.opacity(Theme.Rule.focusFillOpacity)))
                }
                let y = line.maxY - h * Theme.Rule.baseline
                let width = min(max(h * Theme.Rule.relativeWidth, Theme.Rule.minWidth), Theme.Rule.maxWidth)
                var p = Path()
                if style == .squiggly {
                    p.addWave(from: CGPoint(x: line.minX, y: y), to: CGPoint(x: line.maxX, y: y),
                              amplitude: max(h * Theme.Rule.waveAmplitude, 1), wavelength: max(h * Theme.Rule.waveLength, 4))
                } else {
                    p.move(to: CGPoint(x: line.minX, y: y))
                    p.addLine(to: CGPoint(x: line.maxX, y: y))
                }
                ctx.stroke(p, with: .color(Theme.markLine(color).opacity(Theme.Rule.opacity)),
                           style: StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round))
            }
        }
    }
}

// MARK: - Note card

/// One AI note: what was asked, the answer as it streams in, and the follow-up rounds under it.
/// Translations of a language the reader is learning add a word card, or key expressions and a grammar walk-through.
struct NoteCard: View {
    let model: ReaderModel
    let record: AnnotationRecord
    var width: CGFloat
    var floating = false
    /// Floating on the page: long answers are cut short and offer to open in the side column.
    var compact = false
    /// One of several cards floating in review mode: a few lines only; a tap opens the card.
    var digest = false
    /// Off in the conversation panel, which lays out the follow-up rounds itself and has its own surface.
    var showsThread = true
    private var embedded: Bool { !showsThread }
    @State private var quoteTruncated = false
    @State private var answerTruncated = false
    @State private var showEarlier = false

    private var activity: NoteActivity? { model.busy[record.id] }
    private var study: StudyNote { record.study }
    private var thread: [FollowUp] { record.thread }
    private var working: Bool { record.replyState == .pending || record.replyState == .streaming || activity != nil }
    private var canFollowUp: Bool { record.replyState == .done && activity == nil }
    private var isTranslation: Bool { record.taskRaw == AITask.translate.tag }
    private var showsRetranslateInFooter: Bool { isTranslation && record.replyState != .failed && record.replyError == nil }

    /// Parts the floating card leaves for the full view.
    private var hidesParts: Bool {
        compact && ((study.keyItems?.items.count ?? 0) > NoteParts.compactKeyItems || study.analysis != nil || !thread.isEmpty)
    }
    private var truncated: Bool { quoteTruncated || (compact && (answerTruncated || hidesParts)) }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.rhythm) {
            header
            if digest { digestBody } else { fullBody }
        }
        .padding(.leading, embedded ? Theme.Space.medium : Theme.cardInset)
        .padding(.trailing, embedded ? 0 : Theme.cardInset)
        .padding(.vertical, embedded ? Theme.Space.tiny : Theme.cardInset)
        .frame(width: width, alignment: .leading)
        .background {
            if !embedded {
                RoundedRectangle(cornerRadius: Theme.cardRadius)
                    .fill(Theme.card)
                    .shadow(color: floating ? Theme.Card.floatingShadow : Theme.Card.marginShadow,
                            radius: floating ? Theme.floatingShadow : Theme.Card.marginRadius,
                            y: floating ? Theme.Card.floatingY : Theme.Card.marginY)
            }
        }
        .overlay(alignment: .leading) {
            RoundedRectangle(cornerRadius: Theme.Card.ruleRadius)
                .fill(record.color.ink.opacity(Theme.Card.ruleOpacity))
                .frame(width: Theme.noteRuleWidth)
                .padding(.vertical, embedded ? Theme.Space.tiny : Theme.cardInset)
        }
        .overlay {
            if !embedded, model.focused == record.id {
                RoundedRectangle(cornerRadius: Theme.cardRadius)
                    .strokeBorder(record.color.ink.opacity(Theme.Card.focusOpacity), lineWidth: Theme.Card.borderWidth)
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: Theme.cardRadius))
        .onTapGesture { withAnimation(.smooth(duration: 0.2)) { model.focused = record.id } }
        .contextMenu { noteActions }
    }

    /// The question and the first lines of the answer. Text is not selectable here, so a tap anywhere opens the card.
    @ViewBuilder private var digestBody: some View {
        if let q = record.question, !q.isEmpty {
            Text(q).font(Theme.questionFont).foregroundStyle(Theme.ink).lineLimit(1)
        } else if let data = record.inkData, let ink = try? PKDrawing(data: data) {
            InkImage(drawing: ink, maxWidth: width - Theme.cardInset * 2)
                .modifier(NoteInkAppearance())
        }
        if record.replyState == .failed || record.replyState == .pending {
            answer
        } else if let word = study.word {
            Text("\(Text(word.term ?? "").font(Theme.Card.translationFont.weight(.semibold)))  \(Text(word.contextMeaning ?? word.senses?.first?.meaning ?? "").foregroundStyle(Theme.secondaryInk))")
                .font(Theme.noteFont)
                .foregroundStyle(Theme.ink)
                .lineLimit(Theme.Card.digestLines)
        } else if let text = record.replyText {
            Text(text)
                .font(isTranslation ? Theme.Card.translationFont : Theme.noteFont)
                .lineSpacing(Theme.lineSpacing)
                .foregroundStyle(Theme.ink)
                .lineLimit(Theme.Card.digestLines)
        }
    }

    @ViewBuilder private var fullBody: some View {
        parentLink
        if isTranslation, let quote = record.anchor?.quote, !quote.isEmpty {
            VStack(alignment: .leading, spacing: Theme.Space.tiny) {
                NoteParts.heading(String(localized: "原文"))
                    .accessibilityAddTraits(.isHeader)
                Text(quote)
                    .font(Theme.Card.sourceFont)
                    .foregroundStyle(Theme.secondaryInk)
                    .modifier(NoteLineLimit(lines: showsThread ? 3 : nil, truncated: $quoteTruncated))
                    .textSelection(.enabled)
            }
            NoteParts.divider
        }
        if let data = record.inkData, let ink = try? PKDrawing(data: data) {
            InkImage(drawing: ink, maxWidth: width - Theme.cardInset * 2)
                .modifier(NoteInkAppearance())
            if let q = record.question, !q.isEmpty {
                Text("“\(q)”").font(Theme.captionFont).foregroundStyle(Theme.secondaryInk)
            }
        } else if let q = record.question, !q.isEmpty {
            Text(q)
                .font(Theme.questionFont)
                .foregroundStyle(Theme.ink)
        }
        answer
        if isTranslation, record.replyState == .done, let error = record.replyError {
            failure(String(localized: "重新翻译失败，已保留上次译文。\(error)"))
        }
        if record.replyState == .done { studyParts }
        childLinks
        if showsThread { followUps }
        footer
    }

    /// The card's actions, behind both the ⋯ button and a long press.
    @ViewBuilder private var noteActions: some View {
        if let text = record.replyText {
            Button("复制回答", systemImage: "doc.on.doc") { UIPasteboard.general.string = text }
        }
        if canFollowUp {
            Button("追问", systemImage: "arrow.turn.down.right") { withAnimation(.smooth(duration: 0.3)) { model.openConversation(record.id, compose: true) } }
        }
        Menu("换颜色", systemImage: "paintpalette") { colorChoices }
        if isTranslation {
            retranslateButton
        } else {
            Button("重新回答", systemImage: "arrow.clockwise") { model.retry(record.id) }
        }
        Button("收起", systemImage: "chevron.up") {
            withAnimation {
                if embedded { model.closeConversation() } else { model.fold(record.id) }
            }
        }
        Divider()
        if record.kind == .highlight {
            Button("删除批注，保留划线", systemImage: "text.badge.minus", role: .destructive) {
                withAnimation { model.removeNote(record.id) }
            }
            Button("删除划线和批注", systemImage: "trash", role: .destructive) { withAnimation { model.delete(record.id) } }
        } else {
            Button("删除批注", systemImage: "trash", role: .destructive) { withAnimation { model.delete(record.id) } }
        }
    }

    private var retranslateButton: some View {
        Button("重新翻译", systemImage: "arrow.clockwise") { model.retry(record.id) }
            .disabled(activity != nil)
    }

    /// A word card names the sentence it was looked up in; a tap opens that sentence's card.
    @ViewBuilder private var parentLink: some View {
        if let parent = model.parentNote(of: record.id), let quote = parent.anchor?.quote {
            Button { withAnimation(.smooth(duration: 0.25)) { model.reveal(parent.id, recordOrigin: false) } } label: {
                Label("在「\(NoteParts.excerpt(quote))」这句里", systemImage: "arrow.up.left")
                    .font(Theme.captionFont)
                    .foregroundStyle(Theme.secondaryInk)
                    .lineLimit(1)
            }
            .buttonStyle(.plain)
            .accessibilityHint("打开这句话的批注")
        }
    }

    /// A sentence card lists the words looked up inside it; a tap opens that word's card.
    @ViewBuilder private var childLinks: some View {
        let children = model.childNotes(of: record.id)
        if !children.isEmpty {
            VStack(alignment: .leading, spacing: Theme.Space.compact) {
                NoteParts.heading(String(localized: "句中查过"))
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: Theme.Space.compact) {
                        ForEach(children, id: \.id) { child in
                            Button { withAnimation(.smooth(duration: 0.25)) { model.reveal(child.id, recordOrigin: false) } } label: {
                                Text(NoteParts.excerpt(child.anchor?.quote ?? ""))
                                    .font(Theme.captionFont)
                                    .foregroundStyle(child.color.ink)
                                    .padding(.horizontal, Theme.Space.small)
                                    .padding(.vertical, Theme.Space.tiny)
                                    .background(Capsule().fill(child.color.fill.opacity(Theme.Card.chipOpacity)))
                            }
                            .buttonStyle(.plain)
                            .accessibilityHint("打开这个词的批注")
                        }
                    }
                }
            }
        }
    }

    /// Quiet header: colour dot & task badge on the left (tapping opens colour choices), status & menu on the right.
    private var header: some View {
        HStack(spacing: Theme.Space.compact) {
            Menu { colorChoices } label: {
                HStack(spacing: Theme.Space.compact) {
                    Circle().fill(record.color.ink).frame(width: Theme.Card.dotSize, height: Theme.Card.dotSize)
                    Text(record.taskLabel)
                        .font(Theme.labelFont)
                        .foregroundStyle(record.color.ink)
                }
                .frame(minHeight: Theme.Card.dotHit)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.vertical, -(Theme.Card.dotHit - 16) / 2)
            .accessibilityLabel("\(record.taskLabel)，换颜色，现在是\(record.color.name)色")
            Spacer(minLength: 0)
            if working { ThinkingDots(color: record.color.ink) }
            if model.focused == record.id {
                ViewThatFits(in: .horizontal) {
                    quickColors
                    EmptyView()
                }
                .transition(.opacity)
            }
            Menu { noteActions } label: {
                Image(systemName: "ellipsis")
                    .font(Theme.labelFont)
                    .foregroundStyle(Theme.secondaryInk)
                    .frame(width: Theme.Card.dotHit, height: Theme.Card.dotHit)
                    .contentShape(Rectangle())
            }
            .padding(-Theme.Space.compact)
            .accessibilityLabel("更多操作")
        }
    }

    /// On the card in focus: the colours, one tap each. Deleting stays in ⋯, away from a stray tap.
    private var quickColors: some View {
        HStack(spacing: 0) {
            ForEach(HighlightColor.allCases, id: \.self) { color in
                let selected = record.color == color
                Button { withAnimation(.smooth(duration: 0.2)) { model.recolor(record.id, color) } } label: {
                    Circle().fill(color.fill)
                        .overlay {
                            Circle().strokeBorder(color.ink.opacity(selected ? Theme.Swatch.selectedOpacity : Theme.Swatch.idleOpacity),
                                                  lineWidth: selected ? Theme.Swatch.selectedBorder : Theme.Swatch.idleBorder)
                        }
                        .frame(width: Theme.Card.swatch, height: Theme.Card.swatch)
                        .frame(width: Theme.Card.swatchHit, height: Theme.Card.dotHit)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("\(color.name)色")
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .buttonStyle(.plain)
        .fixedSize()
        .padding(.vertical, -(Theme.Card.dotHit - 16) / 2)
    }

    @ViewBuilder private var colorChoices: some View {
        ForEach(HighlightColor.allCases, id: \.self) { color in
            Button { withAnimation(.smooth(duration: 0.2)) { model.recolor(record.id, color) } } label: {
                if record.color == color { Label("\(color.name)色", systemImage: "checkmark") } else { Text("\(color.name)色") }
            }
        }
    }

    @ViewBuilder private var answer: some View {
        switch record.replyState {
        case .failed:
            if model.needsKey {
                failure(String(localized: "还没有填写 API key。填好后会自动继续。"), color: Theme.secondaryInk)
            } else {
                failure(record.replyError ?? String(localized: "没有拿到回答。"))
            }
        case .pending:
            Text("正在思考…").font(Theme.footnoteFont).foregroundStyle(Theme.secondaryInk)
        default:
            if let word = study.word {
                WordCardView(card: word)
            } else if let text = record.replyText {
                VStack(alignment: .leading, spacing: Theme.Space.tiny) {
                    if isTranslation, !text.isEmpty {
                        NoteParts.heading(String(localized: "译文"))
                            .accessibilityAddTraits(.isHeader)
                    }
                    Text(text)
                        .font(isTranslation ? Theme.Card.translationFont : Theme.noteFont)
                        .lineSpacing(Theme.lineSpacing)
                        .foregroundStyle(Theme.ink)
                        .modifier(NoteLineLimit(lines: compact ? Theme.Card.compactLines : nil, truncated: $answerTruncated))
                        .textSelection(.enabled)
                }
            }
        }
    }

    /// What went wrong and the way out: filling in the key when that is what's missing, else trying again.
    private func failure(_ message: String, color: Color = Theme.error) -> some View {
        VStack(alignment: .leading, spacing: Theme.rhythm) {
            Text(message)
                .font(Theme.footnoteFont)
                .foregroundStyle(color)
            HStack {
                if model.needsKey {
                    Button { model.fixKey(for: record.id) } label: {
                        // The accent is light in dark mode, so the label takes the card's colour rather than white.
                        Text("填写 API key").foregroundStyle(Theme.card)
                    }
                        .buttonStyle(.borderedProminent)
                        .tint(Theme.accent)
                } else {
                    if isTranslation {
                        retranslateButton
                    } else {
                        Button("重试") { model.retry(record.id) }
                    }
                    if record.replyError?.contains("API key") == true {
                        Button("打开设置") { model.fixKey(for: record.id) }
                    }
                }
            }
            .font(Theme.actionFont)
            .buttonStyle(.bordered)
        }
    }

    /// Key expressions, then the grammar walk-through or the button that asks for it.
    @ViewBuilder private var studyParts: some View {
        if let items = study.keyItems?.items, !items.isEmpty {
            KeyItemsView(items: compact ? Array(items.prefix(NoteParts.compactKeyItems)) : items)
        }
        if activity == .keyItems {
            NoteParts.progress(String(localized: "正在找重点表达…"))
        } else if let error = study.keyItemsError {
            NoteParts.failure(String(localized: "重点表达没拿到：\(error)")) { model.retryKeyItems(record.id) }
        }
        if activity == .analysis {
            NoteParts.progress(String(localized: "正在分析句子…"))
        } else if let analysis = study.analysis {
            if !compact {
                NoteParts.divider
                AnalysisView(analysis: analysis)
            }
        } else if let error = study.analysisError {
            NoteParts.failure(String(localized: "分析没拿到：\(error)")) { model.analyze(record.id) }
        } else if study.keyItems?.analysisWorthy == true, activity == nil {
            Button { model.analyze(record.id) } label: {
                Label {
                    Text("语法分析") + Text(study.keyItems?.analysisHint.flatMap { $0.isEmpty ? nil : " · \($0)" } ?? "")
                        .foregroundStyle(Theme.secondaryInk)
                } icon: {
                    Image(systemName: "text.line.first.and.arrowtriangle.forward")
                }
                .font(Theme.actionFont)
                .foregroundStyle(record.color.ink)
                .lineLimit(1)
            }
            .buttonStyle(.plain)
        }
    }

    /// Follow-up rounds. The floating card shows the latest; the full view folds all but the latest.
    @ViewBuilder private var followUps: some View {
        if !thread.isEmpty {
            let earlier = thread.count - 1
            let shown = compact || (!showEarlier && earlier > 0) ? Array(thread.suffix(1)) : thread
            NoteParts.divider
            if !compact, earlier > 0 {
                Button { withAnimation(.smooth(duration: 0.2)) { showEarlier.toggle() } } label: {
                    Label(showEarlier ? "收起前 \(earlier) 轮" : "前 \(earlier) 轮追问",
                          systemImage: showEarlier ? "chevron.up" : "chevron.down")
                        .font(Theme.captionFont)
                        .foregroundStyle(Theme.secondaryInk)
                }
                .buttonStyle(.plain)
            }
            ForEach(Array(shown.enumerated()), id: \.offset) { offset, turn in
                FollowUpView(turn: turn, waiting: offset == shown.count - 1 && activity == .followUp,
                             lineLimit: compact ? Theme.Card.compactLines : nil,
                             retry: offset == shown.count - 1 ? { model.retryFollowUp(record.id) } : nil)
            }
        }
    }

    private var showsExpand: Bool { showsThread && truncated }

    @ViewBuilder private var footer: some View {
        if showsRetranslateInFooter || (showsThread && canFollowUp) || showsExpand {
            VStack(alignment: .leading, spacing: 0) {
                NoteParts.divider
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: Theme.Space.generous) {
                        replyActions
                        if showsExpand {
                            Spacer(minLength: 0)
                            expandButton
                        }
                    }
                    VStack(alignment: .leading, spacing: 0) {
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: Theme.Space.generous) { replyActions }
                            VStack(alignment: .leading, spacing: 0) { replyActions }
                        }
                        if showsExpand { expandButton }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .font(Theme.actionFont)
                .buttonStyle(NoteFooterButtonStyle())
            }
        }
    }

    @ViewBuilder private var replyActions: some View {
        if showsThread, canFollowUp {
            Button { withAnimation(.smooth(duration: 0.3)) { model.openConversation(record.id, compose: true) } } label: {
                Label("追问", systemImage: "bubble.left")
                    .padding(.horizontal, Theme.Space.medium)
                    .padding(.vertical, Theme.Space.compact)
                    .foregroundStyle(Theme.accent)
                    .background(Theme.accent.opacity(0.09), in: Capsule())
            }
        }
        if showsRetranslateInFooter {
            retranslateButton.foregroundStyle(Theme.secondaryInk)
        }
    }

    private var expandButton: some View {
        Button { withAnimation(.smooth(duration: 0.3)) { model.expand(record.id) } } label: {
            HStack(spacing: Theme.Space.small) {
                Text("展开全文")
                Image(systemName: "chevron.forward").font(Theme.captionFont)
            }
            .foregroundStyle(Theme.ink)
        }
    }
}

/// Keep each action easy to tap without giving a reading note a full toolbar.
private struct NoteFooterButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(minWidth: 44, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
            .opacity(isEnabled ? (configuration.isPressed ? 0.65 : 1) : 0.45)
    }
}

/// Offers the full note when either the passage or the answer wraps past its preview.
private struct NoteLineLimit: ViewModifier {
    let lines: Int?
    @Binding var truncated: Bool

    func body(content: Content) -> some View {
        content
            .lineLimit(lines)
            .fixedSize(horizontal: false, vertical: true)
            .background {
                if lines != nil {
                    GeometryReader { visible in
                        let visibleHeight = visible.size.height
                        content
                            .lineLimit(nil)
                            .fixedSize(horizontal: false, vertical: true)
                            .hidden()
                            .onGeometryChange(for: Bool.self) { full in
                                full.size.height > visibleHeight + 1
                            } action: { truncated = $0 }
                    }
                }
            }
    }
}

struct ThinkingDots: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var color: Color
    var body: some View {
        TimelineView(.animation(minimumInterval: Theme.Thinking.interval, paused: reduceMotion)) { context in
            let step = reduceMotion ? 0 : Int(context.date.timeIntervalSinceReferenceDate * 3) % 3
            HStack(spacing: Theme.Space.tiny) {
                ForEach(0..<3) { i in
                    Circle().fill(color.opacity(i == step ? Theme.Thinking.activeOpacity : Theme.Thinking.idleOpacity)).frame(width: Theme.Thinking.size, height: Theme.Thinking.size)
                }
            }
        }
    }
}

// MARK: - Style A: margin column

/// Cards in the margin column, each level with its line and pushed down when they would overlap.
/// In reading mode only a small tick marks each note; tapping it opens the card.
struct SidenoteColumn: View {
    let model: ReaderModel
    let layout: ReaderLayout

    var body: some View {
        let tops = positions()
        ZStack(alignment: .topLeading) {
            ForEach(model.notes, id: \.id) { record in
                if let g = model.geometry[record.id], let top = tops[record.id] {
                    if model.isOpen(record.id) {
                        NoteCard(model: model, record: record, width: layout.cardWidth)
                            .onGeometryChange(for: CGFloat.self, of: \.size.height) { model.cardHeights[record.id] = $0 }
                            .offset(x: layout.pageWidth + layout.columnInset, y: top)
                            .transition(.opacity.combined(with: .move(edge: .trailing)))
                    } else {
                        NoteTab(record: record) { withAnimation(.smooth(duration: 0.25)) { model.toggle(record.id) } }
                            .offset(x: layout.pageWidth + layout.columnInset, y: g.first.minY - 4)
                    }
                }
            }
        }
    }

    private func positions() -> [UUID: CGFloat] {
        let items = model.notes.compactMap { r -> MarginLayout.Item<UUID>? in
            guard let g = model.geometry[r.id] else { return nil }
            let h = model.isOpen(r.id) ? (model.cardHeights[r.id] ?? 90) : Theme.Tab.height
            return .init(id: r.id, anchorY: g.first.minY - 8, height: h)
        }
        return MarginLayout.stack(items, gap: 12)
    }
}

/// Thin curves from the end of a passage's last line to its open card.
struct ConnectorLayer: View {
    let model: ReaderModel
    let layout: ReaderLayout

    var body: some View {
        let items = model.notes.compactMap { r -> MarginLayout.Item<UUID>? in
            guard let g = model.geometry[r.id] else { return nil }
            let h = model.isOpen(r.id) ? (model.cardHeights[r.id] ?? 90) : 22
            return .init(id: r.id, anchorY: g.first.minY - 8, height: h)
        }
        let tops = MarginLayout.stack(items, gap: 12)
        Canvas { ctx, _ in
            for record in model.notes where model.isOpen(record.id) {
                guard let g = model.geometry[record.id], let top = tops[record.id] else { continue }
                let start = CGPoint(x: g.first.maxX + 4, y: g.first.midY)
                let end = CGPoint(x: layout.pageWidth + layout.columnInset, y: top + 20)
                var p = Path()
                p.move(to: start)
                p.addCurve(to: end, control1: CGPoint(x: start.x + 60, y: start.y),
                           control2: CGPoint(x: end.x - 60, y: end.y))
                let strong = model.focused == record.id
                ctx.stroke(p, with: .color(record.color.ink.opacity(strong ? Theme.Connector.focusedOpacity : Theme.Connector.idleOpacity)), lineWidth: strong ? Theme.Connector.focusedWidth : Theme.Connector.idleWidth)
            }
        }
    }
}

/// A small tab on the page edge for each note, like a sticky flag in a book: its colour and what kind of note it is.
struct NoteTab: View {
    let record: AnnotationRecord
    var active = false
    /// A tap folds the card away. Off while the card is only a digest, which a tap opens.
    var closes = true
    var action: () -> Void

    private var symbol: String {
        if record.inkData != nil { return "pencil.and.scribble" }
        switch record.taskRaw {
        case "translate": return "character.bubble"
        case "explain": return "text.magnifyingglass"
        default: return "questionmark"
        }
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(Theme.Tab.font)
                .foregroundStyle(record.color.ink)
                .frame(width: Theme.Tab.width, height: Theme.Tab.height)
                .background {
                    UnevenRoundedRectangle(topLeadingRadius: Theme.Tab.radius, bottomLeadingRadius: Theme.Tab.radius,
                                           bottomTrailingRadius: Theme.Tab.tipRadius, topTrailingRadius: Theme.Tab.tipRadius)
                        .fill(record.color.fill.opacity(active ? Theme.Tab.activeOpacity : Theme.Tab.idleOpacity))
                        .shadow(color: Theme.Tab.shadow, radius: Theme.Tab.shadowRadius, y: 1)
                }
                .overlay(alignment: .trailing) {
                    Rectangle().fill(record.color.ink.opacity(Theme.Tab.edgeOpacity)).frame(width: Theme.Tab.edgeWidth)
                }
                .clipShape(UnevenRoundedRectangle(topLeadingRadius: Theme.Tab.radius, bottomLeadingRadius: Theme.Tab.radius,
                                                  bottomTrailingRadius: Theme.Tab.tipRadius, topTrailingRadius: Theme.Tab.tipRadius))
                .frame(width: Theme.Tab.hitWidth, height: Theme.Tab.hitHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .offset(x: -(Theme.Tab.hitWidth - Theme.Tab.width) / 2,
                y: -(Theme.Tab.hitHeight - Theme.Tab.height) / 2)
        .accessibilityLabel(active && closes ? "收起\(record.taskLabel)批注" : "打开\(record.taskLabel)批注")
    }
}

// MARK: - Style B: folded marks

/// Portrait (and reading mode in wide windows): a coloured tab in the page's right margin for each note; tapping it
/// opens a card that floats near the passage. Tabs on the same or adjacent lines stack so none hide behind another.
struct FoldedNotesLayer: View {
    let model: ReaderModel
    let layout: ReaderLayout

    var body: some View {
        let tops = positions()
        let tabs = Self.tabPositions(for: model.notes.map(\.id), geometry: model.geometry)
        ZStack(alignment: .topLeading) {
            floatingConnectors(tops: tops)
                .allowsHitTesting(false)
            ForEach(model.notes, id: \.id) { record in
                if let g = model.geometry[record.id], let page = pageFrame(for: g) {
                    let tabY = tabs[record.id] ?? (g.first.minY - 4)
                    NoteTab(record: record, active: tops[record.id] != nil, closes: !model.isDigest(record.id)) {
                        withAnimation(.smooth(duration: 0.25)) { model.toggle(record.id) }
                    }
                    .offset(x: page.maxX - Theme.Tab.width - Theme.Tab.edgeInset, y: tabY)
                }
            }
            // Cards come after every tab: with desk room beside the page a card reaches over the tab column, and a
            // later note's tab would otherwise sit on its text and take its taps.
            ForEach(model.notes, id: \.id) { record in
                if model.isOpen(record.id), model.expanded != record.id, let top = tops[record.id],
                   let g = model.geometry[record.id], let page = pageFrame(for: g) {
                    NoteCard(model: model, record: record, width: layout.floatingCardWidth, floating: true, compact: true,
                             digest: model.isDigest(record.id))
                        .onGeometryChange(for: CGFloat.self, of: \.size.height) { height in
                            if model.isDigest(record.id) { model.digestHeights[record.id] = height } else { model.cardHeights[record.id] = height }
                        }
                        .offset(x: cardX(page), y: top)
                        .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .top)))
                }
            }
        }
    }

    /// Stacks edge tabs in reading order so a word card inside an annotated sentence keeps its own visible tab.
    static func tabPositions(for noteIDs: [UUID], geometry: [UUID: NoteGeometry]) -> [UUID: CGFloat] {
        let items = noteIDs.compactMap { id -> MarginLayout.Item<UUID>? in
            guard let g = geometry[id] else { return nil }
            return .init(id: id, anchorY: g.first.minY - 4, height: Theme.Tab.height)
        }
        return MarginLayout.stack(items, gap: Theme.Tab.gap)
    }

    /// Subtle hairline from a floating card back to its passage whenever the card had to flip above the line or
    /// stack away from it.
    private func floatingConnectors(tops: [UUID: CGFloat]) -> some View {
        Canvas { ctx, _ in
            for record in model.notes where model.isOpen(record.id) && model.expanded != record.id {
                guard let g = model.geometry[record.id], let page = pageFrame(for: g), let top = tops[record.id] else { continue }
                let h = cardHeight(record.id)
                let x0 = cardX(page)
                let cardBottom = top + h
                let flippedAbove = cardBottom <= g.first.minY + 4
                let pushedDown = top > g.union.maxY + 18
                guard flippedAbove || pushedDown else { continue }
                let targetRect = flippedAbove ? g.first : (g.lines.last ?? g.union)
                let anchorX = min(max(targetRect.midX, x0 + 20), x0 + layout.floatingCardWidth - 20)
                let startY = flippedAbove ? cardBottom : top
                let endY = flippedAbove ? targetRect.minY - 2 : targetRect.maxY + 2
                guard abs(endY - startY) > 3 else { continue }
                var path = Path()
                path.move(to: CGPoint(x: anchorX, y: startY))
                let midY = (startY + endY) / 2
                path.addCurve(to: CGPoint(x: min(max(targetRect.midX, page.minX + 16), page.maxX - 16), y: endY),
                              control1: CGPoint(x: anchorX, y: midY),
                              control2: CGPoint(x: min(max(targetRect.midX, page.minX + 16), page.maxX - 16), y: midY))
                let strong = model.focused == record.id
                let color = record.color.ink.opacity(strong ? Theme.Connector.focusedOpacity : Theme.Connector.idleOpacity)
                ctx.stroke(path, with: .color(color), lineWidth: strong ? Theme.Connector.focusedWidth : Theme.Connector.idleWidth)
            }
        }
    }

    private func pageFrame(for g: NoteGeometry) -> CGRect? {
        model.pageFrames.first { $0.intersects(g.first) } ?? model.pageFrames.first
    }

    private func cardX(_ page: CGRect) -> CGFloat {
        // When wide reading leaves desk room beside the page, slide the floating card outward so less text is covered.
        let rightDesk = max(0, layout.pageWidth - page.maxX - 20)
        let preferred = page.maxX - layout.floatingCardWidth - 36 + rightDesk
        return min(max(preferred, 16), layout.pageWidth - layout.floatingCardWidth - 16)
    }

    private func cardHeight(_ id: UUID) -> CGFloat {
        (model.isDigest(id) ? model.digestHeights[id] : model.cardHeights[id]) ?? 100
    }

    /// Where each open card goes. A note missing from the result has no room on screen and stays a tab.
    private func positions() -> [UUID: CGFloat] {
        let items = model.notes.compactMap { r -> MarginLayout.Item<UUID>? in
            guard model.isOpen(r.id), model.expanded != r.id, let g = model.geometry[r.id] else { return nil }
            // Review shows every note of the visible pages; those scrolled off screen would only crowd the edges.
            if model.mode == .review, g.union.maxY < 0 || g.union.minY > layout.size.height { return nil }
            return .init(id: r.id, anchorY: g.union.maxY + 8, height: cardHeight(r.id))
        }
        var tops = MarginLayout.stack(items, gap: 10)
        let bottom = layout.size.height - Theme.Space.large * 2
        let ceiling = Theme.Space.large * 3
        // A card that would run off the bottom of the screen goes above its passage instead...
        for item in items {
            guard let top = tops[item.id], top + item.height > bottom, let g = model.geometry[item.id] else { continue }
            tops[item.id] = max(ceiling, g.first.minY - item.height - 8)
        }
        // ...then the cards are restacked between the edges so none overlap.
        let moved = items.compactMap { item in tops[item.id].map { MarginLayout.Item(id: item.id, anchorY: $0, height: item.height) } }
        return MarginLayout.fit(moved, in: ceiling...max(ceiling, bottom), gap: 10, keeping: model.focused)
    }
}

// MARK: - Menus

/// Shown under a text selection (or above it near the bottom of the screen): highlight colours, then the AI actions.
struct SelectionMenu: View {
    let model: ReaderModel
    let layout: ReaderLayout

    /// Places a floating capsule below `rect`, flipping above it when near the bottom edge so selected words stay visible.
    static func menuY(for rect: CGRect, viewportHeight: CGFloat, chromeVisible: Bool) -> CGFloat {
        let below = rect.maxY + Theme.MenuLayout.offset
        let bottomLimit = viewportHeight - Theme.MenuLayout.bottomMargin
        if below <= bottomLimit { return below }
        let topLimit = chromeVisible ? Theme.MenuLayout.topTrayClearance : Theme.MenuLayout.topPlainClearance
        let above = rect.minY - Theme.MenuLayout.offset
        if above >= topLimit { return above }
        return min(max(below, topLimit), bottomLimit)
    }

    var body: some View {
        if let rect = model.selectionRect, let selection = model.selection {
            let halfWidth = min(Theme.menuWidth, layout.pageWidth - Theme.menuInset * 2) / 2
            ActionCapsule(
                availableWidth: layout.pageWidth - Theme.menuInset * 2,
                colors: { color in withAnimation { _ = model.highlight(selection, color: color) } },
                translate: { model.run(.translate, on: selection) },
                explain: { model.run(.explain, on: selection) },
                ask: { model.asking = .selection(selection) },
                trailing: AnyView(Button { UIPasteboard.general.string = selection.string; model.clearSelection() } label: {
                    Image(systemName: "doc.on.doc").frame(minWidth: Theme.controlHeight, minHeight: Theme.controlHeight)
                }.accessibilityLabel("复制"))
            )
            .position(x: min(max(rect.midX, halfWidth + Theme.menuInset), layout.pageWidth - halfWidth - Theme.menuInset),
                      y: Self.menuY(for: rect, viewportHeight: layout.size.height, chromeVisible: model.chromeVisible))
            .transition(.scale(scale: 0.92).combined(with: .opacity))
        }
    }
}

/// Shown on a tapped highlight: change its colour, ask about it, or delete it.
struct AnnotationMenu: View {
    let model: ReaderModel
    let layout: ReaderLayout

    var body: some View {
        if model.selection == nil, let id = model.focused, let record = model.annotation(id), !record.hasNote,
           let g = model.geometry[id] {
            let halfWidth = min(Theme.menuWidth, layout.pageWidth - Theme.menuInset * 2) / 2
            ActionCapsule(
                current: record.color,
                availableWidth: layout.pageWidth - Theme.menuInset * 2,
                colors: { color in model.recolor(id, color) },
                translate: { model.run(.translate, on: id) },
                explain: { model.run(.explain, on: id) },
                ask: { model.asking = .annotation(id) },
                trailing: AnyView(Button(role: .destructive) { withAnimation { model.delete(id) } } label: {
                    Image(systemName: "trash").frame(minWidth: Theme.controlHeight, minHeight: Theme.controlHeight)
                }.accessibilityLabel("删除高亮"))
            )
            .position(x: min(max(g.union.midX, halfWidth + Theme.menuInset), layout.pageWidth - halfWidth - Theme.menuInset),
                      y: SelectionMenu.menuY(for: g.union, viewportHeight: layout.size.height, chromeVisible: model.chromeVisible))
            .transition(.scale(scale: 0.92).combined(with: .opacity))
        }
    }
}

private struct ActionCapsule: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    var current: HighlightColor?
    var availableWidth: CGFloat
    var colors: (HighlightColor) -> Void
    var translate: () -> Void
    var explain: () -> Void
    var ask: () -> Void
    var trailing: AnyView

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Theme.rhythm) { swatches; actions }
            VStack(spacing: Theme.rhythm) { swatches; actions }
        }
        .buttonStyle(.plain)
        .foregroundStyle(.primary)
        .padding(Theme.rhythm)
        .frame(maxWidth: min(Theme.menuWidth, availableWidth))
        .glassEffect(.regular.tint(Theme.glassTint).interactive(), in: .rect(cornerRadius: Theme.panelRadius))
    }

    private var swatches: some View {
        HStack(spacing: Theme.Space.small) {
            ForEach(HighlightColor.allCases, id: \.self) { color in
                Button { colors(color) } label: {
                    Circle().fill(color.fill)
                        .overlay { Circle().strokeBorder(color.ink.opacity(current == color ? Theme.Swatch.selectedOpacity : Theme.Swatch.idleOpacity), lineWidth: current == color ? Theme.Swatch.selectedBorder : Theme.Swatch.idleBorder) }
                        .overlay { if current == color { Image(systemName: "checkmark").font(Theme.checkFont).foregroundStyle(Theme.swatchInk) } }
                        .frame(width: Theme.swatchSize, height: Theme.swatchSize)
                        .frame(width: Theme.swatchHitWidth, height: Theme.controlHeight)
                }
                .accessibilityLabel("\(color.name)色高亮")
                .accessibilityAddTraits(current == color ? .isSelected : [])
            }
        }
    }

    @ViewBuilder private var actions: some View {
        if typeSize.isAccessibilitySize {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), alignment: .leading),
                                     count: availableWidth < Theme.menuWidth ? 1 : 2), spacing: Theme.rhythm) {
                actionItems
            }
        } else {
            HStack(spacing: 0) { actionItems }
        }
    }

    @ViewBuilder private var actionItems: some View {
        item(String(localized: "翻译"), "character.bubble", translate)
        item(String(localized: "解释"), "text.magnifyingglass", explain)
        item(String(localized: "提问"), "questionmark.bubble", ask)
        trailing
    }

    private func item(_ title: String, _ symbol: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .font(Theme.menuFont)
                .padding(.horizontal, Theme.Space.regular)
                .frame(minHeight: Theme.controlHeight)
        }
    }
}

// MARK: - Ask sheet

struct AskSheet: View {
    let model: ReaderModel
    let target: AskTarget
    @Environment(\.dismiss) private var dismiss
    @State private var question = ""
    @FocusState private var focused: Bool

    private var quote: String {
        switch target {
        case .selection(let s): s.string ?? ""
        case .annotation(let id): model.annotation(id)?.anchor?.quote ?? ""
        }
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                Text(quote)
                    .font(Theme.quoteFont)
                    .foregroundStyle(Theme.secondaryInk)
                    .lineLimit(5)
                    .padding(Theme.Space.medium)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: Theme.cardRadius).fill(Theme.margin))
                    .overlay(alignment: .leading) { Rectangle().fill(Theme.accent.opacity(Theme.quoteRuleOpacity)).frame(width: Theme.noteRuleWidth) }
                TextField("比如：这句话为什么这么说？", text: $question, axis: .vertical)
                    .lineLimit(2...6)
                    .focused($focused)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(send)
                Spacer()
            }
            .padding(Theme.Space.section)
            .background(Theme.paper)
            .navigationTitle("向 AI 提问")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("提问", action: send).disabled(question.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .onAppear { focused = true }
        }
        .presentationDetents([.medium])
    }

    private func send() {
        let q = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        switch target {
        case .selection(let s): model.run(.ask(q), on: s)
        case .annotation(let id): model.run(.ask(q), on: id)
        }
        dismiss()
    }
}
