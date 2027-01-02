import GinkgoAI
import GinkgoCore
import PDFKit
import PencilKit
import SwiftData
import SwiftUI
import Testing
import UIKit
@testable import Ginkgo

@MainActor @Suite struct LibraryTests {
    let context = ModelContext(try! Persistence.memoryContainer())

    @Test func importCopiesTheFileAndReadsItsPages() throws {
        let book = try Library.importPDF(at: SamplePDF.writeFile(), into: context)
        #expect(book.pageCount > 1)
        #expect(book.title == "A Living Fossil")
        #expect(book.coverData != nil)
        #expect(FileManager.default.fileExists(atPath: book.fileURL.path))
        Library.delete(book, from: context)
        #expect(!FileManager.default.fileExists(atPath: book.fileURL.path))
    }

    @Test func deletingABookSaysWhatGoesWithIt() throws {
        let book = Book(title: "Ginkgo", fileName: "x.pdf", pageCount: 3, coverData: nil)
        context.insert(book)
        let plain = Library.deletionWarning(for: book, synced: false)
        #expect(plain.contains("Ginkgo") && !plain.contains("\n"))
        let record = AnnotationRecord(kind: .highlight, anchor: .pdf(PDFAnchor(pageIndex: 0, rects: [], quote: "q")))
        record.book = book
        context.insert(record)
        book.scratchData = Data([1])
        let full = Library.deletionWarning(for: book, synced: true)
        #expect(full.contains(Library.AnnotationCount([record]).summary))
        #expect(full.split(separator: "\n").count == 3)
    }

    @Test func rejectsFilesThatAreNotPDFs() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "notes.pdf")
        try Data("not a pdf".utf8).write(to: url)
        #expect(throws: Library.ImportError.self) { try Library.importPDF(at: url, into: context) }
    }

    @Test func annotationAnchorSurvivesStorage() throws {
        let anchor = Anchor.pdf(PDFAnchor(pageIndex: 0, rects: [CGRect(x: 1, y: 2, width: 3, height: 4)], quote: "q"))
        let record = AnnotationRecord(kind: .highlight, anchor: anchor, color: .green)
        context.insert(record)
        #expect(record.anchor == anchor)
        #expect(record.color == .green)
    }
}

@MainActor @Suite struct ExportTests {
    let context = ModelContext(try! Persistence.memoryContainer())

    @Test func markdownListsQuotesQuestionsAndAnswers() {
        let r = AnnotationRecord(kind: .highlight, anchor: .pdf(PDFAnchor(pageIndex: 2, rects: [], quote: "It hedges.")))
        r.taskRaw = "ask"; r.question = "为什么？"; r.replyText = "因为冗余。"
        let md = Exporter.markdown(title: "Book", annotations: [r])
        #expect(md.contains("> It hedges."))
        #expect(md.contains("第 3 页"))
        #expect(md.contains("**提问**：为什么？"))
        #expect(md.contains("因为冗余。"))
    }

    @Test func markdownCarriesFollowUpsAndKeyExpressions() {
        let r = AnnotationRecord(kind: .highlight, anchor: .pdf(PDFAnchor(pageIndex: 0, rects: [], quote: "It hedges.")))
        r.taskRaw = "translate"; r.replyText = "它在对冲。"
        r.study = StudyNote(keyItems: KeyItems(items: [KeyItem(text: "hedge", meaning: "对冲")]))
        r.thread = [FollowUp(question: "还有别的意思吗？", answer: "树篱。"), FollowUp(question: "没答完", error: "x")]
        let md = Exporter.markdown(title: "Book", annotations: [r])
        #expect(md.contains("- hedge：对冲"))
        #expect(md.contains("**追问**：还有别的意思吗？\n\n树篱。"))
        #expect(!md.contains("没答完"))
    }

    @Test func annotatedPDFCarriesHighlightsAndNotes() throws {
        let book = try Library.importPDF(at: SamplePDF.writeFile(), into: context)
        let doc = try #require(PDFDocument(url: book.fileURL))
        let sel = try #require(doc.findString("hibakujumoku", withOptions: []).first)
        let anchor = try #require(ReaderModel.anchor(for: sel, in: doc))
        let r = AnnotationRecord(kind: .highlight, anchor: anchor, color: .violet)
        r.taskRaw = "explain"; r.replyText = "被爆树木。"
        let url = try Exporter.writeAnnotatedPDF(for: book, annotations: [r])
        let out = try #require(PDFDocument(url: url))
        guard case .pdf(let a) = anchor else { return }
        let types = out.page(at: a.pageIndex)!.annotations.compactMap(\.type)
        #expect(types.contains("Highlight"))
        #expect(types.contains("Text"))
        Library.delete(book, from: context)
    }

    @Test func annotatedPDFExportsRecentlySavedInkWithoutChangingTheBook() throws {
        let book = try Library.importPDF(at: SamplePDF.writeFile(), into: context)
        defer { Library.delete(book, from: context) }
        book.title = "Export regression \(UUID())"
        let document = try #require(PDFDocument(url: book.fileURL))
        let model = ReaderModel(book: book, document: document, context: context)
        let selection = try #require(document.findString("living fossil", withOptions: []).first)
        let highlight = try #require(model.highlight(selection, color: .green))
        let points = [CGPoint(x: 65, y: 70), CGPoint(x: 82, y: 96), CGPoint(x: 108, y: 84)]
            .enumerated().map { index, location in
                PKStrokePoint(location: location, timeOffset: Double(index) * 0.1, size: CGSize(width: 3, height: 3),
                              opacity: 1, force: 1, azimuth: 0, altitude: .pi / 2)
            }
        let stroke = PKStroke(ink: PKInk(.pen, color: .black),
                              path: PKStrokePath(controlPoints: points, creationDate: .now))
        let drawing = PKDrawing(strokes: [stroke])
        model.saveInk(drawing, page: 0)
        #expect(!model.annotations.contains { $0.kind == .ink })
        let inkID = try #require(model.allRecords.first { $0.kind == .ink }).id
        let originalPDF = try Data(contentsOf: book.fileURL)

        let markdown = try Exporter.writeMarkdown(for: book, annotations: model.annotations)
        defer { try? FileManager.default.removeItem(at: markdown) }
        let exportedPDF = try Exporter.writeAnnotatedPDF(for: book, annotations: model.allRecords)
        defer { try? FileManager.default.removeItem(at: exportedPDF) }

        #expect(try String(contentsOf: markdown, encoding: .utf8).contains("living fossil"))
        let exported = try #require(PDFDocument(url: exportedPDF))
        let types = (0..<exported.pageCount).flatMap { exported.page(at: $0)?.annotations.compactMap(\.type) ?? [] }
        #expect(types.contains("Highlight"))
        #expect(types.contains("Ink"))
        try context.save()
        let reopened = ReaderModel(book: book, document: document, context: context)
        #expect(Set(reopened.allRecords.map(\.id)) == [highlight.id, inkID])
        #expect(reopened.inkDrawing(page: 0)?.strokes.count == 1)
        #expect(try Data(contentsOf: book.fileURL) == originalPDF)
    }

    @Test func underlinesAndWavesExportAsStandardMarkup() throws {
        let book = try Library.importPDF(at: SamplePDF.writeFile(), into: context)
        let doc = try #require(PDFDocument(url: book.fileURL))
        func mark(_ text: String, _ style: MarkStyle) throws -> AnnotationRecord {
            let sel = try #require(doc.findString(text, withOptions: []).first)
            let r = AnnotationRecord(kind: .highlight, anchor: try #require(ReaderModel.anchor(for: sel, in: doc)), color: .blue)
            r.styleRaw = style.rawValue
            return r
        }
        let records = [try mark("hibakujumoku", .underline), try mark("living fossil", .squiggly)]
        let url = try Exporter.writeAnnotatedPDF(for: book, annotations: records)
        let out = try #require(PDFDocument(url: url))
        let types = (0..<out.pageCount).flatMap { out.page(at: $0)!.annotations.compactMap(\.type) }
        #expect(types.contains("Underline"))
        #expect(types.contains("Squiggly"))
        #expect(!types.contains("Highlight"))
        Library.delete(book, from: context)
    }

    /// SwiftUI resolves colours on its render thread; a main-actor colour provider crashed there on device.
    @Test func themeColoursResolveOffTheMainThread() async {
        let colors = [UIColor(Theme.accent), UIColor(Theme.glassTint), UIColor(Theme.Card.floatingShadow), UIColor(Theme.card)]
        let resolved = await Task.detached {
            colors.map { $0.resolvedColor(with: UITraitCollection(userInterfaceStyle: .dark)).cgColor.alpha }
        }.value
        #expect(resolved.count == 4)
    }

    @Test func removingANoteKeepsTheMarkAndUndoBringsItBack() throws {
        let book = try Library.importPDF(at: SamplePDF.writeFile(), into: context)
        defer { Library.delete(book, from: context) }
        let doc = try #require(PDFDocument(url: book.fileURL))
        let sel = try #require(doc.findString("living fossil", withOptions: []).first)
        let record = AnnotationRecord(kind: .highlight, anchor: try #require(ReaderModel.anchor(for: sel, in: doc)))
        record.book = book
        record.taskRaw = "translate"
        record.replyText = "活化石"
        record.replyState = .done
        record.thread = [FollowUp(question: "为什么？", answer: "因为……")]
        context.insert(record)
        try context.save()
        let model = ReaderModel(book: book, document: doc, context: context)
        let before = AnnotationSnapshot(record)

        model.removeNote(record.id)
        let kept = try #require(model.annotation(record.id))
        #expect(!kept.hasNote && kept.replyText == nil && kept.thread.isEmpty)
        #expect(kept.color == record.color)

        model.revert(to: before)
        let back = try #require(model.annotation(record.id))
        #expect(back.hasNote && back.replyText == "活化石" && back.thread.count == 1)
    }

    @Test func clearingCountsAndRemovesEveryAnnotation() throws {
        let book = try Library.importPDF(at: SamplePDF.writeFile(), into: context)
        let doc = try #require(PDFDocument(url: book.fileURL))
        func record(_ text: String) throws -> AnnotationRecord {
            let sel = try #require(doc.findString(text, withOptions: []).first)
            let r = AnnotationRecord(kind: .highlight, anchor: try #require(ReaderModel.anchor(for: sel, in: doc)))
            r.book = book
            context.insert(r)
            return r
        }
        _ = try record("living fossil")
        _ = try record("hibakujumoku").taskRaw = "explain"
        let ink = AnnotationRecord(kind: .ink, anchor: .pdf(PDFAnchor(pageIndex: 0, rects: [], quote: "")))
        ink.inkData = Data([1]); ink.book = book
        context.insert(ink)
        try context.save()

        let count = Library.AnnotationCount(book.annotations ?? [])
        #expect(count.highlights == 1 && count.notes == 1 && count.inkPages == 1)
        #expect(count.summary == "1 条高亮和划线、1 条 AI 批注、1 页笔迹")

        Library.clearAnnotations(of: book, in: context)
        #expect(Library.AnnotationCount(book.annotations ?? []).isEmpty)
        #expect(FileManager.default.fileExists(atPath: book.fileURL.path))
        Library.delete(book, from: context)
    }
}

@Suite struct ScratchLayoutTests {
    @Test func wideWindowsPutTheSheetBesideThePage() {
        let layout = ReaderLayout(size: CGSize(width: 1210, height: 834), sidebar: true, scratch: 360)
        #expect(layout.scratchBeside)
        #expect(!layout.hasMarginColumn)
        #expect(layout.pageWidth == CGFloat(850))
    }

    @Test func narrowWindowsFloatTheSheetOverThePage() {
        let layout = ReaderLayout(size: CGSize(width: 834, height: 1210), scratch: 900)
        #expect(!layout.scratchBeside)
        #expect(layout.pageWidth == CGFloat(834))
        #expect(layout.scratchWidth == CGFloat(770))
    }

    @Test func aClosedSheetTakesNoRoom() {
        let layout = ReaderLayout(size: CGSize(width: 1210, height: 834), sidebar: true)
        #expect(!layout.scratchBeside && layout.hasMarginColumn)
    }
}

@MainActor @Suite struct NoteThreadTests {
    @Test func threadAndStudyRoundTripAndEmptyClearsStorage() {
        let r = AnnotationRecord(kind: .highlight, anchor: .pdf(PDFAnchor(pageIndex: 0, rects: [], quote: "q")))
        r.thread = [FollowUp(question: "a")]
        r.updateLastTurn { $0.answer = "b" }
        #expect(r.thread == [FollowUp(question: "a", answer: "b")])
        r.study.keyItemsError = "x"
        #expect(r.study.keyItemsError == "x")
        r.thread = []; r.study = StudyNote()
        #expect(r.threadData == nil && r.studyData == nil)
    }

    @Test func undoSnapshotSettlesAnUnansweredFollowUp() {
        let r = AnnotationRecord(kind: .highlight, anchor: .pdf(PDFAnchor(pageIndex: 0, rects: [], quote: "q")))
        r.thread = [FollowUp(question: "a", answer: "b"), FollowUp(question: "c")]
        let copy = AnnotationRecord(kind: .highlight, anchor: .pdf(PDFAnchor(pageIndex: 0, rects: [], quote: "q")))
        AnnotationSnapshot(r).apply(to: copy)
        #expect(copy.thread.count == 2)
        #expect(copy.thread[1].error != nil)
    }

    @Test func onlyForeignPassagesTeach() {
        #expect(AISettings.sameLanguage(.simplifiedChinese, "简体中文"))
        #expect(AISettings.sameLanguage(.traditionalChinese, "简体中文"))
        #expect(!AISettings.sameLanguage(.english, "简体中文"))
        #expect(AISettings.sameLanguage(.english, "English"))
    }
}

@MainActor struct FingerInputTests {
    @Test func explicitChoicesOverrideTheSystem() {
        #expect(FingerInput.draw.fingersDraw)
        #expect(!FingerInput.pencilOnly.fingersDraw)
        #expect(FingerInput.system.fingersDraw == !UIPencilInteraction.prefersPencilOnlyDrawing)
    }
}

@MainActor struct NestingTests {
    let context = ModelContext(try! Persistence.memoryContainer())

    func setUp() throws -> (Book, PDFDocument, ReaderModel) {
        let book = try Library.importPDF(at: SamplePDF.writeFile(), into: context)
        let doc = try #require(PDFDocument(url: book.fileURL))
        return (book, doc, ReaderModel(book: book, document: doc, context: context))
    }

    func find(_ text: String, in doc: PDFDocument) throws -> PDFSelection {
        try #require(doc.findString(text, withOptions: []).first)
    }

    @Test func theSameWordsKeepOneMark() throws {
        let (book, doc, model) = try setUp()
        defer { Library.delete(book, from: context) }
        let first = try #require(model.highlight(try find("living fossil", in: doc), color: .yellow))
        let again = try #require(model.highlight(try find("living fossil", in: doc), color: .green))
        #expect(again.id == first.id && again.color == .green)
        #expect(model.annotations.count == 1)
    }

    @Test func overlappingPlainMarksOfOneColourMerge() throws {
        let (book, doc, model) = try setUp()
        defer { Library.delete(book, from: context) }
        model.highlight(try find("often called a living", in: doc), color: .yellow)
        let merged = try #require(model.highlight(try find("a living fossil", in: doc), color: .yellow))
        #expect(model.annotations.count == 1)
        #expect(merged.anchor?.quote.contains("often called a living fossil") == true)
        // Another colour stays apart.
        model.highlight(try find("fossil. Its lineage", in: doc), color: .blue)
        #expect(model.annotations.count == 2)
    }

    @Test func marksWithNotesNeverMerge() throws {
        let (book, doc, model) = try setUp()
        defer { Library.delete(book, from: context) }
        let noted = try #require(model.highlight(try find("often called a living", in: doc), color: .yellow))
        noted.taskRaw = "explain"
        noted.replyText = "…"
        model.highlight(try find("a living fossil", in: doc), color: .yellow)
        #expect(model.annotations.count == 2)
    }

    @Test func aWordInsideASentenceIsRuledAndLinked() throws {
        let (book, doc, model) = try setUp()
        defer { Library.delete(book, from: context) }
        let sentence = try #require(model.highlight(try find("It hedges against catastrophe", in: doc), color: .yellow, merge: false))
        sentence.taskRaw = "translate"
        sentence.replyText = "它防范灾难"
        sentence.replyState = .done
        model.run(.translate, on: try find("hedges", in: doc))
        let word = try #require(model.annotations.first { $0.anchor?.quote == "hedges" })
        #expect(word.style == .underline)
        #expect(model.parentNote(of: word.id)?.id == sentence.id)
        #expect(model.childNotes(of: sentence.id).map(\.id) == [word.id])
        #expect(model.innerHighlights(of: sentence.id).isEmpty)  // a rule, not a highlight: nothing to cut out
        model.cancelTask(word.id)
    }

    @Test func askingAboutTheSameWordsAgainFollowsUp() throws {
        let (book, doc, model) = try setUp()
        defer { Library.delete(book, from: context) }
        let mark = try #require(model.highlight(try find("living fossil", in: doc), color: .yellow, merge: false))
        mark.taskRaw = "translate"
        mark.replyText = "活化石"
        mark.replyState = .done
        model.run(.explain, on: try find("living fossil", in: doc))
        #expect(model.annotations.count == 1)
        #expect(mark.thread.first?.question == "解释一下这段。")
        model.cancelTask(mark.id)
    }
}

@MainActor struct RetranslationTests {
    private let quote = "It hedges against catastrophe"

    private func withReader(makeClient: @escaping (AIProviderKind, String, String) -> AIClient,
                            test: (ReaderModel, AISettings, PDFSelection) async throws -> Void) async throws {
        let suite = "GinkgoRetranslationTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let keys = KeyStore(service: suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            keys.setKey("", for: .openAI)
        }
        let settings = AISettings(defaults: defaults, keys: keys, makeClient: makeClient)
        settings.readerLanguage = "English"
        settings.provider = .openAI
        #expect(keys.setKey("test-key", for: .openAI))
        settings.setConsent(true, for: .openAI)

        let context = ModelContext(try Persistence.memoryContainer())
        let book = try Library.importPDF(at: SamplePDF.writeFile(), into: context)
        defer { Library.delete(book, from: context) }
        let doc = try #require(PDFDocument(url: book.fileURL))
        let model = ReaderModel(book: book, document: doc, context: context, aiSettings: settings)
        let selected = try #require(doc.findString(quote, withOptions: []).first)
        try await test(model, settings, selected)
    }

    @Test func retryTranslatesTheSamePassageWithTheModelSelectedAtTheTap() async throws {
        try await withReader(makeClient: { _, _, model in EchoTranslationClient(model: model) }) { model, settings, selection in
            settings.setModel("first-model", for: .openAI)
            model.run(.translate, on: selection)
            let note = try #require(model.notes.first)
            let firstTask = try #require(model.tasks[note.id])
            await firstTask.value
            #expect(note.replyModel == "OpenAI · first-model")
            #expect(note.replyText?.hasPrefix("first-model\n") == true)

            let history = [FollowUp(question: "What does hedge mean here?", answer: "Reduce risk.")]
            note.thread = history
            model.openConversation(note.id)
            settings.setModel("second-model", for: .openAI)
            model.retry(note.id)
            let retryTask = try #require(model.tasks[note.id])
            settings.setModel("next-request-model", for: .openAI)
            await retryTask.value

            let translated = try #require(note.replyText)
            #expect(translated.hasPrefix("second-model\n"))
            #expect(translated.contains("划出的原文：\n\(quote)\n\n"))
            #expect(note.replyModel == "OpenAI · second-model")
            #expect(note.replyState == .done && note.thread == history)
            #expect(note.anchor?.quote == quote && model.notes.map(\.id) == [note.id])
            #expect(model.expanded == note.id && !model.peeked.contains(note.id))
        }
    }

    @Test func aRequestWithoutAKeyGoesOutOnceTheKeyIsFilledIn() async throws {
        try await withReader(makeClient: { _, key, _ in EchoTranslationClient(model: key) }) { model, settings, selection in
            settings.setKey("", for: .openAI)
            model.run(.ask("Why hedge?"), on: selection)
            let note = try #require(model.notes.first)
            await model.tasks[note.id]?.value
            #expect(note.replyState == .failed && model.needsKey)

            // Closing Settings without a key asks nothing.
            model.fixKey(for: note.id)
            model.settingsClosed()
            #expect(model.tasks[note.id] == nil && note.replyState == .failed)

            settings.setKey("new-key", for: .openAI)
            model.peeked = []
            model.settingsClosed()
            let request = try #require(model.tasks[note.id])
            await request.value
            #expect(note.replyState == .done && note.question == "Why hedge?")
            #expect(note.replyText?.hasPrefix("new-key\n") == true)
            #expect(model.peeked.isEmpty)  // a card the reader had closed stays closed

            // Answered: another visit to Settings asks nothing more.
            settings.setKey("other-key", for: .openAI)
            model.settingsClosed()
            #expect(model.tasks[note.id] == nil)
        }
    }

    @Test func anUndoneRequestIsNotSentWhenTheKeyArrives() async throws {
        try await withReader(makeClient: { _, _, model in EchoTranslationClient(model: model) }) { model, settings, selection in
            settings.setKey("", for: .openAI)
            let mark = try #require(model.highlight(selection, color: .yellow))
            model.run(.translate, on: mark.id)
            await model.tasks[mark.id]?.value
            #expect(model.blocked[mark.id] != nil)
            model.removeNote(mark.id)
            settings.setKey("new-key", for: .openAI)
            model.settingsClosed()
            #expect(model.tasks[mark.id] == nil && !mark.hasNote)
        }
    }

    @Test func unsuccessfulRetranslationKeepsTheLastAnswerAndNewEdits() async throws {
        try await withReader(makeClient: { _, _, _ in FailingTranslationClient() }) { model, settings, selection in
            let note = try #require(model.highlight(selection, color: .yellow))
            let study = StudyNote(keyItems: KeyItems(items: [KeyItem(text: "hedge", meaning: "reduce risk")]))
            let history = [FollowUp(question: "How?", answer: "Diversification.")]
            note.taskRaw = AITask.translate.tag
            note.replyState = .done
            note.replyText = "Previous translation"
            note.replyModel = "Previous model"
            note.study = study
            note.thread = history

            func expectOriginalAnswer() {
                #expect(note.replyState == .done && note.replyText == "Previous translation")
                #expect(note.replyModel == "Previous model" && note.study == study)
                #expect(note.anchor?.quote == quote && note.thread == history && note.color == .green)
            }

            model.retry(note.id)
            let request = try #require(model.tasks[note.id])
            model.recolor(note.id, .green)
            await request.value
            #expect(note.replyError == AIError.refused.localizedDescription)
            expectOriginalAnswer()

            settings.setConsent(false, for: .openAI)
            model.retry(note.id)
            #expect(model.askingConsent == .openAI)
            model.answerConsent(false, for: .openAI)
            #expect(note.replyError != nil && note.replyError != AIError.refused.localizedDescription)
            expectOriginalAnswer()
        }
    }

    @Test func consentSendsOnlyToTheServiceAndModelChosenAtTheTap() async throws {
        try await withReader(makeClient: { provider, _, model in
            EchoTranslationClient(model: "\(provider.rawValue)/\(model)")
        }) { model, settings, selection in
            let note = try #require(model.highlight(selection, color: .yellow))
            note.taskRaw = AITask.translate.tag
            note.replyState = .done
            note.replyText = "Previous translation"
            settings.setConsent(false, for: .openAI)
            settings.setModel("chosen-model", for: .openAI)
            model.retry(note.id)
            #expect(model.askingConsent == .openAI && model.tasks[note.id] == nil)

            settings.setModel("later-model", for: .openAI)
            settings.provider = .anthropic
            var sentToSecondService = false
            model.hold(HeldRequest(note: UUID(), send: { sentToSecondService = true }, decline: {}), for: .anthropic)
            model.answerConsent(true, for: .openAI)
            let request = try #require(model.tasks[note.id])
            await request.value
            #expect(note.replyModel == "OpenAI · chosen-model")
            #expect(note.replyText?.hasPrefix("openAI/chosen-model\n") == true)
            #expect(model.askingConsent == .anthropic && !sentToSecondService && !settings.hasConsent(for: .anthropic))
            model.answerConsent(false, for: .anthropic)
            #expect(model.askingConsent == nil && !sentToSecondService)
        }
    }
}

private nonisolated struct EchoTranslationClient: AIClient {
    let model: String

    func stream(_ request: AIRequest) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            continuation.yield("\(model)\n\(request.user)")
            continuation.finish()
        }
    }
}

private nonisolated struct FailingTranslationClient: AIClient {
    func stream(_ request: AIRequest) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            continuation.yield("Incomplete new translation")
            continuation.finish(throwing: AIError.refused)
        }
    }
}

struct MarkSegmentTests {
    @Test func anOuterLineSplitsAroundAnInnerHighlight() {
        let line = CGRect(x: 0, y: 0, width: 300, height: 20)
        let hole = CGRect(x: 100, y: 0, width: 50, height: 20)
        let pieces = MarkPainter.segments(of: [line], around: [hole])
        #expect(pieces.count == 2)
        #expect(pieces[0].minX == 0 && pieces[0].maxX < hole.minX)
        #expect(pieces[1].minX > hole.maxX && pieces[1].maxX == 300)
    }

    @Test func holesOnOtherLinesAndEdgeSliversAreIgnored() {
        let line = CGRect(x: 0, y: 0, width: 300, height: 20)
        #expect(MarkPainter.segments(of: [line], around: [CGRect(x: 100, y: 40, width: 50, height: 20)]) == [line])
        // A hole at the very start leaves no sliver before it.
        let pieces = MarkPainter.segments(of: [line], around: [CGRect(x: 0, y: 0, width: 60, height: 20)])
        #expect(pieces.count == 1 && pieces[0].minX > 60)
    }
}

@MainActor struct OneCardTests {
    @Test func openingANoteClosesTheOneBefore() throws {
        let context = ModelContext(try Persistence.memoryContainer())
        let book = try Library.importPDF(at: SamplePDF.writeFile(), into: context)
        defer { Library.delete(book, from: context) }
        let doc = try #require(PDFDocument(url: book.fileURL))
        let model = ReaderModel(book: book, document: doc, context: context)
        let a = UUID(), b = UUID()
        model.peeked.insert(a)
        model.peeked.insert(b)
        #expect(model.peeked == [b])
    }

    @Test func floatingReviewCardsOpenOneAtATimeBeforeTheyFold() throws {
        let context = ModelContext(try Persistence.memoryContainer())
        let book = try Library.importPDF(at: SamplePDF.writeFile(), into: context)
        defer { Library.delete(book, from: context) }
        let doc = try #require(PDFDocument(url: book.fileURL))
        let model = ReaderModel(book: book, document: doc, context: context)
        let a = UUID(), b = UUID()
        model.mode = .review
        #expect(!model.isDigest(a))  // the margin column has room for whole cards
        model.cardsFloat = true
        #expect(model.isDigest(a) && model.isDigest(b))
        model.toggle(a)
        #expect(!model.isDigest(a) && model.isOpen(a) && model.isDigest(b))
        model.toggle(b)
        #expect(model.isDigest(a) && !model.isDigest(b))
        model.toggle(b)
        #expect(!model.isOpen(b) && model.isOpen(a))
        model.fold(a)  // from the card's menu, without opening it first
        #expect(!model.isOpen(a))
    }
}

@MainActor struct ConversationTests {
    @Test func followUpOpensTheNoteInTheSideColumn() throws {
        let context = ModelContext(try Persistence.memoryContainer())
        let book = try Library.importPDF(at: SamplePDF.writeFile(), into: context)
        defer { Library.delete(book, from: context) }
        let doc = try #require(PDFDocument(url: book.fileURL))
        let model = ReaderModel(book: book, document: doc, context: context)
        func note(_ text: String) throws -> AnnotationRecord {
            let selection = try #require(doc.findString(text, withOptions: []).first)
            let r = try #require(model.highlight(selection, color: .yellow, merge: false))
            r.taskRaw = "explain"; r.replyText = "…"; r.replyState = .done
            return r
        }
        let a = try note("living fossil"), b = try note("hibakujumoku")
        model.peeked.insert(a.id)
        model.openConversation(a.id, compose: true)
        #expect(model.expanded == a.id && model.composeOnOpen)
        #expect(!model.peeked.contains(a.id))  // no floating copy of what the column shows
        model.toggle(b.id)
        #expect(model.expanded == b.id)        // another note's tab switches the conversation
        model.foldAll()
        #expect(model.expanded == nil && !model.composeOnOpen)
    }
}

@MainActor struct EdgeSwipeTests {
    @Test func aPageWithNoNotesOnScreenIgnoresTheSwipe() throws {
        let context = ModelContext(try Persistence.memoryContainer())
        let book = try Library.importPDF(at: SamplePDF.writeFile(), into: context)
        defer { Library.delete(book, from: context) }
        let doc = try #require(PDFDocument(url: book.fileURL))
        let model = ReaderModel(book: book, document: doc, context: context)
        let selection = try #require(doc.findString("living fossil", withOptions: []).first)
        let note = try #require(model.highlight(selection, color: .yellow, merge: false))
        note.taskRaw = "explain"; note.replyText = "…"; note.replyState = .done
        model.revealSideColumn()  // no PDF view, so nothing is laid out on screen
        #expect(model.expanded == nil)
    }
}

@MainActor struct ConsentTests {
    private func model() throws -> (ReaderModel, Book, ModelContext) {
        let context = ModelContext(try Persistence.memoryContainer())
        let book = try Library.importPDF(at: SamplePDF.writeFile(), into: context)
        let doc = try #require(PDFDocument(url: book.fileURL))
        return (ReaderModel(book: book, document: doc, context: context), book, context)
    }

    @Test func declinedRequestsFailAndAgreedOnesAreSent() throws {
        let (model, book, context) = try model()
        defer { Library.delete(book, from: context) }
        let defaults = UserDefaults.standard
        let key = AISettings.consentKey(.anthropic)
        let before = defaults.object(forKey: key)
        defer { defaults.set(before, forKey: key) }
        defaults.removeObject(forKey: key)

        var sent: [String] = [], declined: [String] = []
        let a = UUID(), b = UUID()
        model.hold(HeldRequest(note: a, send: { sent.append("a") }, decline: { declined.append("a") }), for: .anthropic)
        // A newer request on the same note replaces the older one.
        model.hold(HeldRequest(note: a, send: { sent.append("a2") }, decline: { declined.append("a2") }), for: .anthropic)
        model.hold(HeldRequest(note: b, send: { sent.append("b") }, decline: { declined.append("b") }), for: .anthropic)
        #expect(model.askingConsent == .anthropic)
        model.answerConsent(false, for: .anthropic)
        #expect(declined == ["a2", "b"] && sent.isEmpty)
        #expect(model.askingConsent == nil && !AISettings.shared.hasConsent(for: .anthropic))

        model.hold(HeldRequest(note: a, send: { sent.append("a") }, decline: {}), for: .anthropic)
        model.answerConsent(true, for: .anthropic)
        #expect(sent == ["a"] && AISettings.shared.hasConsent(for: .anthropic))
    }

    @Test func deletingANoteDropsItsHeldRequest() throws {
        let (model, book, context) = try model()
        defer { Library.delete(book, from: context) }
        var sent = false
        let id = UUID()
        model.hold(HeldRequest(note: id, send: { sent = true }, decline: {}), for: .openAI)
        model.cancelTask(id)
        #expect(model.askingConsent == nil)
        model.answerConsent(true, for: .openAI)
        #expect(!sent)
    }
}

@MainActor struct LocalizationTests {
    /// The app's English strings, whatever language the test run is pinned to.
    private var english: Bundle {
        get throws { try #require(Bundle.main.path(forResource: "en", ofType: "lproj").flatMap(Bundle.init(path:))) }
    }

    /// Plural rules follow the locale (Chinese has no singular), so the English ones need an English locale.
    @Test func englishHasTranslationsAndPlurals() throws {
        let en = try english
        #expect(String(localized: "书库", bundle: en) == "Library")
        #expect(String(localized: "把文字发给 \("OpenAI")？", bundle: en) == "Send text to OpenAI?")
        #expect(String(localized: "\(1) 条 AI 批注", bundle: en, locale: Locale(identifier: "en")) == "1 AI note")
        #expect(String(localized: "\(3) 条 AI 批注", bundle: en, locale: Locale(identifier: "en")) == "3 AI notes")
        #expect(String(localized: "读到第 \(4) / \(10) 页", bundle: en) == "Page 4 of 10")
        #expect(String(localized: "目录与页码", bundle: en) == "Contents & Pages")
        #expect(String(localized: "回到第 \(12) 页", bundle: en) == "Back to page 12")
        #expect(String(localized: "\(1) 条批注", bundle: en, locale: Locale(identifier: "en")) == "1 annotation")
        #expect(String(localized: "\(5) 条批注", bundle: en, locale: Locale(identifier: "en")) == "5 annotations")
    }

    @Test func bothLanguagesShip() {
        #expect(Set(Bundle.main.localizations).isSuperset(of: ["en", "zh-Hans"]))
        #expect(Bundle.main.developmentLocalization == "en")
    }
}

@MainActor struct PageWritingTests {
    private let view = WritingTestPDFView()
    private let page = PDFPage()
    private let model: ReaderModel

    init() throws {
        let document = PDFDocument()
        document.insert(page, at: 0)
        let book = Book(title: "Writing", fileName: "writing.pdf", pageCount: 1, coverData: nil)
        let context = ModelContext(try Persistence.memoryContainer())
        context.insert(book)
        model = ReaderModel(book: book, document: document, context: context)
        view.document = document
        model.pdfView = view
    }

    private func canvas() throws -> PKCanvasView {
        let canvas = try #require(model.pageInk.pdfView(view, overlayViewFor: page) as? PKCanvasView)
        canvas.frame = page.bounds(for: .cropBox)
        return canvas
    }

    private func stroke(at y: CGFloat, ink: PKInk.InkType = .pen) -> PKStroke {
        let points = [CGFloat(20), 35, 50].enumerated().map { i, x in
            PKStrokePoint(location: CGPoint(x: x, y: y), timeOffset: Double(i) * 0.1,
                          size: CGSize(width: 2, height: 2), opacity: 1, force: 1, azimuth: 0, altitude: .pi / 2)
        }
        return PKStroke(ink: PKInk(ink, color: .black), path: PKStrokePath(controlPoints: points, creationDate: .now))
    }

    @Test func aPenDownDefersPendingInkAndRejectsAnOverlappingUndoTap() throws {
        let ink = model.pageInk
        let canvas = try canvas()
        let firstStroke = stroke(at: 60)
        canvas.drawing = PKDrawing(strokes: [firstStroke])
        ink.canvasViewDrawingDidChange(canvas)
        ink.canvasViewDidBeginUsingTool(canvas)
        let overlappingTouch = ProcessInfo.processInfo.systemUptime
        #expect(!ink.allowsFingerUndo(startedAt: overlappingTouch))
        ink.flushPending()
        #expect(model.inkDrawing(page: 0) == nil)
        canvas.drawing = PKDrawing(strokes: [firstStroke, stroke(at: 80)])
        ink.canvasViewDrawingDidChange(canvas)
        ink.canvasViewDidEndUsingTool(canvas)
        ink.flushPending()
        #expect(model.inkDrawing(page: 0)?.strokes.count == 2)
        #expect(!ink.allowsFingerUndo(startedAt: overlappingTouch))
        #expect(ink.allowsFingerUndo(startedAt: ProcessInfo.processInfo.systemUptime))
    }

    @Test func lateCallbacksFromADismissedCanvasCannotOverwriteNewInk() throws {
        let ink = model.pageInk
        let old = try canvas()
        // The pending lasso must be interpreted before the page leaves, or it will return as a pencil scribble.
        old.drawing = PKDrawing(strokes: [stroke(at: 60), stroke(at: 70, ink: .pencil)])
        ink.canvasViewDrawingDidChange(old)
        ink.pdfView(view, willEndDisplayingOverlayView: old, for: page)
        let current = try canvas()
        #expect(current.drawing.strokes.count == 1)
        current.drawing = PKDrawing(strokes: current.drawing.strokes + [stroke(at: 80)])
        ink.canvasViewDrawingDidChange(current)
        old.drawing = PKDrawing()
        ink.canvasViewDrawingDidChange(old)
        ink.pdfView(view, willEndDisplayingOverlayView: old, for: page)
        ink.flushPending()
        #expect(model.inkDrawing(page: 0)?.strokes.count == 2)
        #expect(try canvas() === current)
    }

    @Test func redoAfterRemovingTheLastStrokeRestoresCanvasAndPersistedInk() throws {
        let ink = model.pageInk
        let canvas = try canvas()
        let original = PKDrawing(strokes: [stroke(at: 60)])
        let manager = try #require(view.undoManager)
        manager.groupsByEvent = false
        manager.beginUndoGrouping()
        canvas.drawing = original
        ink.canvasViewDrawingDidChange(canvas)
        ink.flushPending()
        manager.endUndoGrouping()
        try model.context.save()
        model.undo()
        #expect(canvas.drawing.strokes.isEmpty && model.inkDrawing(page: 0) == nil)
        #expect(model.allRecords.isEmpty)
        model.redo()
        try model.context.save()
        #expect(canvas.drawing.strokes.first?.renderBounds == original.strokes.first?.renderBounds)
        let reopened = ModelContext(model.context.container)
        let saved = try #require(reopened.fetch(FetchDescriptor<AnnotationRecord>()).first { $0.kind == .ink })
        let drawing = try PKDrawing(data: #require(saved.inkData))
        #expect(drawing.strokes.count == 1 && drawing.strokes.first?.renderBounds == original.strokes.first?.renderBounds)
    }
}

private final class WritingTestPDFView: PDFView {
    private let history = UndoManager()
    override var undoManager: UndoManager? { history }
}

@MainActor @Suite struct ReaderUXOptimizationTests {
    let context = ModelContext(try! Persistence.memoryContainer())

    @Test func sameLineNoteTabsStackWithoutOverlapping() {
        let a = UUID(), b = UUID(), far = UUID()
        let line = CGRect(x: 80, y: 200, width: 420, height: 22)
        let word = CGRect(x: 240, y: 200, width: 90, height: 22)
        let lower = CGRect(x: 80, y: 360, width: 300, height: 22)
        let geometry: [UUID: NoteGeometry] = [
            a: NoteGeometry(lines: [line]),
            b: NoteGeometry(lines: [word]),
            far: NoteGeometry(lines: [lower]),
        ]
        let tops = FoldedNotesLayer.tabPositions(for: [a, b, far], geometry: geometry)
        let firstY = try! #require(tops[a])
        let secondY = try! #require(tops[b])
        let farY = try! #require(tops[far])
        #expect(firstY == line.minY - 4)
        #expect(secondY >= firstY + Theme.Tab.height + Theme.Tab.gap)
        #expect(farY == lower.minY - 4)
    }

    @Test func selectionMenuFlipsAboveNearBottomEdge() {
        let midRect = CGRect(x: 120, y: 300, width: 200, height: 24)
        #expect(SelectionMenu.menuY(for: midRect, viewportHeight: 820, chromeVisible: true) == midRect.maxY + Theme.MenuLayout.offset)

        let bottomRect = CGRect(x: 120, y: 760, width: 200, height: 24)
        let flipped = SelectionMenu.menuY(for: bottomRect, viewportHeight: 820, chromeVisible: true)
        #expect(flipped == bottomRect.minY - Theme.MenuLayout.offset)
        #expect(flipped < bottomRect.minY)
    }

    @Test func comfortableFitScaleCapsWideBookPagesAndLeavesPortraitFullWidth() {
        let bookPage = CGSize(width: 432, height: 648)
        let slidePage = CGSize(width: 960, height: 540)
        // Portrait iPad fills its width.
        #expect(ReaderPDFView.comfortableFitScale(rawFit: 1.8, viewWidth: 834, pageSize: bookPage) == 1.8)
        // Wide landscape iPad caps portrait book pages to Theme.Reader.maxPageWidth.
        let wideScale = ReaderPDFView.comfortableFitScale(rawFit: 2.6, viewWidth: 1200, pageSize: bookPage)
        #expect(abs(wideScale - 2.6 * (Theme.Reader.maxPageWidth / 1200)) < 0.001)
        // Landscape slides get the wider slide column.
        let slideScale = ReaderPDFView.comfortableFitScale(rawFit: 1.25, viewWidth: 1200, pageSize: slidePage)
        #expect(abs(slideScale - 1.25 * (Theme.Reader.maxSlideWidth / 1200)) < 0.001)
    }

    @Test func userPinchZoomMultiplierSurvivesSidebarResize() throws {
        let doc = try #require(PDFDocument(url: SamplePDF.writeFile()))
        let view = ReaderPDFView(frame: CGRect(x: 0, y: 0, width: 1194, height: 834))
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        view.document = doc
        view.layoutSubviews()
        let initialScale = view.scaleFactor
        #expect(initialScale > 0)

        // Simulate a user pinching to zoom 1.35x.
        view.scaleFactor = initialScale * 1.35
        view.noteUserZoom()
        #expect(abs(view.zoomMultiplier - 1.35) < 0.03)

        // Opening the side column shrinks the PDFView width; user's relative zoom multiplier stays intact.
        view.frame = CGRect(x: 0, y: 0, width: 764, height: 834)
        view.layoutSubviews()
        #expect(abs(view.zoomMultiplier - 1.35) < 0.03)
        let expectedBase = ReaderPDFView.comfortableFitScale(rawFit: view.scaleFactorForSizeToFit,
                                                             viewWidth: 764, pageSize: SamplePDF.pageSize)
        #expect(abs(view.scaleFactor - expectedBase * view.zoomMultiplier) < 0.02)
    }

    @Test func revealingFromNotesPanelClosesPanelRecordsOriginAndStepsNeighbors() throws {
        let book = try Library.importPDF(at: SamplePDF.writeFile(), into: context)
        defer { Library.delete(book, from: context) }
        let doc = try #require(PDFDocument(url: book.fileURL))
        let model = ReaderModel(book: book, document: doc, context: context)

        let firstSel = try #require(doc.findString("living fossil", withOptions: []).first)
        let lastSel = try #require(doc.findString("ordinary work", withOptions: []).first)
        let firstNote = try #require(model.highlight(firstSel, color: .yellow, merge: false))
        firstNote.taskRaw = "explain"; firstNote.replyText = "早期活化石"; firstNote.replyState = .done
        let lastNote = try #require(model.highlight(lastSel, color: .blue, merge: false))
        lastNote.taskRaw = "translate"; lastNote.replyText = "平凡的工作"; lastNote.replyState = .done
        model.reload()

        #expect(model.neighborNote(from: firstNote.id, offset: -1) == nil)
        #expect(model.neighborNote(from: firstNote.id, offset: 1)?.id == lastNote.id)
        #expect(model.neighborNote(from: lastNote.id, offset: -1)?.id == firstNote.id)

        model.showNotes = true
        model.reveal(lastNote.id)
        #expect(!model.showNotes)
        #expect(model.jumpOriginPage == 0)
        #expect(firstNote.matchesSearch("活化石"))
        #expect(!firstNote.matchesSearch("不存在的词"))
    }

    @Test func steppingAfterAJumpKeepsThePageToReturnTo() throws {
        let doc = PDFDocument()
        for i in 0..<30 { doc.insert(PDFPage(), at: i) }
        let book = Book(title: "Jumps", fileName: "jumps.pdf", pageCount: 30, coverData: nil)
        context.insert(book)
        let model = ReaderModel(book: book, document: doc, context: context)
        let note = AnnotationRecord(kind: .highlight, anchor: .pdf(PDFAnchor(pageIndex: 25, rects: [], quote: "")))
        note.book = book
        context.insert(note)
        model.reload()

        model.goToPage(4)
        model.goToPage(20)
        #expect(model.jumpOriginPage == 4)
        model.goToPage(21, recordOrigin: false)
        model.reveal(note.id, recordOrigin: false)
        #expect(model.jumpOriginPage == 4)
        model.returnToOriginPage()
        #expect(model.currentPageIndex == 4)
    }

    @Test func outlineExtractionReadsNestedChaptersAndTracksActiveSection() throws {
        let doc = try #require(PDFDocument(url: SamplePDF.writeFile()))
        let root = PDFOutline()
        let ch1 = PDFOutline()
        ch1.label = "Chapter 1"
        ch1.destination = PDFDestination(page: try #require(doc.page(at: 0)), at: .zero)
        let sec1 = PDFOutline()
        sec1.label = "Section 1.1"
        sec1.action = PDFActionGoTo(destination: PDFDestination(page: try #require(doc.page(at: 1)), at: .zero))
        ch1.insertChild(sec1, at: 0)
        let ch2 = PDFOutline()
        ch2.label = "Chapter 2"
        ch2.destination = PDFDestination(page: try #require(doc.page(at: min(2, doc.pageCount - 1))), at: .zero)
        root.insertChild(ch1, at: 0)
        root.insertChild(ch2, at: 1)
        doc.outlineRoot = root

        let entries = OutlineEntry.extract(from: doc)
        #expect(entries.map(\.title) == ["Chapter 1", "Section 1.1", "Chapter 2"])
        #expect(entries.map(\.level) == [0, 1, 0])
        #expect(OutlineEntry.activeID(in: entries, at: 0) == 0)
        #expect(OutlineEntry.activeID(in: entries, at: 1) == 1)
    }

    @Test func renamingTrimsTitleIgnoresBlankAndKeepsPDFFile() throws {
        let book = try Library.importPDF(at: SamplePDF.writeFile(), into: context)
        defer { Library.delete(book, from: context) }
        let filePath = book.fileURL.path
        Library.rename(book, to: "   ", in: context)
        #expect(book.title == "A Living Fossil")
        Library.rename(book, to: "  银杏手记  ", in: context)
        #expect(book.title == "银杏手记")
        #expect(FileManager.default.fileExists(atPath: filePath))
    }
}
