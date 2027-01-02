import GinkgoAI
import GinkgoCore
import PDFKit
import SwiftUI

/// What a note is waiting for beyond its first answer.
enum NoteActivity {
    case answer, keyItems, analysis, followUp
}

/// AI requests behind the margin notes: the first answer, then follow-up questions, and for a language the
/// reader is learning, a word card or the key expressions and an optional grammar walk-through.
extension ReaderModel {
    /// Runs (or re-runs) an AI task on an existing annotation; the answer streams into its card.
    func run(_ task: AITask, on id: UUID) {
        guard let record = annotation(id), let anchor = record.anchor else { return }
        let before = AnnotationSnapshot(record)
        registerUndo(String(localized: "AI 批注")) { $0.revert(to: before) }
        let retranslating = task == .translate && record.taskRaw == task.tag
        let previousTranslation = retranslating && record.replyState == .done ? before : nil
        // A new translation replaces this answer. The reader's conversation still belongs to the same passage.
        if !retranslating { record.thread = [] }
        record.taskRaw = task.tag
        switch task {
        case .ask(let q), .handwritten(let q): record.question = q
        default: break
        }
        record.replyText = nil
        record.replyError = nil
        record.replyModel = nil
        record.study = StudyNote()
        record.replyState = .pending
        if expanded != id { peeked.insert(id) }
        collapsed.remove(id)
        focused = id

        let context = passageContext(anchor)
        let learning = task == .translate && aiSettings.isLearning(anchor.quote)
        let level = aiSettings.learnerLevel

        func failed(_ message: String) {
            if let previousTranslation {
                record.replyText = previousTranslation.replyText
                record.replyModel = previousTranslation.replyModel
                record.studyData = previousTranslation.studyData
                record.replyState = .done
            } else {
                record.replyState = .failed
            }
            record.replyError = message
        }

        if learning, PassageShape.isLookup(anchor.quote) {
            // A word looked up inside a translated sentence: the card should read it the way that translation does.
            let sentence = parentNote(of: id).flatMap { parent -> (text: String, translation: String)? in
                guard parent.taskRaw == AITask.translate.tag, let quote = parent.anchor?.quote,
                      let translation = parent.replyText, !translation.isEmpty else { return nil }
                return (quote, translation)
            }
            perform(id, .answer, { client in
                let request = PromptBuilder.wordCard(context: context, level: level, sentence: sentence)
                let card = try StudyJSON.decode(WordCard.self, from: try await client.collect(request))
                try Task.checkCancellation()
                record.study = StudyNote(word: card)
                record.replyText = card.summary
                record.replyState = .done
            }, failed: failed)
            return
        }

        let request = PromptBuilder.request(for: task, context: context, learning: learning)
        perform(id, .answer, { [weak self] client in
            var text = ""
            for try await chunk in client.stream(request) {
                try Task.checkCancellation()
                text += chunk
                record.replyText = text
                record.replyState = .streaming
            }
            try Task.checkCancellation()
            record.replyState = .done
            guard learning, let self else { return }
            try? self.context.save()
            self.busy[id] = .keyItems
            await self.loadKeyItems(record, context: context, translation: text, level: level, client: client)
        }, failed: failed)
    }

    func retry(_ id: UUID) {
        guard let record = annotation(id) else { return }
        let task: AITask = switch record.taskRaw {
        case "translate": .translate
        case "explain": .explain
        case "handwritten": .handwritten(record.question ?? "")
        default: .ask(record.question ?? "")
        }
        run(task, on: id)
    }

    // MARK: Follow-ups

    /// Asks a further question on a note. The answer streams in under the earlier ones; undo takes the round back.
    func followUp(_ question: String, on id: UUID) {
        let question = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty, let record = annotation(id), let anchor = record.anchor, record.replyState == .done else { return }
        let before = AnnotationSnapshot(record)
        registerUndo(String(localized: "追问")) { $0.revert(to: before, name: String(localized: "追问")) }
        let history = record.thread.filter { $0.error == nil }
        record.thread = history + [FollowUp(question: question)]
        peeked.insert(id)
        collapsed.remove(id)
        focused = id

        let study = record.study
        let material = FollowUpMaterial(task: record.taskLabel, question: record.question, answer: record.replyText ?? "",
                                        keyItems: study.keyItems?.items ?? [], analysis: study.analysis?.summary)
        let learning = record.taskRaw == "translate" && aiSettings.isLearning(anchor.quote)
        let request = PromptBuilder.followUp(context: passageContext(anchor), material: material, history: history,
                                             question: question, level: learning ? aiSettings.learnerLevel : nil)
        perform(id, .followUp) { client in
            var text = ""
            for try await chunk in client.stream(request) {
                try Task.checkCancellation()
                text += chunk
                record.updateLastTurn { $0.answer = text }
            }
        } failed: { message in
            record.updateLastTurn { $0.error = message }
        }
    }

    /// Asks a failed follow-up again.
    func retryFollowUp(_ id: UUID) {
        guard let record = annotation(id), let last = record.thread.last, last.error != nil else { return }
        record.thread.removeLast()
        followUp(last.question, on: id)
    }

    // MARK: Learning a language

    func retryKeyItems(_ id: UUID) {
        guard let record = annotation(id), let anchor = record.anchor, let translation = record.replyText else { return }
        let context = passageContext(anchor), level = aiSettings.learnerLevel
        perform(id, .keyItems) { [weak self] client in
            await self?.loadKeyItems(record, context: context, translation: translation, level: level, client: client)
        } failed: { message in
            record.study.keyItemsError = message
        }
    }

    /// Key expressions are an extra: if they fail, the translation stands and the card offers a retry.
    private func loadKeyItems(_ record: AnnotationRecord, context: PassageContext, translation: String,
                              level: LearnerLevel, client: AIClient) async {
        record.study.keyItemsError = nil
        do {
            let text = try await client.collect(PromptBuilder.keyItems(context: context, translation: translation, level: level))
            try Task.checkCancellation()
            record.study.keyItems = try StudyJSON.decode(KeyItems.self, from: text)
        } catch {
            guard !Task.isCancelled else { return }
            record.study.keyItemsError = error.localizedDescription
        }
    }

    /// The grammar walk-through, asked for from the card. Opens the note in full to show it.
    func analyze(_ id: UUID) {
        guard let record = annotation(id), let anchor = record.anchor, let translation = record.replyText else { return }
        let context = passageContext(anchor), level = aiSettings.learnerLevel
        let hint = record.study.keyItems?.analysisHint
        record.study.analysisError = nil
        expand(id)
        perform(id, .analysis) { client in
            let text = try await client.collect(PromptBuilder.analysis(context: context, translation: translation, hint: hint, level: level))
            try Task.checkCancellation()
            record.study.analysis = try StudyJSON.decode(SentenceAnalysis.self, from: text)
        } failed: { message in
            record.study.analysisError = message
        }
    }

    // MARK: Plumbing

    /// One request at a time per note. A newer one replaces an older; `busy` tells the card what is in flight.
    private func perform(_ id: UUID, _ activity: NoteActivity, _ work: @escaping (AIClient) async throws -> Void,
                         failed: @escaping (String) -> Void) {
        cancelTask(id)
        busy[id] = activity
        // An outstanding consent prompt belongs to the same model and service the reader chose at the tap.
        let provider = aiSettings.provider, revision = aiSettings.keyRevision
        let configuredClient = Result { try aiSettings.client() }
        let send: () -> Void = { [weak self] in
            self?.send(id, BlockedRequest(activity: activity, provider: provider, keyRevision: revision),
                       using: configuredClient, work: work, failed: failed)
        }
        if case .success = configuredClient, !aiSettings.hasConsent(for: provider) {
            hold(HeldRequest(note: id, send: send,
                             decline: { [weak self] in
                                 failed(String(localized: "没有发送。同意把文字发给 \(provider.displayName) 后才能回答。"))
                                 self?.busy[id] = nil
                                 try? self?.context.save()
                             }), for: provider)
        } else {
            send()
        }
    }

    private func send(_ id: UUID, _ asked: BlockedRequest, using configuredClient: Result<(AIClient, label: String), Error>,
                      work: @escaping (AIClient) async throws -> Void, failed: @escaping (String) -> Void) {
        tasks[id] = Task { [weak self] in
            do {
                try Task.checkCancellation()
                let (client, label) = try configuredClient.get()
                if asked.activity == .answer { self?.annotation(id)?.replyModel = label }
                try await work(client)
            } catch {
                guard !Task.isCancelled else { return }
                failed(error.localizedDescription)
                if (error as? AIError)?.concernsKey == true { self?.blocked[id] = asked }
                if let detail = (error as? AIError)?.detail { Self.log.error("AI request failed: \(detail, privacy: .public)") }
            }
            guard let self, !Task.isCancelled else { return }
            busy[id] = nil
            tasks[id] = nil
            try? context.save()
        }
    }

    func cancelTask(_ id: UUID) {
        tasks[id]?.cancel()
        tasks[id] = nil
        busy[id] = nil
        blocked[id] = nil
        held.removeAll { $0.request.note == id }
    }

    // MARK: API key

    /// Without a key no request can succeed, so a failed card offers to fill one in rather than to try again.
    var needsKey: Bool { !aiSettings.hasKey }

    /// Opens Settings from a failed card. That card asks again once the key has changed, even if it failed in an
    /// earlier session.
    func fixKey(for id: UUID) {
        if blocked[id] == nil {
            blocked[id] = BlockedRequest(activity: .answer, provider: aiSettings.provider, keyRevision: aiSettings.keyRevision)
        }
        showSettings = true
    }

    func settingsClosed() {
        refreshFingerInput()
        resumeBlocked()
    }

    /// Asks again whatever failed over the key, if the reader has since changed the key or the service.
    func resumeBlocked() {
        guard aiSettings.hasKey else { return }
        let ready = blocked.filter { $0.value.provider != aiSettings.provider || $0.value.keyRevision != aiSettings.keyRevision }
        guard !ready.isEmpty else { return }
        // Asking opens each note's card; leave open what the reader had open.
        let open = (peeked, expanded, focused, lastOpened)
        for record in annotations {
            guard let request = ready[record.id] else { continue }
            blocked[record.id] = nil
            // The note may have been undone or answered in the meantime.
            guard record.hasNote else { continue }
            switch request.activity {
            case .answer: if record.replyError != nil { retry(record.id) }
            case .keyItems: retryKeyItems(record.id)
            case .analysis: analyze(record.id)
            case .followUp: retryFollowUp(record.id)
            }
        }
        (peeked, expanded, focused, lastOpened) = open
    }

    // MARK: Consent

    /// Keeps a request until the reader answers. A newer request on the same note replaces the older one.
    func hold(_ request: HeldRequest, for provider: AIProviderKind) {
        held.removeAll { $0.request.note == request.note }
        held.append((provider, request))
    }

    /// Only release requests addressed to the service named by the alert the reader answered.
    func answerConsent(_ agree: Bool, for provider: AIProviderKind) {
        guard askingConsent == provider else { return }
        let waiting = held.filter { $0.provider == provider }.map(\.request)
        held.removeAll { $0.provider == provider }
        if agree { aiSettings.setConsent(true, for: provider) }
        for request in waiting { agree ? request.send() : request.decline() }
    }

    private func passageContext(_ anchor: GinkgoCore.Anchor) -> PassageContext {
        PassageContext(bookTitle: book.title, passage: anchor.quote, surrounding: surroundingText(of: anchor),
                       readerLanguage: aiSettings.readerLanguage)
    }
}

/// A request the AI service turned down over its key, and the settings it was made with.
struct BlockedRequest {
    let activity: NoteActivity
    let provider: AIProviderKind
    let keyRevision: Int
}

/// An AI request held until the reader says whether text may go to the AI service.
struct HeldRequest {
    let note: UUID
    let send: () -> Void
    let decline: () -> Void
}

extension AnnotationRecord {
    func updateLastTurn(_ change: (inout FollowUp) -> Void) {
        var turns = thread
        guard !turns.isEmpty else { return }
        change(&turns[turns.count - 1])
        thread = turns
    }
}
