import PDFKit
import SwiftUI

/// One chapter or section from a PDF's embedded outline (table of contents).
struct OutlineEntry: Identifiable, Equatable {
    let id: Int
    let title: String
    let pageIndex: Int
    let level: Int

    /// Flattens a PDF document's outline in reading order, handling both direct destinations and GoTo actions.
    static func extract(from document: PDFDocument, maxDepth: Int = 6) -> [OutlineEntry] {
        guard let root = document.outlineRoot else { return [] }
        var entries: [OutlineEntry] = []
        func visit(_ parent: PDFOutline, level: Int) {
            guard level < maxDepth, parent.numberOfChildren > 0 else { return }
            for i in 0..<parent.numberOfChildren {
                guard let child = parent.child(at: i) else { continue }
                let title = (child.label ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let page = child.destination?.page ?? (child.action as? PDFActionGoTo)?.destination.page
                if !title.isEmpty, let page {
                    let index = document.index(for: page)
                    if index != NSNotFound, index >= 0, index < document.pageCount {
                        entries.append(OutlineEntry(id: entries.count, title: title, pageIndex: index, level: level))
                    }
                }
                visit(child, level: level + 1)
            }
        }
        visit(root, level: 0)
        return entries
    }

    /// The chapter covering `pageIndex`: the last outline entry that starts on or before it.
    static func activeID(in entries: [OutlineEntry], at pageIndex: Int) -> Int? {
        entries.last { $0.pageIndex <= pageIndex }?.id
    }
}

/// Contents & page jump popover: scrub across pages, return from a jump, or pick a chapter.
struct PageNavigator: View {
    let model: ReaderModel
    let pageIndex: Int
    let outline: [OutlineEntry]

    @State private var sliderValue: Double = 0
    @State private var scrubbing = false

    private var pageCount: Int { max(model.document.pageCount, 1) }
    private var shownPage: Int { scrubbing ? Int(sliderValue.rounded()) : pageIndex }
    private var activeChapterID: Int? { OutlineEntry.activeID(in: outline, at: shownPage) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            scrubber
            if !outline.isEmpty {
                NoteParts.divider
                chapterList
            }
        }
        .frame(width: Theme.Reader.navigatorWidth)
        .background(Theme.paper)
        .presentationCompactAdaptation(.popover)
        .onAppear { sliderValue = Double(pageIndex) }
        .onChange(of: pageIndex) { _, newValue in
            if !scrubbing { sliderValue = Double(newValue) }
        }
    }

    private var scrubber: some View {
        VStack(alignment: .leading, spacing: Theme.rhythm) {
            HStack(spacing: Theme.Space.regular) {
                Text("第 \(shownPage + 1) / \(pageCount) 页")
                    .font(Theme.menuFont.monospacedDigit())
                    .foregroundStyle(Theme.ink)
                Spacer()
                Button {
                    model.goToPage(pageIndex - 1, recordOrigin: false)
                } label: {
                    Image(systemName: "chevron.left")
                        .font(Theme.footnoteFont.weight(.semibold))
                        .frame(width: 30, height: 30)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(pageIndex > 0 ? Theme.ink : Theme.rule)
                .disabled(pageIndex <= 0)
                .accessibilityLabel("上一页")

                Button {
                    model.goToPage(pageIndex + 1, recordOrigin: false)
                } label: {
                    Image(systemName: "chevron.right")
                        .font(Theme.footnoteFont.weight(.semibold))
                        .frame(width: 30, height: 30)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(pageIndex < pageCount - 1 ? Theme.ink : Theme.rule)
                .disabled(pageIndex >= pageCount - 1)
                .accessibilityLabel("下一页")
            }

            if pageCount > 1 {
                Slider(value: $sliderValue, in: 0...Double(pageCount - 1), step: 1) {
                    Text("页码")
                } onEditingChanged: { editing in
                    scrubbing = editing
                    if !editing {
                        model.goToPage(Int(sliderValue.rounded()))
                    }
                }
                .tint(Theme.accent)
            }

            if let origin = model.jumpOriginPage, origin != pageIndex {
                Button {
                    model.returnToOriginPage()
                } label: {
                    Label("回到第 \(origin + 1) 页", systemImage: "arrow.uturn.backward")
                        .font(Theme.actionFont.monospacedDigit())
                        .foregroundStyle(Theme.accent)
                        .padding(.horizontal, Theme.Space.medium)
                        .padding(.vertical, Theme.Space.compact)
                        .background(Theme.accent.opacity(0.10), in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(Theme.cardInset)
    }

    private var chapterList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    Text("目录")
                        .font(Theme.labelFont)
                        .foregroundStyle(Theme.secondaryInk)
                        .padding(.horizontal, Theme.cardInset)
                        .padding(.top, Theme.Space.medium)
                        .padding(.bottom, Theme.Space.small)
                    ForEach(outline) { entry in
                        let active = entry.id == activeChapterID
                        Button {
                            model.goToPage(entry.pageIndex)
                            model.navigator = nil
                        } label: {
                            HStack(alignment: .firstTextBaseline, spacing: Theme.Space.regular) {
                                Text(entry.title)
                                    .font(active ? Theme.footnoteFont.weight(.semibold) : Theme.footnoteFont)
                                    .foregroundStyle(active ? Theme.accent : Theme.ink)
                                    .multilineTextAlignment(.leading)
                                    .lineLimit(2)
                                Spacer(minLength: Theme.Space.regular)
                                Text("\(entry.pageIndex + 1)")
                                    .font(Theme.captionFont.monospacedDigit())
                                    .foregroundStyle(active ? Theme.accent : Theme.secondaryInk)
                            }
                            .padding(.leading, Theme.cardInset + CGFloat(min(entry.level, 4)) * 14)
                            .padding(.trailing, Theme.cardInset)
                            .padding(.vertical, Theme.Space.regular)
                            .background {
                                if active {
                                    RoundedRectangle(cornerRadius: Theme.cardRadius)
                                        .fill(Theme.accent.opacity(0.08))
                                        .padding(.horizontal, Theme.Space.regular)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .id(entry.id)
                    }
                }
                .padding(.bottom, Theme.Space.medium)
            }
            .frame(maxHeight: 320)
            .onAppear {
                if let activeChapterID {
                    DispatchQueue.main.async { proxy.scrollTo(activeChapterID, anchor: .center) }
                }
            }
        }
    }
}
