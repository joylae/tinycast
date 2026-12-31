import Foundation
import Observation

@MainActor
@Observable
final class QuickActionChatSession {
    enum Turn {
        case initial
        case followUp(String)
        case regenerate
    }

    let action: QuickAction
    let original: String
    let chat: AIChatState
    let toolSessionID = UUID()
    private let instructions: String
    private let provider: @MainActor (AIModelSelection?, UUID) async throws -> any AIProvider
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var cachedDiff: (result: String, chunks: [TextDiffEngine.Chunk])?
    private(set) var isPreparing = false

    init(
        action: QuickAction, original: String, instructions: String, model: AIModelSelection?,
        chat: AIChatState,
        provider: @escaping @MainActor (AIModelSelection?, UUID) async throws -> any AIProvider
    ) {
        self.action = action
        self.original = original
        self.instructions = instructions
        self.chat = chat
        self.provider = provider
        chat.usePreset(
            ChatPreset(
                name: action.title, iconSymbol: action.symbol, instructions: instructions,
                model: model))
    }

    var isWorking: Bool { isPreparing || chat.isStreaming }

    @discardableResult
    func start(_ turn: Turn) -> Bool {
        guard !isWorking else { return false }
        if case .followUp(let text) = turn {
            guard !chat.session.messages.isEmpty,
                !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { return false }
        }
        isPreparing = true
        let model = chat.session.model
        work = Task { [weak self, provider, toolSessionID] in
            guard !Task.isCancelled else { return }
            let resolved: any AIProvider
            do {
                resolved = try await provider(model, toolSessionID)
            } catch {
                guard !Task.isCancelled, let self else { return }
                finishPreparing()
                chat.report(error.localizedDescription)
                return
            }
            guard !Task.isCancelled, let self else { return }
            finishPreparing()
            guard chat.session.model == model else {
                start(turn)
                return
            }
            run(chat.session.messages.isEmpty ? .initial : turn, using: resolved)
        }
        return true
    }

    private func run(_ turn: Turn, using provider: any AIProvider) {
        let budget = provider is AppleIntelligenceProvider
            ? AppleIntelligence.contextBudget : ChatSession.defaultTextBudget
        let limit = QuickActionRunner.maxOutputTokens(for: action, selection: original, on: provider)
        switch turn {
        case .initial:
            chat.send(
                original, using: provider, instructions: instructions, contextBudget: budget,
                requestText: QuickActionPrompt.message(for: action, selection: original),
                maxOutputTokens: limit)
        case .followUp(let text):
            chat.send(
                text, using: provider, instructions: instructions, contextBudget: budget,
                maxOutputTokens: limit)
        case .regenerate:
            chat.regenerate(
                using: provider, instructions: instructions, contextBudget: budget,
                maxOutputTokens: limit)
        }
    }

    private func finishPreparing() {
        isPreparing = false
        work = nil
    }

    func stop() {
        work?.cancel()
        if isPreparing { chat.report(String(localized: "Cancelled")) }
        finishPreparing()
        chat.cancel()
    }

    var diff: [TextDiffEngine.Chunk] {
        guard action.showsDiff, let result = chat.lastCompletedResult else { return [] }
        if let cachedDiff, cachedDiff.result == result { return cachedDiff.chunks }
        let chunks = TextDiffEngine.diff(original: original, modified: result)
        cachedDiff = (result, chunks)
        return chunks
    }
}
