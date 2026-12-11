import SwiftUI
import Translation

/// Google-style "translate in place": draws an opaque plate over each block of text in the selection
/// with its translation inside, plus a source → target language bar (Spec §9, docs/TRANSLATE_LLM.md).
///
/// Up to three engines, each painting over the one before as its results arrive (best first: AI,
/// Google, Apple), and a block never goes back to its original text once it shows a translation:
///
/// - Apple's Translation framework, on-device and near-instant. It runs one session per source
///   language, because each block carries its own detected language (a selection with English and
///   Japanese translates both). It is the engine when `TranslationEngine` is `.apple`, and an optional
///   quick preview otherwise (`AppleQuickPreview`, downloaded languages only).
/// - Google Cloud Translation, when it is the chosen engine (`GoogleTranslate`).
/// - The user's text model: the whole selection, swapped in block by block as its lines arrive. It is
///   the engine when `TranslationEngine` is `.model`, and the optional "Better translation" pass
///   otherwise; any block it misses keeps the text it had.
///
/// Closing is routed through `CaptureCoordinator.shared` (not a stored closure) so this view stays
/// `Sendable` — required because the `.translationTask` work runs in a `@Sendable` closure.
struct InlineTranslationView: View {
    let lines: [OCRLine]
    /// Selection rectangle in this view's point coordinates (top-left origin).
    let selectionRect: CGRect
    /// The captured crop, sampled for plate colours.
    let image: CGImage?

    /// Where the model pass stands, for the language bar.
    private enum ModelPass: Equatable {
        case idle
        case running
        case improved(model: String)
        /// The model pass failed or returned nothing usable. Pass 1 stays; the bar says so quietly.
        case failed(reason: String)
    }

    /// Where the Google pass stands.
    private enum GooglePass: Equatable {
        case idle
        case running
        case done
        case failed(reason: String)
    }

    /// What Apple's on-device translation is for in this overlay.
    private enum AppleRole {
        /// The chosen engine: every block Apple can translate, downloads offered by macOS.
        case primary
        /// A quick first paint before the chosen engine answers: downloaded languages only.
        case preview
        /// Not used at all.
        case none
    }

    private struct PlateStyle {
        var fill: Color
        var text: Color
        static let dark = PlateStyle(fill: Color(white: 0.11), text: .white)
    }

    @State private var blocks: [TextBlock] = []
    /// nil until detection has run: the only time the source chip may read "Detecting…".
    @State private var detected: [Locale.Language]?
    @State private var pass1: [UUID: String] = [:]
    @State private var llm: [UUID: String] = [:]
    @State private var google: [UUID: String] = [:]
    /// The last translation each block showed: the floor it never drops below, so a block can't flash
    /// back to its original text between one engine's result and the next one's. Seeded from (and
    /// mirrored to) `CaptureCoordinator.overlayShown`, which outlives this view if SwiftUI rebuilds it.
    @State private var shown: [UUID: String] = [:]
    @State private var googlePass: GooglePass = .idle
    @State private var googleTask: Task<Void, Never>?
    @State private var googleCache: [String: [UUID: String]] = [:]
    @State private var googleDuration: TimeInterval?
    /// The engine settings, read once per overlay so a change in Settings can't mix engines mid-way.
    @State private var engine = TranslationEngine.current
    @State private var applePreview = AppleQuickPreview.isOn
    /// Source languages still waiting for a pass-1 session, and the one running now.
    @State private var pass1Queue: [Locale.Language] = []
    @State private var pass1Source: Locale.Language?
    @State private var pass1Done = false
    @State private var pass1Started = Date()
    @State private var pass1Duration: TimeInterval?
    /// Why "Translate with" couldn't switch the model: shown on the card, in place of "needs a model".
    @State private var switchFailure: String?
    /// Bumped on every restart, so a session cancelled by a language change can't advance the new queue.
    @State private var generation = 0
    @State private var modelPass: ModelPass = .idle
    @State private var modelTask: Task<Void, Never>?
    /// Model results by (block ids, target, source override), so toggling views never re-runs it.
    @State private var modelCache: [String: (model: String, texts: [UUID: String])] = [:]
    @State private var plateStyles: [UUID: PlateStyle] = [:]
    /// Base codes Apple's Translation framework supports; nil until loaded (then assume it can).
    @State private var appleLanguages: Set<String>?
    @State private var config: TranslationSession.Configuration?
    @State private var sourceOverride: Locale.Language?
    @State private var showOriginal = false
    @State private var peeking = false
    @State private var readingMode = false
    @State private var sideBySide = false
    @State private var copied = false
    @AppStorage("ui.resultTextScale") private var textScale = 1.0
    @Environment(\.openWindow) private var openWindow
    @State private var target: Locale.Language =
        Locale.Language(identifier: Locale.current.language.languageCode?.identifier ?? "en")

    private let languageChoices: [Locale.Language] = [
        "en", "fil", "zh-Hant", "zh-Hans", "ja", "ko", "es", "fr", "de", "it", "pt", "ru", "ar", "hi", "th",
    ].map(Locale.Language.init(identifier:))

    var body: some View {
        GeometryReader { geo in
        ZStack(alignment: .topLeading) {
            if readingMode {
                readingPanel(in: geo.size)
            } else {
                // Hold anywhere in the selection to peek at the original.
                Color.clear
                    .contentShape(Rectangle())
                    .frame(width: selectionRect.width, height: selectionRect.height)
                    .position(x: selectionRect.midX, y: selectionRect.midY)
                    .gesture(DragGesture(minimumDistance: 0)
                        .onChanged { _ in peeking = true }
                        .onEnded { _ in peeking = false })
                if !showOriginal && !peeking {
                    plates
                }
            }

            languageBar.position(barPoint(in: geo.size))
        }
        .frame(width: geo.size.width, height: geo.size.height)
        .task { await start() }
        .onDisappear {
            modelTask?.cancel()
            googleTask?.cancel()
        }
        .onChange(of: target) { _, _ in restart() }
        .onChange(of: sourceOverride) { _, _ in restart() }
        // The pre-translation's last group can land after this view took over: show it at once.
        .onChange(of: CaptureCoordinator.shared.pretranslated) { _, cached in adoptPretranslated(cached) }
        .translationTask(config) { @Sendable session in
            let work = await MainActor.run { pass1Work() }
            guard let work else { return }
            do {
                try await BlockTranslationPass.run(work.blocks, session: session) { ids, text in
                    await MainActor.run {
                        guard generation == work.generation else { return }
                        for id in ids {
                            pass1[id] = text
                            record(id, text)
                        }
                    }
                }
            } catch {
                Log.app.error("Translate batch failed: \(error.localizedDescription, privacy: .public)")
            }
            await MainActor.run {
                guard generation == work.generation, !Task.isCancelled else { return }
                advancePass1()
            }
        }
        }
    }

    // MARK: - Overlay

    private var plates: some View {
        let layout = PlateLayout.layout(plateInputs, bounds: selectionRect, measure: PlateLayout.appKitMeasure)
        return ForEach(layout, id: \.id) { plate in
            let style = plateStyles[plate.id] ?? .dark
            if let text = plate.text {
                Text(text)
                    .font(.system(size: plate.fontSize, weight: .medium))
                    .minimumScaleFactor(0.8)
                    .foregroundStyle(style.text)
                    .padding(.horizontal, PlateLayout.padding.width)
                    .padding(.vertical, PlateLayout.padding.height)
                    .frame(width: plate.rect.width, height: plate.rect.height, alignment: .topLeading)
                    .background(RoundedRectangle(cornerRadius: 4).fill(style.fill))
                    .overlay {
                        // A sweep across every block the model hasn't reached yet, so the overlay
                        // itself shows the AI pass is working; it stops as each block swaps in.
                        if modelPass == .running, llm[plate.id] == nil {
                            Shimmer(tint: style.text.opacity(0.18))
                                .clipShape(RoundedRectangle(cornerRadius: 4))
                                .transition(.opacity)
                        }
                    }
                    .contentTransition(.opacity)
                    .animation(.easeInOut(duration: 0.25), value: text)
                    .position(x: plate.rect.midX, y: plate.rect.midY)
                    .allowsHitTesting(false)
            } else {
                // Skeleton until pass 1 reaches this block.
                RoundedRectangle(cornerRadius: 4)
                    .fill(style.fill.opacity(0.9))
                    .overlay(Shimmer().clipShape(RoundedRectangle(cornerRadius: 4)))
                    .frame(width: plate.rect.width, height: plate.rect.height)
                    .position(x: plate.rect.midX, y: plate.rect.midY)
                    .allowsHitTesting(false)
            }
        }
    }

    private var plateInputs: [PlateLayout.Input] {
        blocks.map { block in
            let content: PlateLayout.Content
            if !needsTranslation(block) {
                content = .untranslated
            } else if let text = displayText(block) {
                content = .text(text)
            } else {
                // A skeleton while an engine may still fill it; once none will (each one failed or
                // skipped it), the original rather than a skeleton that never resolves.
                content = stillComing(block) ? .pending : .untranslated
            }
            return PlateLayout.Input(id: block.id, frame: viewRect(for: block.frame),
                                     lineCount: block.lineIDs.count, content: content)
        }
    }

    // MARK: - Reading view

    /// Clean, scrollable reading view: one paragraph per block, optionally beside its original.
    /// Anchored to the language bar (below it, flipping above when there's no room), aligned
    /// horizontally with it, so it matches the Summarize / Ask AI result-pane pattern.
    private func readingPanel(in size: CGSize) -> some View {
        let panelWidth = min(sideBySide ? 760 : 540, size.width - 48)
        let panelHeight = min(size.height * 0.5, 420)
        let bar = barPoint(in: size)
        let barHalf: CGFloat = 26
        let gap: CGFloat = 12

        let belowCenter = bar.y + barHalf + gap + panelHeight / 2
        let aboveCenter = bar.y - barHalf - gap - panelHeight / 2
        let centerY: CGFloat
        if belowCenter + panelHeight / 2 + 12 <= size.height {
            centerY = belowCenter
        } else if aboveCenter - panelHeight / 2 >= 12 {
            centerY = aboveCenter
        } else {
            centerY = size.height / 2
        }
        let minX = panelWidth / 2 + 12
        let maxX = size.width - panelWidth / 2 - 12
        let centerX = maxX < minX ? size.width / 2 : min(max(bar.x, minX), maxX)
        let fontSize = resultTextBaseSize * textScale

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Picker("", selection: $sideBySide) {
                    Text("Translation").tag(false)
                    Text("Side by side").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                Spacer()
                TextScaleControls(scale: $textScale)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: fontSize) {
                    ForEach(blocks) { block in
                        if sideBySide {
                            HStack(alignment: .top, spacing: 16) {
                                VStack(alignment: .leading, spacing: fontSize * 0.25) {
                                    Text(block.text)
                                        .foregroundStyle(.secondary)
                                    pronunciation(of: block.text, language: block.language, size: fontSize)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                VStack(alignment: .leading, spacing: fontSize * 0.25) {
                                    readingParagraph(block)
                                    if needsTranslation(block), let text = displayText(block) {
                                        pronunciation(of: text, language: target, size: fontSize)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        } else {
                            readingParagraph(block)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .font(.system(size: fontSize))
                .textSelection(.enabled)
            }
            Divider()
            HStack {
                Text(summaryLine)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Button {
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setString(readingText, forType: .string)
                    copied = true
                    Task { try? await Task.sleep(for: .seconds(1.5)); copied = false }
                } label: {
                    Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(.caption)
                }
                .buttonStyle(IconButtonStyle())
                .disabled(readingText.isEmpty)
                .help("Copy the whole translation")
            }
        }
        .padding(16)
        .frame(width: panelWidth, height: panelHeight)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(.white.opacity(0.12)))
        .shadow(color: .black.opacity(0.4), radius: 20, y: 8)
        .position(x: centerX, y: centerY)
    }

    /// A block in the target language: its translation, its own text when it needed none, or the
    /// original dimmed while pass 1 is still on its way.
    @ViewBuilder
    private func readingParagraph(_ block: TextBlock) -> some View {
        if let text = readingText(for: block) {
            Text(text)
                .foregroundStyle(.primary)
                .contentTransition(.opacity)
                .animation(.easeInOut(duration: 0.25), value: text)
        } else {
            Text(block.text).foregroundStyle(.tertiary)
        }
    }

    /// How a non-Latin text is pronounced (pinyin, romaji, …), small and dimmed under it in the
    /// side-by-side view. Nothing for text already in Latin letters.
    @ViewBuilder
    private func pronunciation(of text: String, language: Locale.Language?, size: CGFloat) -> some View {
        if let latin = Romanization.latin(text, language: language) {
            Text(latin)
                .font(.system(size: size * 0.8))
                .italic()
                .foregroundStyle(.tertiary)
        }
    }

    private func readingText(for block: TextBlock) -> String? {
        needsTranslation(block) ? displayText(block) : block.text
    }

    private var readingText: String {
        TranslationPlan.readingText(blocks) { readingText(for: $0) }
    }

    /// "English, Chinese → Chinese (Taiwan)": what was found and what it became.
    private var summaryLine: String {
        let from = sourceOverride.map { [displayName($0)] } ?? (detected ?? []).map(displayName)
        return "\(from.isEmpty ? "Unknown source" : from.joined(separator: ", ")) → \(displayName(target))"
    }

    // MARK: - Language bar

    /// Center point for the language bar: just below the selection, flipped above if there's no
    /// room, and clamped horizontally so the bar stays on screen.
    private func barPoint(in size: CGSize) -> CGPoint {
        let gap: CGFloat = 16, halfHeight: CGFloat = 24, halfWidth: CGFloat = 300, margin: CGFloat = 16
        let belowY = selectionRect.maxY + gap + halfHeight
        let aboveY = selectionRect.minY - gap - halfHeight
        let y = (belowY + halfHeight + margin <= size.height) ? belowY : max(margin + halfHeight, aboveY)
        let minX = margin + halfWidth, maxX = size.width - margin - halfWidth
        let x = maxX < minX ? size.width / 2 : min(max(selectionRect.midX, minX), maxX)
        let drag = CaptureCoordinator.shared.panelDragOffset
        return CGPoint(x: x + drag.width, y: y + drag.height)
    }

    private var languageBar: some View {
        HStack(spacing: 10) {
            DragHandle(coordinator: CaptureCoordinator.shared)

            languageMenu(
                title: TranslationPlan.sourceLabel(detected: detected, override: sourceOverride,
                                                   name: displayName),
                selection: { sourceOverride = $0 },
                includeAuto: true
            )

            Button {
                // Swap source/target.
                if let current = swapSource {
                    sourceOverride = target
                    target = current
                }
            } label: {
                Image(systemName: "arrow.left.arrow.right")
            }
            .buttonStyle(IconButtonStyle())
            .disabled(swapSource == nil)
            .help("Swap languages")

            languageMenu(
                title: displayName(target),
                selection: { if let l = $0 { target = l } },
                includeAuto: false
            )

            Divider().frame(height: 18)
            engineStatus

            Divider().frame(height: 18)

            Button { readingMode.toggle() } label: {
                Image(systemName: readingMode ? "rectangle.on.rectangle" : "list.bullet.rectangle")
            }
            .buttonStyle(IconButtonStyle())
            .help(readingMode ? "Overlay view" : "Reading view")

            if !readingMode {
                Button { showOriginal.toggle() } label: {
                    Image(systemName: showOriginal ? "eye.slash" : "eye")
                }
                .buttonStyle(IconButtonStyle())
                .help(showOriginal ? "Show translation" : "Show original (or press and hold the selection)")
            }

            Button { CaptureCoordinator.shared.exitTranslate() } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(IconButtonStyle())
            .help("Done")
        }
        .font(.callout)
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(0.12)))
        .shadow(color: .black.opacity(0.35), radius: 14, y: 5)
    }

    /// Which engine answered: the chosen engine's progress, then its name ("On-device", "Google"),
    /// then "Improved · <model>" (or "Translated" when the model is the engine).
    @ViewBuilder
    private var engineStatus: some View {
        let translatable = blocks.filter(needsTranslation)
        if detected != nil, translatable.isEmpty {
            Text("Already in \(displayName(target))")
                .font(.caption).foregroundStyle(.primary)
        } else if let progress = primaryProgress(translatable) {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text(progress)
                    .font(.caption).monospacedDigit().foregroundStyle(.primary)
            }
        } else {
            switch modelPass {
            case .running:
                let done = translatable.filter { llm[$0.id] != nil }.count
                let verb = engine == .model ? "Translating" : "Improving"
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(done == 0 ? "\(verb)…" : "\(verb) \(done)/\(translatable.count)")
                        .font(.caption).monospacedDigit().foregroundStyle(.primary)
                }
                .help("\(engine == .model ? "Translating" : "Retranslating") with \(IntelligenceCoordinator.shared.textEngineLabel)")
            case .improved(let model):
                // The model name can be long ("OpenRouter · nvidia/…:free"), so it lives in the tooltip.
                Label(engine == .model ? "Translated" : "Improved", systemImage: "checkmark.circle")
                    .font(.caption).foregroundStyle(.primary)
                    .help(engine == .model
                          ? "Translated by \(model)."
                          : "Improved by \(model). Blocks it missed keep the \(engine.shortLabel) translation.")
            case .idle, .failed:
                HStack(spacing: 4) {
                    primaryChip(translatable)
                    if !modelOnlyIDs.isEmpty, !modelAvailable {
                        // Only the model can translate these and it can't run: say so, and offer the
                        // way out right here.
                        modelNeededMenu
                    } else if case .failed(let reason) = modelPass, modelAvailable {
                        Button { startModelPass() } label: {
                            Image(systemName: "arrow.clockwise").foregroundStyle(.orange)
                        }
                        .buttonStyle(IconButtonStyle())
                        .help(engine == .model
                              ? "Translation failed: \(reason)\nClick to try again."
                              : "AI pass failed: \(reason)\nShowing the \(engine.shortLabel) translation. Click to try again.")
                    } else if aiMode == .ask, engine != .model, modelAvailable {
                        Button { startModelPass() } label: {
                            Image(systemName: "arrow.triangle.2.circlepath")
                        }
                        .buttonStyle(IconButtonStyle())
                        .help("Improve with AI: retranslate the whole selection with \(IntelligenceCoordinator.shared.textEngineLabel), using the surrounding text as context.")
                    }
                }
            }
        }
    }

    /// The chosen engine's progress while it works ("3/7"), nil once it's done. The model engine
    /// shows its progress through `modelPass` instead.
    private func primaryProgress(_ translatable: [TextBlock]) -> String? {
        switch engine {
        case .apple:
            guard !pass1Done else { return nil }
            let eligible = translatable.filter(appleEligible)
            return "\(eligible.filter { pass1[$0.id] != nil }.count)/\(eligible.count)"
        case .google:
            guard googlePass == .running else { return nil }
            return "Google \(translatable.filter { google[$0.id] != nil }.count)/\(translatable.count)"
        case .model:
            return nil
        }
    }

    /// The finished engine's name, or what stopped it.
    @ViewBuilder
    private func primaryChip(_ translatable: [TextBlock]) -> some View {
        switch engine {
        case .apple:
            let onDevice = translatable.filter(appleEligible)
            if !onDevice.isEmpty {
                Label("On-device · \(onDevice.count) \(onDevice.count == 1 ? "block" : "blocks")",
                      systemImage: "cpu")
                    .font(.caption).monospacedDigit().foregroundStyle(.primary)
                    .help(pass1Duration.map { String(format: "Apple Translation, %.2fs", $0) } ?? "Apple Translation")
            }
        case .google:
            if case .failed(let reason) = googlePass {
                Button { startGooglePass() } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        Text("Google").fontWeight(.medium)
                    }
                    .font(.caption)
                }
                .buttonStyle(IconButtonStyle())
                .help("\(reason)\nClick to try again.")
            } else {
                let count = translatable.filter { google[$0.id] != nil }.count
                Label("Google · \(count) \(count == 1 ? "block" : "blocks")", systemImage: "globe")
                    .font(.caption).monospacedDigit().foregroundStyle(.primary)
                    .help(googleDuration.map { String(format: "Google Translate, %.2fs", $0) } ?? "Google Translate")
            }
        case .model:
            EmptyView()
        }
    }

    /// "Filipino needs a model ▾": why the text is untouched, the configured cloud models to switch
    /// to (the same choice the chat header offers), and Settings.
    private var modelNeededMenu: some View {
        let intelligence = IntelligenceCoordinator.shared
        let canSwitch = aiMode != .off && !PrivacyMode.localOnly
        return Menu {
            Text(switchFailure ?? modelUnavailableReason ?? "")
            if canSwitch {
                let groups = intelligence.registryGroups()
                if !groups.isEmpty {
                    Divider()
                    ForEach(groups) { group in
                        Menu("Translate with \(group.name)") {
                            ForEach(group.models) { model in
                                Button(model.name) {
                                    if intelligence.selectRegistryModel(keyID: group.keyID, model: model.name) {
                                        switchFailure = nil
                                        startModelPass()
                                    } else {
                                        switchFailure = ChatController.switchFailedNotice
                                    }
                                }
                            }
                        }
                    }
                }
            }
            Divider()
            Button("Open Settings…") {
                CaptureCoordinator.shared.cancel()
                SettingsWindow.open(with: openWindow)
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text(switchFailure ?? (aiMode == .off ? "\(appleMissing) needs AI" : "\(appleMissing) needs a model"))
                    .fontWeight(.medium)
                Image(systemName: "chevron.up.chevron.down").font(.caption2)
            }
            .font(.caption)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help(switchFailure ?? (engine == .model
              ? (modelUnavailableReason ?? "")
              : "Apple Translation doesn't cover \(appleMissing). \(modelUnavailableReason ?? "")"))
    }

    private var swapSource: Locale.Language? {
        sourceOverride ?? (detected ?? []).first { TranslationPlan.base($0) != TranslationPlan.base(target) }
    }

    private func languageMenu(title: String,
                              selection: @escaping (Locale.Language?) -> Void,
                              includeAuto: Bool) -> some View {
        Menu {
            if includeAuto {
                Button("Auto-detect") { selection(nil) }
                Divider()
            }
            ForEach(languageChoices, id: \.self) { lang in
                Button(displayName(lang)) { selection(lang) }
            }
        } label: {
            HStack(spacing: 4) {
                Text(title).fontWeight(.medium)
                Image(systemName: "chevron.up.chevron.down").font(.caption2)
            }
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    // MARK: - Pass 1

    private func needsTranslation(_ block: TextBlock) -> Bool {
        TranslationPlan.needsTranslation(block, target: target, override: sourceOverride)
    }

    /// The best translation a block has: the AI pass's, Google's, Apple's, and last the one it
    /// already showed (`shown`), so it never drops back to nothing.
    private func displayText(_ block: TextBlock) -> String? {
        TranslationDisplay.text(original: block.text,
                                layers: [llm[block.id], google[block.id], pass1[block.id], shown[block.id]])
    }

    /// Remember what a block showed, here and on the coordinator. A result that only repeats the
    /// original text never overwrites a real translation.
    private func record(_ id: UUID, _ text: String) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if shown[id] != nil, let block = blocks.first(where: { $0.id == id }),
           TranslationDisplay.normalized(text) == TranslationDisplay.normalized(block.text) { return }
        shown[id] = text
        let shared = CaptureCoordinator.shared
        if shared.overlayShownTarget != target {
            shared.overlayShown = [:]
            shared.overlayShownTarget = target
        }
        shared.overlayShown[id] = text
    }

    /// Whether an engine still working may fill this block.
    private func stillComing(_ block: TextBlock) -> Bool {
        if modelPass == .running { return true }
        if engine == .google, googlePass == .running { return true }
        if appleRole != .none, appleEligible(block), !pass1Done { return true }
        return false
    }

    private var appleRole: AppleRole {
        switch engine {
        case .apple: .primary
        case .google, .model: applePreview ? .preview : .none
        }
    }

    /// The AI pass's mode: always on when the model is the engine, else the "Better translation" setting.
    private var aiMode: LLMTranslation.Mode {
        engine == .model ? .always : LLMTranslation.Mode.current
    }

    private func start() async {
        appleLanguages = await Self.appleLanguageCodes()
        blocks = TextBlocks.group(lines)
        detected = TranslationPlan.detectedLanguages(blocks, name: displayName)
        samplePlateColors()
        // A rebuilt overlay starts from what the last one showed for this target.
        let shared = CaptureCoordinator.shared
        if shared.overlayShownTarget == target {
            let ids = Set(blocks.map(\.id))
            shown = shared.overlayShown.filter { ids.contains($0.key) }
        }
        // Reuse the background pre-translation (Apple only) for whatever blocks it covered.
        adoptPretranslated(shared.pretranslated)
        restart(keepingPass1: true)
    }

    /// Background pre-translations for blocks pass 1 hasn't filled, when they're for what's on screen.
    private func adoptPretranslated(_ cached: [UUID: String]) {
        guard appleRole != .none, sourceOverride == nil,
              CaptureCoordinator.shared.pretranslatedTarget == target else { return }
        for (id, text) in cached where pass1[id] == nil {
            pass1[id] = text
            record(id, text)
        }
    }

    /// (Re)run every engine for the current target and source: Apple per its role, Google when it's
    /// the engine, and the model pass per the setting.
    private func restart(keepingPass1: Bool = false) {
        generation += 1
        modelTask?.cancel()
        modelTask = nil
        googleTask?.cancel()
        googleTask = nil
        if !keepingPass1 {
            // A new target or source: what the blocks showed belongs to the old one.
            pass1 = [:]
            shown = [:]
            adoptPretranslated(CaptureCoordinator.shared.pretranslated)   // e.g. switched back to it
        }
        pass1Done = false
        pass1Duration = nil
        pass1Started = Date()
        startApplePass()

        if let cached = googleCache[modelCacheKey] {
            google = cached
            googlePass = .done
        } else {
            google = [:]
            googlePass = .idle
            googleDuration = nil
            if engine == .google { startGooglePass() }
        }

        if let cached = modelCache[modelCacheKey] {
            llm = cached.texts
            modelPass = .improved(model: cached.model)
        } else {
            llm = [:]
            modelPass = .idle
            // Blocks only the model can translate (Filipino with Apple, everything with the model as
            // the engine) start it without being asked: choosing that language or engine was the ask.
            if modelAvailable, aiMode == .always || !modelOnlyIDs.isEmpty {
                startModelPass()
            }
        }
    }

    /// Queue Apple's sessions, one per source language, for the blocks still without its translation.
    /// As a preview it only takes pairs already downloaded, checked first, so macOS never offers a
    /// download for a translation the user chose another engine for.
    private func startApplePass() {
        let sources = TranslationPlan.groups(blocks, target: target, override: sourceOverride,
                                             supported: appleSupports)
            .filter { $0.blocks.contains { pass1[$0.id] == nil } }
            .map(\.source)
        switch appleRole {
        case .none:
            pass1Queue = []
            advancePass1()
        case .primary:
            pass1Queue = sources
            advancePass1()
        case .preview:
            pass1Queue = []
            pass1Source = nil
            let gen = generation
            let goal = target
            Task {
                var installed: [Locale.Language] = []
                for source in sources {
                    if await LanguageAvailability().status(from: source, to: goal) == .installed {
                        installed.append(source)
                    }
                }
                guard gen == generation else { return }
                pass1Queue = installed
                advancePass1()
            }
        }
    }

    private func advancePass1() {
        guard !pass1Queue.isEmpty else {
            pass1Source = nil
            pass1Done = true
            pass1Duration = Date().timeIntervalSince(pass1Started)
            return
        }
        let source = pass1Queue.removeFirst()
        pass1Source = source
        let next = TranslationSession.Configuration(source: source, target: target)
        if config == next { config?.invalidate() } else { config = next }
    }

    /// The blocks the running pass-1 session should translate, tagged with the generation it's for.
    private func pass1Work() -> (blocks: [TextBlock], generation: Int)? {
        guard let source = pass1Source else { return nil }
        let work = blocks.filter {
            appleEligible($0) && pass1[$0.id] == nil
                && TranslationPlan.source(of: $0, override: sourceOverride)?.minimalIdentifier == source.minimalIdentifier
        }
        return (work, generation)
    }

    // MARK: - Pass 2 (model)

    private func appleSupports(_ language: Locale.Language) -> Bool {
        appleLanguages?.contains(TranslationPlan.base(language)) ?? true
    }

    /// A block Apple's Translation framework can translate (whether or not Apple is used).
    private func appleEligible(_ block: TextBlock) -> Bool {
        needsTranslation(block)
            && TranslationPlan.appleCanTranslate(block, target: target, override: sourceOverride,
                                                 supported: appleSupports)
    }

    /// A block only the model pass will translate: one Apple can't (with Apple as the engine), or
    /// every block (with the model as the engine). Google covers the rest of the world's languages.
    private func isModelOnly(_ block: TextBlock) -> Bool {
        guard needsTranslation(block) else { return false }
        switch engine {
        case .apple: return !appleEligible(block)
        case .google: return false
        case .model: return true
        }
    }

    private var modelOnlyIDs: [UUID] {
        blocks.filter(isModelOnly).map(\.id)
    }

    /// The languages in play that Apple can't translate ("Filipino"), for the bar.
    private var appleMissing: String {
        let sources = blocks.filter(isModelOnly).compactMap { TranslationPlan.source(of: $0, override: sourceOverride) }
        var names: [String] = []
        for lang in [target] + sources where !appleSupports(lang) {
            let name = displayName(lang)
            if !names.contains(name) { names.append(name) }
        }
        return names.isEmpty ? "This text" : names.joined(separator: ", ")
    }

    /// Apple's supported languages by base code, loaded once per launch.
    @MainActor private static var appleLanguageCache: Set<String>?
    private static func appleLanguageCodes() async -> Set<String> {
        if let cached = appleLanguageCache { return cached }
        let codes = await fetchAppleLanguages()
        appleLanguageCache = codes
        return codes
    }

    nonisolated private static func fetchAppleLanguages() async -> Set<String> {
        Set(await LanguageAvailability().supportedLanguages.map(TranslationPlan.base))
    }

    private var modelAvailable: Bool {
        modelUnavailableReason == nil && blocks.contains(where: needsTranslation)
    }

    /// Why the model pass can't run for this selection, or nil when it can.
    private var modelUnavailableReason: String? {
        let intelligence = IntelligenceCoordinator.shared
        if aiMode == .off {
            return "Turn on Better translation in Settings ▸ General ▸ Translation to translate it with your language model."
        }
        if !intelligence.textModelConfigured {
            return "Choose a language model in Settings ▸ Models to translate it."
        }
        // Apple's model writes languages it doesn't support anyway, badly: don't offer it.
        if intelligence.effectivePreferred == .onDevice, !OnDeviceProvider.supports(languages: modelLanguages) {
            return "Apple Intelligence doesn't support \(OnDeviceProvider.unsupportedNames(modelLanguages)). "
                + "Choose a cloud or Ollama model in Settings ▸ Models."
        }
        return nil
    }

    /// Base codes the model pass reads or writes: the target and every translated block's source.
    private var modelLanguages: Set<String> {
        var codes: Set<String> = [TranslationPlan.base(target)]
        for block in blocks where needsTranslation(block) {
            if let source = TranslationPlan.source(of: block, override: sourceOverride) {
                codes.insert(TranslationPlan.base(source))
            }
        }
        return codes
    }

    private var modelCacheKey: String {
        blocks.map(\.id.uuidString).joined(separator: ",")
            + "|\(target.minimalIdentifier)|\(sourceOverride?.minimalIdentifier ?? "auto")"
    }

    /// Runs through `IntelligenceCoordinator` (via `LLMTranslator.live`), so routing, the free-model
    /// fallback and local-only mode apply exactly as they do for Chat. A failure is logged and leaves
    /// pass 1 on screen: no error card.
    private func startModelPass() {
        guard modelTask == nil else { return }
        let key = modelCacheKey
        let gen = generation
        let input = blocks
        let targetName = Locale(identifier: "en").localizedString(forIdentifier: target.minimalIdentifier)
            ?? target.minimalIdentifier
        let limit = LLMTranslation.chunkLimit(contextTokens: IntelligenceCoordinator.shared.effectiveContextTokens)
        let languages = modelLanguages
        let targetCode = TranslationPlan.base(target)
        modelPass = .running
        modelTask = Task {
            var failure: String?
            do {
                try await LLMTranslator.live.translate(input, targetName: targetName, targetCode: targetCode,
                                                       chunkLimit: limit,
                                                       languages: languages) { id, text in
                    await MainActor.run {
                        guard generation == gen else { return }
                        withAnimation(.easeInOut(duration: 0.25)) {
                            llm[id] = text
                            record(id, text)
                        }
                    }
                }
            } catch {
                failure = error.localizedDescription
                if !(error is CancellationError) {
                    Log.intelligence.error("Translate model pass failed: \(error.localizedDescription, privacy: .public)")
                }
            }
            guard generation == gen, !Task.isCancelled else { return }
            modelTask = nil
            if llm.isEmpty {
                if failure == nil { Log.intelligence.notice("Translate model pass returned no usable blocks") }
                modelPass = .failed(reason: failure ?? "The model returned no usable translation.")
            } else {
                let model = IntelligenceCoordinator.shared.lastProviderName
                modelCache[key] = (model, llm)
                modelPass = .improved(model: model)
            }
        }
    }

    // MARK: - Google

    /// Every block that needs translating, sent to Google Cloud Translation. Google detects each text's
    /// language itself unless the user picked a source. A failure leaves whatever arrived (and Apple's
    /// preview, if any) on screen, and the bar says why.
    private func startGooglePass() {
        guard googleTask == nil else { return }
        let todo = blocks.filter(needsTranslation)
        guard !todo.isEmpty else {
            googlePass = .done
            return
        }
        if PrivacyMode.localOnly {
            googlePass = .failed(reason: GoogleTranslate.Failure.localOnly.localizedDescription)
            return
        }
        let apiKey = GoogleTranslate.apiKey
        guard !apiKey.isEmpty else {
            googlePass = .failed(reason: GoogleTranslate.Failure.noKey.localizedDescription)
            return
        }
        let gen = generation
        let key = modelCacheKey
        let targetCode = GoogleTranslate.code(for: target)
        let sourceCode = sourceOverride.map(GoogleTranslate.code(for:))
        let started = Date()
        googlePass = .running
        googleTask = Task {
            var failure: String?
            do {
                try await GoogleTranslator.live.translate(todo, target: targetCode, source: sourceCode,
                                                          apiKey: apiKey) { ids, text in
                    await MainActor.run {
                        guard generation == gen else { return }
                        withAnimation(.easeInOut(duration: 0.2)) {
                            for id in ids {
                                google[id] = text
                                record(id, text)
                            }
                        }
                    }
                }
            } catch {
                if !(error is CancellationError) {
                    failure = error.localizedDescription
                    Log.app.error("Google Translate failed: \(error.localizedDescription, privacy: .public)")
                }
            }
            guard generation == gen, !Task.isCancelled else { return }
            googleTask = nil
            googleDuration = Date().timeIntervalSince(started)
            if let failure {
                googlePass = .failed(reason: failure)
            } else {
                googleCache[key] = google
                googlePass = .done
            }
        }
    }

    // MARK: - Helpers

    private func samplePlateColors() {
        guard let image, let sampler = PlateBackgroundSampler(image: image) else { return }
        var styles: [UUID: PlateStyle] = [:]
        for block in blocks {
            guard let bg = sampler.background(around: block.frame) else { continue }
            styles[block.id] = PlateStyle(fill: Color(red: bg.r, green: bg.g, blue: bg.b),
                                          text: bg.luminance > 0.55 ? .black : .white)
        }
        plateStyles = styles
    }

    /// Map a Vision normalized box (origin bottom-left, within the crop) to view points.
    private func viewRect(for box: CGRect) -> CGRect {
        let x = selectionRect.minX + box.minX * selectionRect.width
        let y = selectionRect.minY + (1 - box.maxY) * selectionRect.height
        let w = box.width * selectionRect.width
        let h = box.height * selectionRect.height
        return CGRect(x: x, y: y, width: w, height: h)
    }

    private func displayName(_ lang: Locale.Language) -> String {
        let id = lang.minimalIdentifier
        return Locale.current.localizedString(forIdentifier: id)
            ?? lang.languageCode?.identifier
            ?? id
    }
}

/// A horizontal shimmer used for skeleton placeholders while a block is still translating.
private struct Shimmer: View {
    var tint: Color = .white.opacity(0.25)
    @State private var phase: CGFloat = -0.6

    var body: some View {
        GeometryReader { geo in
            LinearGradient(
                colors: [.clear, tint, .clear],
                startPoint: .leading, endPoint: .trailing
            )
            .frame(width: geo.size.width)
            .offset(x: phase * geo.size.width)
            .onAppear {
                withAnimation(.linear(duration: 1.1).repeatForever(autoreverses: false)) {
                    phase = 1.0
                }
            }
        }
    }
}
