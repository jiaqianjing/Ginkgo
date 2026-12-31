import GinkgoCore
import PencilKit
import SwiftUI

/// What Apple Pencil does on the page. There is no writing mode: the Pencil uses the current tool while fingers
/// keep scrolling and selecting text. With no tool chosen the Pencil behaves like a finger.
enum PenTool: String, CaseIterable, Identifiable {
    /// Marker over the text; snaps to the lines it covers and becomes a highlight.
    case highlighter
    /// Straight or wavy rule under a line; snaps to the line.
    case underline
    /// Loop around a passage to select it and bring up translate, explain and ask.
    case lasso
    /// Free ink. Writing in the page margin becomes a handwritten question.
    case pen
    /// Erases ink, and plain marks it passes over.
    case eraser

    var id: String { rawValue }

    var label: String {
        switch self {
        case .highlighter: String(localized: "荧光笔")
        case .underline: String(localized: "划线")
        case .lasso: String(localized: "圈选")
        case .pen: String(localized: "钢笔")
        case .eraser: String(localized: "橡皮")
        }
    }

    var symbol: String {
        switch self {
        case .highlighter: "highlighter"
        case .underline: "underline"
        case .lasso: "lasso"
        case .pen: "pencil.tip"
        case .eraser: "eraser"
        }
    }

    /// Ink type each tool draws with, so strokes can be told apart when they are interpreted.
    var inkType: PKInkingTool.InkType? {
        switch self {
        case .highlighter: .marker
        case .underline: .monoline
        case .lasso: .pencil
        case .pen: .pen
        case .eraser: nil
        }
    }

    init?(inkType: PKInk.InkType) {
        switch inkType {
        case .marker: self = .highlighter
        case .monoline: self = .underline
        case .pencil: self = .lasso
        default: self = .pen
        }
    }

    /// Marks that follow the text live while drawing (the canvas stays out of the way for these).
    func snapsToText(freehand: Bool) -> Bool { self == .underline || (self == .highlighter && !freehand) }

    /// Whether the tool picks one of the five highlight colours (the others use pen colours or none).
    var usesMarkColor: Bool { self == .highlighter || self == .underline }
}

/// Pen ink colours: a dark ink first, then the highlight inks.
enum InkColor: String, CaseIterable, Identifiable {
    case graphite, yellow, green, blue, pink, violet
    var id: String { rawValue }

    var color: Color {
        switch self {
        case .graphite: Theme.penGraphite
        default: Theme.markLine(HighlightColor(rawValue: rawValue) ?? .blue)
        }
    }

    var name: String {
        switch self {
        case .graphite: String(localized: "墨")
        default: (HighlightColor(rawValue: rawValue) ?? .blue).name
        }
    }
}

/// The tool choices, remembered between launches.
struct ToolSettings {
    private static let d = UserDefaults.standard

    static var tool: PenTool? {
        get {
            if let raw = d.string(forKey: "pen.tool") { return PenTool(rawValue: raw) }
            #if targetEnvironment(simulator)
            return nil  // the mouse is both finger and Pencil in the simulator; start with selecting text
            #else
            return .highlighter
            #endif
        }
        set { d.set(newValue?.rawValue ?? "none", forKey: "pen.tool") }
    }

    static var markColor: HighlightColor {
        get { d.string(forKey: "pen.markColor").flatMap(HighlightColor.init(rawValue:)) ?? .yellow }
        set { d.set(newValue.rawValue, forKey: "pen.markColor") }
    }

    static var inkColor: InkColor {
        get { d.string(forKey: "pen.inkColor").flatMap(InkColor.init(rawValue:)) ?? .graphite }
        set { d.set(newValue.rawValue, forKey: "pen.inkColor") }
    }

    static var underlineStyle: MarkStyle {
        get { d.string(forKey: "pen.underlineStyle").flatMap(MarkStyle.init(rawValue:)) ?? .underline }
        set { d.set(newValue.rawValue, forKey: "pen.underlineStyle") }
    }

    /// What fingers do while a tool is picked. Chosen in Settings; by default it follows the system.
    static var fingerInput: FingerInput {
        get { d.string(forKey: FingerInput.key).flatMap(FingerInput.init(rawValue:)) ?? .system }
        set { d.set(newValue.rawValue, forKey: FingerInput.key) }
    }

    /// Whether fingers use the tool right now.
    static var fingersDraw: Bool { fingerInput.fingersDraw }

    /// Highlighter keeps the stroke as drawn instead of following the text (for scanned pages, or a hand-drawn look).
    static var highlighterFreehand: Bool {
        get { d.bool(forKey: "pen.highlighterFreehand") }
        set { d.set(newValue, forKey: "pen.highlighterFreehand") }
    }

    static var seenHint: Bool {
        get { d.bool(forKey: "pen.seenHint") }
        set { d.set(newValue, forKey: "pen.seenHint") }
    }
}

/// What fingers do on the page while a tool is picked.
enum FingerInput: String, CaseIterable, Identifiable {
    /// The system's "Only Draw with Apple Pencil", which turns on once a Pencil has been used. An iPad without a
    /// Pencil draws with a finger; with one, fingers scroll and select.
    case system
    /// Fingers use the tool; two fingers scroll.
    case draw
    /// Only Apple Pencil uses the tool; fingers scroll and select.
    case pencilOnly

    static let key = "pen.fingerInput"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .system: String(localized: "跟随系统设置")
        case .draw: String(localized: "手指也能用工具")
        case .pencilOnly: String(localized: "只用 Apple Pencil")
        }
    }

    var fingersDraw: Bool {
        switch self {
        case .system: !UIPencilInteraction.prefersPencilOnlyDrawing
        case .draw: true
        case .pencilOnly: false
        }
    }
}

// MARK: - Tool tray

/// The always-visible tray at the top of the page: tools, then the current tool's options.
struct ToolTray: View {
    @Bindable var model: ReaderModel
    var vertical = false

    var body: some View {
        let content = Group {
            if !vertical {
                history
                Divider().frame(height: Theme.Tray.dividerLength)
            }
            tools
            if !vertical {
                Divider().frame(height: Theme.Tray.dividerLength)
                scratchToggle
            }
            if let tool = model.tool, tool != .lasso, tool != .eraser {
                Divider().frame(width: vertical ? Theme.Tray.dividerLength : nil, height: vertical ? nil : Theme.Tray.dividerLength)
                options(for: tool)
            }
        }
        Group {
            if vertical {
                VStack(spacing: Theme.Space.small) { content }
            } else {
                HStack(spacing: Theme.Space.small) { content }
            }
        }
        .buttonStyle(.plain)
        .padding(Theme.Space.compact)
        .glassEffect(.regular.tint(Theme.glassTint).interactive(), in: .rect(cornerRadius: Theme.panelRadius))
    }

    private var history: some View {
        Group {
            Button { withAnimation(.smooth(duration: 0.2)) { model.undo() } } label: {
                Image(systemName: "arrow.uturn.backward")
                    .font(Theme.Tray.iconFont)
                    .frame(width: Theme.Tray.button, height: Theme.Tray.button)
                    .contentShape(Rectangle())
            }
            .disabled(!model.canUndo)
            .accessibilityLabel("撤销")
            Button { withAnimation(.smooth(duration: 0.2)) { model.redo() } } label: {
                Image(systemName: "arrow.uturn.forward")
                    .font(Theme.Tray.iconFont)
                    .frame(width: Theme.Tray.button, height: Theme.Tray.button)
                    .contentShape(Rectangle())
            }
            .disabled(!model.canRedo)
            .accessibilityLabel("重做")
        }
        .foregroundStyle(Theme.ink)
    }

    private var tools: some View {
        ForEach(PenTool.allCases) { tool in
            let on = model.tool == tool
            Button { withAnimation(.smooth(duration: 0.2)) { model.select(tool) } } label: {
                Image(systemName: tool.symbol)
                    .font(Theme.Tray.iconFont)
                    .foregroundStyle(on ? Theme.accent : Theme.ink)
                    .frame(width: Theme.Tray.button, height: Theme.Tray.button)
                    .background {
                        if on { RoundedRectangle(cornerRadius: Theme.Tray.selectionRadius).fill(Theme.accent.opacity(Theme.Tray.selectionOpacity)) }
                    }
                    .overlay(alignment: .bottom) {
                        if on, let tint = toolTint(tool) {
                            Capsule().fill(tint).frame(width: Theme.Tray.tintWidth, height: Theme.Tray.tintHeight).offset(y: -Theme.Space.tiny)
                        }
                    }
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(tool.label)
            .accessibilityAddTraits(on ? .isSelected : [])
            .accessibilityHint(on ? "再点一次放下工具，Pencil 恢复选字" : "")
        }
    }

    /// Opens the scratch sheet beside the book.
    private var scratchToggle: some View {
        let on = model.showScratch
        return Button { model.toggleScratch() } label: {
            Image(systemName: "note.text")
                .font(Theme.Tray.iconFont)
                .foregroundStyle(on ? Theme.accent : Theme.secondaryInk)
                .frame(width: Theme.Tray.button, height: Theme.Tray.button)
                .background {
                    if on { RoundedRectangle(cornerRadius: Theme.Tray.selectionRadius).fill(Theme.accent.opacity(Theme.Tray.selectionOpacity)) }
                }
                .contentShape(Rectangle())
        }
        .accessibilityLabel("草稿")
        .accessibilityValue(on ? "已打开" : "已收起")
        .accessibilityHint("一张和书分开的纸，随手涂写")
    }

    private func toolTint(_ tool: PenTool) -> Color? {
        switch tool {
        case .highlighter: model.markColor.fill
        case .underline: Theme.markLine(model.markColor)
        case .pen: model.inkColor.color
        default: nil
        }
    }

    @ViewBuilder private func options(for tool: PenTool) -> some View {
        if tool == .underline {
            ForEach([MarkStyle.underline, .squiggly], id: \.self) { style in
                let on = model.underlineStyle == style
                Button { model.underlineStyle = style } label: {
                    UnderlineGlyph(style: style)
                        .stroke(on ? Theme.accent : Theme.secondaryInk, lineWidth: Theme.Tray.glyphWidth)
                        .frame(width: Theme.Tray.glyph, height: Theme.Tray.glyphHeight)
                        .frame(width: Theme.Tray.button, height: Theme.Tray.button)
                        .background {
                            if on { RoundedRectangle(cornerRadius: Theme.Tray.selectionRadius).fill(Theme.accent.opacity(Theme.Tray.selectionOpacity)) }
                        }
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(style == .underline ? "直线" : "波浪线")
                .accessibilityAddTraits(on ? .isSelected : [])
            }
            Divider().frame(width: vertical ? Theme.Tray.dividerLength : nil, height: vertical ? nil : Theme.Tray.dividerLength)
        }
        if tool == .highlighter {
            ForEach([false, true], id: \.self) { freehand in
                let on = model.highlighterFreehand == freehand
                Button { model.highlighterFreehand = freehand } label: {
                    Image(systemName: freehand ? "scribble" : "text.alignleft")
                        .font(Theme.Tray.iconFont)
                        .foregroundStyle(on ? Theme.accent : Theme.secondaryInk)
                        .frame(width: Theme.Tray.button, height: Theme.Tray.button)
                        .background {
                            if on { RoundedRectangle(cornerRadius: Theme.Tray.selectionRadius).fill(Theme.accent.opacity(Theme.Tray.selectionOpacity)) }
                        }
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(freehand ? "自由涂抹" : "吸附文字")
                .accessibilityAddTraits(on ? .isSelected : [])
            }
            Divider().frame(width: vertical ? Theme.Tray.dividerLength : nil, height: vertical ? nil : Theme.Tray.dividerLength)
        }
        if tool.usesMarkColor {
            ForEach(HighlightColor.allCases, id: \.self) { c in
                swatch(fill: tool == .highlighter ? c.fill : Theme.markLine(c), selected: model.markColor == c, label: String(localized: "\(c.name)色")) {
                    model.markColor = c
                }
            }
        } else if tool == .pen {
            ForEach(InkColor.allCases) { c in
                swatch(fill: c.color, selected: model.inkColor == c, label: String(localized: "\(c.name)色")) { model.inkColor = c }
            }
        }
    }

    private func swatch(fill: Color, selected: Bool, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Circle().fill(fill)
                .overlay { Circle().strokeBorder(Theme.ink.opacity(selected ? Theme.Swatch.selectedOpacity : 0), lineWidth: Theme.Swatch.selectedBorder) }
                .frame(width: Theme.swatchSize, height: Theme.swatchSize)
                .frame(width: Theme.swatchHitWidth, height: Theme.Tray.button)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(label)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// A straight or wavy rule, for the underline style buttons and for drawing marks.
nonisolated struct UnderlineGlyph: Shape {
    var style: MarkStyle

    func path(in rect: CGRect) -> Path {
        var p = Path()
        if style == .squiggly {
            p.addWave(from: CGPoint(x: rect.minX, y: rect.midY), to: CGPoint(x: rect.maxX, y: rect.midY),
                      amplitude: rect.height / 2, wavelength: max(rect.width / 3, 4))
        } else {
            p.move(to: CGPoint(x: rect.minX, y: rect.midY))
            p.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
        }
        return p
    }
}

nonisolated extension Path {
    /// A smooth wave along a horizontal run.
    mutating func addWave(from a: CGPoint, to b: CGPoint, amplitude: CGFloat, wavelength: CGFloat) {
        move(to: a)
        let half = wavelength / 2
        var x = a.x
        var up = true
        while x < b.x {
            let next = min(x + half, b.x)
            addQuadCurve(to: CGPoint(x: next, y: a.y), control: CGPoint(x: (x + next) / 2, y: a.y + (up ? -amplitude : amplitude) * 2))
            x = next
            up.toggle()
        }
    }
}

/// First-run hint under the tray: how the Pencil and fingers share the page.
struct ToolHint: View {
    let model: ReaderModel
    var dismiss: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.rhythm) {
            Text(model.fingersDraw
                 ? "单指直接用上面的工具，双指滚动和缩放。再点一次当前工具可以放下它，回到选字。在设置里可以改成只用 Apple Pencil。"
                 : "Apple Pencil 直接用上面的工具，手指照常滚动和选字。再点一次当前工具可以放下它。没有笔时，可以在设置里让手指也能用工具。")
                .font(Theme.footnoteFont)
                .foregroundStyle(Theme.ink)
                .fixedSize(horizontal: false, vertical: true)
            Button("知道了", action: dismiss).font(Theme.doneFont)
        }
        .padding(.horizontal, Theme.cardInset)
        .padding(.vertical, Theme.rhythm)
        .frame(maxWidth: Theme.menuWidth)
        .glassEffect(.regular.tint(Theme.glassTint).interactive(), in: .rect(cornerRadius: Theme.panelRadius))
    }
}

/// Shown at the Pencil tip on a squeeze (Apple Pencil Pro): tools on an inner arc and the current tool's options
/// (line style, colours) on an outer arc, fanned toward the open side of the screen so the hand does not cover it.
/// Picking a tool keeps the fan open for its options; picking an option, or tapping elsewhere, closes it.
struct SqueezePalette: View {
    let model: ReaderModel
    let point: CGPoint
    let bounds: CGSize
    @State private var shown = false

    private enum Item: Hashable {
        case tool(PenTool), style(MarkStyle), mark(HighlightColor), ink(InkColor)
    }

    private var options: [Item] {
        switch model.tool {
        case .underline?: [.style(.underline), .style(.squiggly)] + HighlightColor.allCases.map(Item.mark)
        case .highlighter?: HighlightColor.allCases.map(Item.mark)
        case .pen?: InkColor.allCases.map(Item.ink)
        default: []
        }
    }

    /// The tip, kept far enough from the edges for the inner arc.
    private var center: CGPoint {
        let m = Theme.Fan.inner + Theme.Fan.toolSize
        return CGPoint(x: min(max(point.x, m), bounds.width - m), y: min(max(point.y, m), bounds.height - m))
    }

    /// The fan opens toward the middle of the screen.
    private var heading: Double {
        atan2(bounds.height / 2 - center.y, bounds.width / 2 - center.x)
    }

    private func position(_ index: Int, of count: Int, radius: CGFloat, step: Double) -> CGPoint {
        let angle = heading + (Double(index) - Double(count - 1) / 2) * step
        let p = CGPoint(x: center.x + radius * cos(angle), y: center.y + radius * sin(angle))
        let r = Theme.Fan.toolSize / 2 + Theme.Space.small
        return CGPoint(x: min(max(p.x, r), bounds.width - r), y: min(max(p.y, r), bounds.height - r))
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear.contentShape(Rectangle())
                .onTapGesture { close() }
            Circle().fill(Theme.accent.opacity(0.5)).frame(width: 6, height: 6).position(center)
            // The tools, then the scratch sheet at the end of the inner arc.
            let ring = PenTool.allCases.count + 1
            ForEach(Array(PenTool.allCases.enumerated()), id: \.element) { i, tool in
                toolButton(tool)
                    .position(shown ? position(i, of: ring, radius: Theme.Fan.inner, step: Theme.Fan.toolStep) : center)
            }
            scratchButton
                .position(shown ? position(ring - 1, of: ring, radius: Theme.Fan.inner, step: Theme.Fan.toolStep) : center)
            let opts = options
            ForEach(Array(opts.enumerated()), id: \.element) { i, item in
                optionButton(item)
                    .position(shown ? position(i, of: opts.count, radius: Theme.Fan.outer, step: Theme.Fan.optionStep) : center)
                    .transition(.opacity)
            }
        }
        .opacity(shown ? 1 : 0)
        .onAppear { withAnimation(.spring(duration: 0.28, bounce: 0.2)) { shown = true } }
        .animation(.spring(duration: 0.25, bounce: 0.15), value: model.tool)
    }

    private func close() {
        withAnimation(.smooth(duration: 0.18)) { model.paletteAt = nil }
    }

    private var scratchButton: some View {
        let on = model.showScratch
        return Button { model.toggleScratch() } label: {
            Image(systemName: "note.text")
                .font(Theme.Tray.iconFont)
                .foregroundStyle(on ? Color.white : Theme.secondaryInk)
                .frame(width: Theme.Fan.toolSize, height: Theme.Fan.toolSize)
                .background(Circle().fill(on ? Theme.accent : Theme.card))
                .overlay(Circle().strokeBorder(Theme.rule, lineWidth: on ? 0 : Theme.hairline))
                .shadow(color: Theme.panelShadowColor, radius: Theme.Fan.shadow, y: 2)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(on ? "收起草稿" : "草稿")
    }

    private func toolButton(_ tool: PenTool) -> some View {
        let on = model.tool == tool
        return Button {
            model.tool = tool
            if tool == .eraser || tool == .lasso { close() }
        } label: {
            Image(systemName: tool.symbol)
                .font(Theme.Tray.iconFont)
                .foregroundStyle(on ? Color.white : Theme.ink)
                .frame(width: Theme.Fan.toolSize, height: Theme.Fan.toolSize)
                .background(Circle().fill(on ? Theme.accent : Theme.card))
                .overlay(Circle().strokeBorder(Theme.rule, lineWidth: on ? 0 : Theme.hairline))
                .shadow(color: Theme.panelShadowColor, radius: Theme.Fan.shadow, y: 2)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(tool.label)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    @ViewBuilder private func optionButton(_ item: Item) -> some View {
        switch item {
        case .style(let style):
            let on = model.underlineStyle == style
            Button { model.underlineStyle = style } label: {
                UnderlineGlyph(style: style)
                    .stroke(on ? Color.white : Theme.ink, lineWidth: Theme.Tray.glyphWidth)
                    .frame(width: Theme.Tray.glyph * 0.8, height: Theme.Tray.glyphHeight)
                    .frame(width: Theme.Fan.optionSize, height: Theme.Fan.optionSize)
                    .background(Circle().fill(on ? Theme.accent : Theme.card))
                    .shadow(color: Theme.panelShadowColor, radius: Theme.Fan.shadow, y: 2)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(style == .underline ? "直线" : "波浪线")
            .accessibilityAddTraits(on ? .isSelected : [])
        case .mark(let c):
            swatch(model.tool == .highlighter ? c.fill : Theme.markLine(c), selected: model.markColor == c, label: String(localized: "\(c.name)色")) {
                model.markColor = c; close()
            }
        case .ink(let c):
            swatch(c.color, selected: model.inkColor == c, label: String(localized: "\(c.name)色")) { model.inkColor = c; close() }
        case .tool:
            EmptyView()
        }
    }

    private func swatch(_ fill: Color, selected: Bool, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Circle().fill(fill)
                .frame(width: Theme.Fan.swatch, height: Theme.Fan.swatch)
                .padding(Theme.Fan.swatchRing)
                .background(Circle().fill(Theme.card))
                .overlay(Circle().strokeBorder(Theme.accent, lineWidth: selected ? 2 : 0))
                .shadow(color: Theme.panelShadowColor, radius: Theme.Fan.shadow, y: 2)
                .frame(width: Theme.Fan.optionSize, height: Theme.Fan.optionSize)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
