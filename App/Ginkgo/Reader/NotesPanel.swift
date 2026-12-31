import GinkgoCore
import PencilKit
import SwiftUI

/// Every annotation in the book, in reading order: tap one to jump to it. Export lives here too.
struct NotesPanel: View {
    let model: ReaderModel
    @State private var filter: Filter = .all
    @State private var query = ""
    @State private var shareURL: URL?
    @State private var exportError: String?
    @State private var confirmClear = false

    enum Filter: String, CaseIterable, Identifiable {
        case all, notes, highlights
        var id: String { rawValue }
        var label: String {
            switch self {
            case .all: String(localized: "全部")
            case .notes: String(localized: "AI 批注")
            case .highlights: String(localized: "高亮")
            }
        }
    }

    private var filteredByKind: [AnnotationRecord] {
        model.annotations.filter { r in
            switch filter {
            case .all: r.kind != .ink
            case .notes: r.hasNote
            case .highlights: r.kind != .ink && !r.hasNote
            }
        }
    }

    private var items: [AnnotationRecord] {
        filteredByKind.filter { $0.matchesSearch(query) }
    }

    var body: some View {
        VStack(spacing: 0) {
            // Own header: a NavigationStack here would nest inside the reader's and pop it.
            HStack {
                Button { withAnimation(.smooth) { model.showNotes = false } } label: {
                    Image(systemName: "xmark").font(Theme.panelIconFont).frame(width: Theme.panelControlSize, height: Theme.panelControlSize)
                }
                .accessibilityLabel("关闭")
                Spacer()
                Text("批注").font(Theme.titleFont)
                Spacer()
                Menu {
                    Button("Markdown 笔记", systemImage: "doc.plaintext") { export { try Exporter.writeMarkdown(for: model.book, annotations: model.annotations) } }
                    Button("带批注的 PDF", systemImage: "doc.richtext") {
                        // Page ink is saved just before export and may not be in the reader's cached list yet.
                        export { try Exporter.writeAnnotatedPDF(for: model.book, annotations: model.allRecords) }
                    }
                    Divider()
                    Button("清除全部批注…", systemImage: "arrow.counterclockwise", role: .destructive) { confirmClear = true }
                        .disabled(Library.AnnotationCount(model.allRecords).isEmpty)
                } label: {
                    Image(systemName: "square.and.arrow.up").font(Theme.panelIconFont).frame(width: Theme.panelControlSize, height: Theme.panelControlSize)
                }
                .accessibilityLabel("导出")
            }
            .padding(.horizontal, Theme.rhythm)
            .padding(.top, Theme.rhythm)
            Picker("筛选", selection: $filter) {
                ForEach(Filter.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, Theme.cardInset)
            .padding(.top, Theme.rhythm)
            .padding(.bottom, Theme.Space.regular)
            if !model.annotations.filter({ $0.kind != .ink }).isEmpty {
                HStack(spacing: Theme.Space.regular) {
                    Image(systemName: "magnifyingglass")
                        .font(Theme.footnoteFont)
                        .foregroundStyle(Theme.secondaryInk)
                    TextField("搜索原文或批注", text: $query)
                        .font(Theme.footnoteFont)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    if !query.isEmpty {
                        Button { query = "" } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(Theme.footnoteFont)
                                .foregroundStyle(Theme.secondaryInk)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("清除搜索")
                    }
                }
                .padding(.horizontal, Theme.Space.medium)
                .padding(.vertical, Theme.Space.regular)
                .background(RoundedRectangle(cornerRadius: Theme.cardRadius).fill(Theme.margin))
                .overlay { RoundedRectangle(cornerRadius: Theme.cardRadius).strokeBorder(Theme.rule, lineWidth: Theme.hairline) }
                .padding(.horizontal, Theme.cardInset)
                .padding(.bottom, Theme.Space.regular)
            }
            if items.isEmpty {
                if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    ContentUnavailableView("没有匹配的批注", systemImage: "magnifyingglass",
                                           description: Text("换个关键词试试。"))
                } else {
                    ContentUnavailableView("还没有批注", systemImage: "highlighter",
                                           description: Text("选中文字后高亮或向 AI 提问，批注会按页码出现在这里。"))
                }
            } else {
                List {
                    ForEach(items, id: \.id) { record in
                        Button { withAnimation(.smooth) { model.reveal(record.id) } } label: { NoteRow(record: record) }
                            .buttonStyle(.plain)
                            .listRowBackground(Color.clear)
                            .swipeActions {
                                Button("删除", systemImage: "trash", role: .destructive) { model.delete(record.id) }
                            }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
            }
        }
        .background(Theme.paper)
        // Dismissing the share sheet (including Cancel) must never change the book.
        .sheet(item: $shareURL) { ShareSheet(url: $0) }
        .confirmationDialog("恢复到导入时的样子？", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("清除全部批注", role: .destructive) { withAnimation { model.clearAll() } }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将删除\(Library.AnnotationCount(model.allRecords).summary)。PDF 原文件不受影响。关闭这本书之前，可以用撤销整批恢复。")
        }
        .alert("导出失败", isPresented: Binding(get: { exportError != nil }, set: { if !$0 { exportError = nil } })) {
            Button("好", role: .cancel) {}
        } message: { Text(exportError ?? "") }
    }

    private func export(_ make: () throws -> URL) {
        model.pageInk.saveAll()
        do { shareURL = try make() } catch { exportError = error.localizedDescription }
    }
}

private struct NoteRow: View {
    let record: AnnotationRecord

    var body: some View {
        HStack(alignment: .top, spacing: Theme.Space.medium) {
            RoundedRectangle(cornerRadius: Theme.Card.ruleRadius).fill(record.color.ink.opacity(Theme.Card.ruleOpacity)).frame(width: Theme.noteRuleWidth)
            VStack(alignment: .leading, spacing: Theme.Space.compact) {
                HStack {
                    if record.hasNote {
                        Text(record.taskLabel).font(Theme.metadataFont).foregroundStyle(record.color.ink)
                    } else {
                        Text(record.markLabel).font(Theme.captionFont).foregroundStyle(Theme.secondaryInk)
                    }
                    Spacer()
                    if case .pdf(let a)? = record.anchor {
                        Text("第 \(a.pageIndex + 1) 页").font(Theme.captionFont).foregroundStyle(Theme.secondaryInk)
                    }
                }
                Text(record.anchor?.quote ?? "")
                    .font(Theme.noteFont)
                    .lineLimit(3)
                if let q = record.question, !q.isEmpty, record.inkData == nil {
                    Text(q).font(Theme.actionFont)
                }
                if let data = record.inkData, let ink = try? PKDrawing(data: data) {
                    InkImage(drawing: ink, maxWidth: 160)
                        .modifier(NoteInkAppearance())
                }
                if let reply = record.replyText, !reply.isEmpty {
                    Text(reply).font(Theme.footnoteFont).foregroundStyle(Theme.secondaryInk).lineLimit(4)
                } else if record.replyState == .failed {
                    Text(record.replyError ?? String(localized: "没有拿到回答")).font(Theme.footnoteFont).foregroundStyle(Theme.error).lineLimit(2)
                }
            }
        }
        .padding(.vertical, Theme.rhythm)
        .contentShape(Rectangle())
    }
}

/// The system share sheet for an exported file.
struct ShareSheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

extension URL: @retroactive Identifiable {
    public var id: String { absoluteString }
}
