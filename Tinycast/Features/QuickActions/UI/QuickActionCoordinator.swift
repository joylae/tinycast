import AppKit
import Observation

@MainActor
@Observable
final class QuickActionCoordinator {
    private struct NoteSelection {
        let editor: NoteTextView
        let document: NoteEditorInput
        let range: NSRange
        let text: String
    }

    private enum Target {
        case external(NSRunningApplication?, anchor: TextInjector.SelectionAnchor? = nil)
        case note(NoteSelection)
    }

    private let settings: AppSettings
    private let store: QuickActionSettingsStore
    private let customActions: CustomQuickActionStore
    private let injector: TextInjector
    private let appIndex: AppIndex
    private let hotKeys: HotKeyManager
    private let favorites: FavoritesStore
    private let visibility: VisibilityStore
    private let ranking: LauncherRankingStore
    private let aliases: AliasStore
    private let paletteCoordinator: PaletteCoordinator
    private let panels = QuickActionPanelController()
    private var preview: (session: QuickActionChatSession, target: Target)?
    var chatSession: QuickActionChatSession? { preview?.session }
    var canContinueInChat: Bool {
        guard let chatSession, settings.aiEnabled, !chatSession.isPreparing else { return false }
        return !chatSession.chat.session.messages.isEmpty
    }
    private unowned let core: AppCore

    private static let launcherCommands = Set(BuiltInQuickAction.allCases.map(CommandID.init))

    /// One at a time: two runs race for one selection, and the second overwrites the first's work.
    @ObservationIgnored private var running: Task<Void, Never>?
    @ObservationIgnored private var generation = 0
    /// Cancellation is cooperative, so a cancelled run must not hide the pill a newer run showed.
    @ObservationIgnored private var progressOwner: Int?

    init(
        settings: AppSettings, store: QuickActionSettingsStore,
        customActions: CustomQuickActionStore, injector: TextInjector,
        appIndex: AppIndex, hotKeys: HotKeyManager, favorites: FavoritesStore,
        visibility: VisibilityStore, ranking: LauncherRankingStore, aliases: AliasStore,
        paletteCoordinator: PaletteCoordinator, core: AppCore
    ) {
        self.settings = settings
        self.store = store
        self.customActions = customActions
        self.injector = injector
        self.appIndex = appIndex
        self.hotKeys = hotKeys
        self.favorites = favorites
        self.visibility = visibility
        self.ranking = ranking
        self.aliases = aliases
        self.paletteCoordinator = paletteCoordinator
        self.core = core
    }

    func applyEnabled() {
        appIndex.setCommandsVisible(Self.launcherCommands, settings.quickActionsEnabled)
        applyCustomQuickActionsPresence()
        guard settings.quickActionsEnabled else {
            let wasPreviewing = chatSession != nil
            cancel()
            if wasPreviewing { core.quickAICoordinator.leave() }
            core.applyInstalledAILifecycle()
            return
        }
        core.applyInstalledAILifecycle()
        store.resolveModel(
            appleIntelligenceAvailable: core.aiSettings.isAppleIntelligenceAvailable(),
            fallback: core.aiSettings.defaultModel)
        loadLanguages()
    }

    /// Enabling is consent: reading a selection and typing over it both need Accessibility.
    func setEnabled(_ enabled: Bool) {
        guard enabled != settings.quickActionsEnabled else { return }
        guard enabled else {
            settings.quickActionsEnabled = false
            return
        }
        NSApp.activate(ignoringOtherApps: true)
        Task {
            guard
                await core.confirm(
                    title: String(localized: "Enable AI Quick Actions?"),
                    message: String(
                        localized: """
                            Allow Tinycast to read and replace selected text under “\(Permissions.appControlName)”. \
                            Tinycast reads your selection only when you run a Quick Action.
                            """),
                    symbol: "wand.and.sparkles", confirmTitle: String(localized: "Continue"),
                    tone: .neutral,
                    confirmRole: .standard)
            else { return }
            settings.quickActionsEnabled = true
            // The one prompt for this feature, raised from the gesture that asked for it.
            Permissions.ensureAccessibility()
        }
    }

    func applyCustomQuickActionsPresence() {
        appIndex.setCustomQuickActions(
            settings.quickActionsEnabled ? customActions.actions : [])
    }

    // MARK: - The reader's own actions

    /// The route is stored only once the record is on disk, so a refused save leaves neither behind.
    func addCustomQuickAction(
        _ draft: CustomQuickAction, model: AIModelSelection?
    ) throws(CustomQuickActionError) {
        let action = try customActions.add(draft)
        store.setModelOverride(model, for: .custom(action))
    }

    func updateCustomQuickAction(
        _ draft: CustomQuickAction, model: AIModelSelection?
    ) throws(CustomQuickActionError) {
        try customActions.update(draft)
        store.setModelOverride(model, for: .custom(draft))
    }

    func setPreviewsResult(_ previews: Bool, id: UUID) {
        do {
            try customActions.setPreviewsResult(previews, id: id)
        } catch {
            report(error)
        }
    }

    func deleteCustomQuickAction(id: UUID) async {
        guard let action = customActions.action(id: id) else { return }
        guard
            await core.confirm(
                title: String(localized: "Delete “\(action.name)”?"),
                message: String(localized: "Its instructions, shortcut and learned ranking go with it."),
                symbol: action.symbol, confirmTitle: String(localized: "Delete"))
        else { return }
        if let mainApp = core.mainApp {
            mainApp.send(.deleteCustomQuickAction(id))
        } else {
            removeCustomQuickAction(id: id)
        }
    }

    func removeCustomQuickAction(id: UUID) {
        // Unwound only once the row is gone, so a kept record never loses its shortcut.
        do {
            guard let removed = try customActions.remove(id: id) else { return }
            removeCustomQuickActionReferences(removed)
        } catch {
            report(error)
        }
    }

    private func report(_ error: CustomQuickActionError) {
        Task {
            await core.showNotice(
                title: String(localized: "Couldn’t Save the Change"), message: error.localizedDescription,
                symbol: CustomQuickAction.sfSymbol, tone: .danger)
        }
    }

    private func removeCustomQuickActionReferences(_ action: CustomQuickAction) {
        let hotKeyAction = HotKeyAction.quickAction(id: action.id)
        if hotKeys.recordingAction == hotKeyAction { hotKeys.recordingAction = nil }
        hotKeys.setBinding(nil, for: hotKeyAction)
        store.setModelOverride(nil, for: .custom(action))
        favorites.remove(keys: [action.entryID])
        visibility.removeItemKeys([action.entryID])
        aliases.removeKeys([action.entryID])
        ranking.reset(itemKey: action.entryID)
    }

    func run(id: UUID) {
        guard let action = customActions.action(id: id) else { return }
        run(.custom(action))
    }

    func run(_ action: QuickAction) {
        guard settings.quickActionsEnabled, running == nil else { return }
        discardChat()
        let source = paletteCoordinator.pasteTarget
        let target: Target
        if let editor = source?.ownEditor as? NoteTextView {
            target = .note(
                NoteSelection(
                    editor: editor, document: core.notesCoordinator.editorInput,
                    range: editor.selectedRange(), text: editor.injectableSelection))
        } else {
            target = .external(source?.externalApp)
        }
        if paletteCoordinator.isVisible {
            paletteCoordinator.hidePalette(restoreFocus: source?.ownEditor is NoteTextView)
        }
        start { [weak self] in await self?.begin(action, target: target) }
    }

    func cancel() {
        discardChat()
        generation += 1
        running?.cancel()
        running = nil
        hideProgress(ownedBy: progressOwner)
        panels.dismiss()
    }

    /// The generation stops a superseded task from clearing the newer handle as it finishes.
    private func start(_ work: @escaping @MainActor () async -> Void) {
        generation += 1
        let mine = generation
        running?.cancel()
        running = Task { [weak self] in
            await work()
            guard let self, mine == self.generation else { return }
            self.running = nil
        }
    }

    private func begin(_ action: QuickAction, target: Target) async {
        let selection: String
        do {
            switch target {
            case .external(let app, _):
                selection = try await QuickActionRunner.selection(in: app, using: injector)
            case .note(let note):
                selection = try QuickActionRunner.accepted(note.text)
            }
        } catch let failure as QuickActionFailure {
            guard !Task.isCancelled else { return }
            reportRefusal(failure)
            return
        } catch {
            core.showMessage(error.localizedDescription, tone: .danger)
            return
        }
        guard !Task.isCancelled, settings.quickActionsEnabled else { return }
        let previews = store.settings.previewsResult(action)
        if previews, !action.usesTranslationFramework {
            beginChat(action, original: selection, target: target)
            return
        }
        let state = QuickActionPanelState(
            action: action, original: selection, targetLanguage: targetLanguage)
        if previews { present(state, target: target) }
        await perform(state, target: target, previewing: previews)
    }

    private func beginChat(_ action: QuickAction, original: String, target: Target) {
        let session = QuickActionChatSession(
            action: action, original: original,
            instructions: QuickActionPrompt.instructions(
                for: action, override: store.settings.instructionOverride(for: action)),
            model: store.model(for: action) ?? core.aiSettings.defaultModel,
            chat: core.aiChats.makeEphemeralState()
        ) { [unowned core] model, id in
            try await core.quickActionProvider(for: action, in: id, model: model)
        }
        session.chat.onReplyFinished = { [weak self] chat in
            guard let self, chatSession?.chat === chat else { return }
            core.planUsageCoordinator.replyFinished(on: chat.session.model)
            if !paletteCoordinator.isVisible {
                core.showMessage(String(localized: "Quick AI response ready"))
            }
        }
        switch target {
        case .external(let app, _):
            preview = (session, .external(app, anchor: app.flatMap { injector.selectionAnchor(in: $0) }))
        case .note:
            preview = (session, target)
        }
        paletteCoordinator.showPalette(mode: .ai, seeding: "")
        session.start(.initial)
    }

    func continueChatInWindow() {
        guard canContinueInChat, let session = chatSession,
            core.aiChats.continueInWindow(session.chat, draft: core.palette.query)
        else { return }
        endPreview(session)
        core.palette.query = ""
        paletteCoordinator.hidePalette(restoreFocus: false)
        core.aiChatCoordinator.showWindow()
    }

    func showSettings() {
        paletteCoordinator.hidePalette(restoreFocus: false)
        core.settingsCoordinator.showSettings(tab: .quickActions)
    }

    func pasteChatResult() {
        guard let (session, target) = preview, !session.isWorking,
            let text = session.chat.lastCompletedResult
        else { return }
        deliver(text, to: target, action: session.action, session: session)
    }

    func discardChat() {
        guard let session = chatSession else { return }
        session.stop()
        endPreview(session)
    }

    private func endPreview(_ session: QuickActionChatSession) {
        preview = nil
        core.mcpCoordinator.endSession(session.toolSessionID)
    }

    /// A missing permission cannot be fixed from a pill that fades, so it earns a dialog instead.
    private func reportRefusal(_ failure: QuickActionFailure) {
        guard failure.opensAccessibilitySettings else {
            core.showMessage(failure.localizedDescription, tone: .danger)
            return
        }
        NSApp.activate(ignoringOtherApps: true)
        Task {
            guard
                await core.reportFailure(
                    title: String(localized: "AI Quick Actions can't read your selection"),
                    message: failure.localizedDescription,
                    symbol: "wand.and.sparkles", recovery: String(localized: "Open System Settings"))
            else { return }
            Permissions.openAccessibilitySettings()
        }
    }

    private func perform(
        _ state: QuickActionPanelState, target: Target, previewing: Bool
    ) async {
        do {
            let text = try await produce(state, previewing: previewing)
            guard !Task.isCancelled else { return }
            state.finish(text)
            if previewing { return }
            deliver(text, to: target, action: state.action)
        } catch let error where error is CancellationError || Task.isCancelled {
            return
        } catch TextTranslator.Failure.notInstalled(let language) {
            // A HUD cannot say where the download lives, so this has to become a panel.
            if !previewing { present(state, target: target) }
            state.requireLanguageDownload(language)
        } catch {
            report(error, state: state, previewing: previewing)
        }
    }

    /// Without a panel there is nothing on screen saying the model is working, so the pill says it.
    private func produce(
        _ state: QuickActionPanelState, previewing: Bool
    ) async throws -> String {
        guard !previewing else { return try await generate(state, streaming: true) }
        let mine = generation
        progressOwner = mine
        core.showProgress(state.action.progressTitle, onCancel: { [weak self] in self?.cancel() })
        defer { hideProgress(ownedBy: mine) }
        return try await generate(state, streaming: false)
    }

    private func hideProgress(ownedBy owner: Int?) {
        guard let owner, progressOwner == owner else { return }
        progressOwner = nil
        core.hideProgress()
    }

    private func generate(
        _ state: QuickActionPanelState, streaming: Bool
    ) async throws -> String {
        if state.action.usesTranslationFramework {
            return try await TextTranslator.translate(state.original, to: state.targetLanguage)
        }
        let session = UUID()
        defer { core.mcpCoordinator.endSession(session) }
        let provider = try await core.quickActionProvider(for: state.action, in: session)
        return try await QuickActionRunner.run(
            state.action, selection: state.original, using: provider,
            instructionOverride: store.settings.instructionOverride(for: state.action),
            onOutput: { text in
                guard streaming else { return }
                state.updateOutput(text)
            })
    }

    /// A replacement that never lands would otherwise lose the reply, so the clipboard keeps it.
    private func deliver(
        _ text: String, to target: Target, action: QuickAction, session: QuickActionChatSession? = nil
    ) {
        let onDelivered: @MainActor @Sendable () -> Void = { [weak self] in
            guard let self else { return }
            if let session, chatSession === session, !session.isWorking,
                session.chat.lastCompletedResult == text
            {
                discardChat()
                if paletteCoordinator.isShowing(.ai) { paletteCoordinator.hidePalette(restoreFocus: false) }
            }
            core.showMessage(String(localized: "\(action.title) applied"))
        }
        let onFailed: @MainActor @Sendable () -> Void = { [weak self] in
            Paster.copyPlainText(text)
            self?.core.showMessage(
                String(localized: "\(action.title) couldn't replace the selection — copied instead"),
                tone: .danger)
        }
        switch target {
        case .external(let app, let anchor):
            injector.replaceSelection(
                with: text, in: app,
                isValid: { [weak self] in
                    guard let session else { return true }
                    guard let self, chatSession === session, paletteCoordinator.isShowing(.ai),
                        !session.isWorking, session.chat.lastCompletedResult == text,
                        let app, app.isActive, let anchor, injector.selectionAnchor(in: app) == anchor
                    else { return false }
                    return AccessibilityText.selection(in: app) == session.original
                },
                onDelivered: onDelivered, onFailed: onFailed)
        case .note(let note):
            guard core.notesCoordinator.editorInput == note.document,
                note.editor.window?.isVisible == true,
                note.editor.replaceUnchangedSelection(
                    with: text, source: note.document.source, range: note.range)
            else { onFailed(); return }
            onDelivered()
        }
    }

    /// A failure the reader cannot see is a hotkey that silently did nothing.
    private func report(_ error: Error, state: QuickActionPanelState, previewing: Bool) {
        guard previewing else {
            core.showMessage(error.localizedDescription, tone: .danger)
            return
        }
        state.fail(error.localizedDescription)
    }

    private func present(_ state: QuickActionPanelState, target: Target) {
        panels.present(
            state,
            metrics: settings.interfaceSize.metrics,
            languages: offeredLanguages,
            onRetranslate: { [weak self] language in
                state.targetLanguage = language
                self?.rerun(state, target: target)
            },
            onReplace: { [weak self] text in
                self?.deliver(text, to: target, action: state.action)
            })
    }

    private func rerun(_ state: QuickActionPanelState, target: Target) {
        state.restart()
        start { [weak self] in await self?.perform(state, target: target, previewing: true) }
    }

    private var targetLanguage: Locale.Language {
        let stored = store.settings.targetLanguage
        guard !stored.isEmpty else { return Locale.current.language }
        return Locale.Language(identifier: stored)
    }

    /// Observed, not ignored: it arrives after the pane has painted, and the picker has to notice.
    private(set) var offeredLanguages: [Locale.Language] = []
    @ObservationIgnored private var languageLoad: Task<Void, Never>?

    func loadLanguages() {
        guard offeredLanguages.isEmpty, languageLoad == nil else { return }
        languageLoad = Task { [weak self] in
            let languages = await TextTranslator.supportedLanguages()
            self?.offeredLanguages = languages
        }
    }
}
