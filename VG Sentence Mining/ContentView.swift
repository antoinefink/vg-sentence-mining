import AppKit
import MiningCore
import SwiftUI

struct ContentView: View {
    @ObservedObject var model: AppModel
    @Environment(\.openSettings) private var openSettings
    @State private var showingCaptureSetup = false
    @State private var followingLive = true

    var body: some View {
        HSplitView {
            transcriptPane
                .frame(minWidth: 460, idealWidth: 700, maxWidth: .infinity, maxHeight: .infinity)
            if model.selected != nil {
                WordInspector(model: model)
                    .frame(minWidth: 360, idealWidth: 420, maxWidth: 540, maxHeight: .infinity, alignment: .top)
                    .background(.background.secondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .toolbar {
            if model.recording || !model.rows.isEmpty {
                ToolbarItemGroup(placement: .primaryAction) {
                    if model.transcriptionModel.supportsGlossary { GameGlossaryPicker(model: model) }
                    if model.recording {
                        Button("Stop Capture", systemImage: "stop.fill", action: model.stop)
                            .labelStyle(.titleAndIcon)
                            .disabled(model.stopping)
                    } else {
                        Button("New Capture…", systemImage: "record.circle", action: openCaptureSetup)
                            .disabled(model.starting || model.choosingWindow)
                    }
                }
            }
        }
        .sheet(isPresented: $showingCaptureSetup) { CaptureSetupView(model: model) }
        .onChange(of: model.recording) { if model.recording { followingLive = true } }
        .sheet(isPresented: $model.showingPronunciationSetup) { PronunciationKeyView(model: model) }
        .task {
            if !model.modelsReady && !model.loadingModels { model.loadModels() }
            model.refreshAnki()
        }
        .alert("VG Sentence Mining", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button("OK") { model.error = nil }
        } message: { Text(model.error ?? "") }
    }

    private var transcriptPane: some View {
        VStack(spacing: 0) {
            Group {
                if model.rows.isEmpty { welcome }
                else { transcript }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            if !model.rows.isEmpty || model.captureRecoveryNotice != nil {
                Divider()
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(model.status).lineLimit(1)
                        if let notice = model.captureRecoveryNotice {
                            Text(notice).foregroundStyle(.primary)
                        }
                    }
                    Spacer()
                }
                    .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 20).padding(.vertical, 9).background(.bar)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var welcome: some View {
        ContentUnavailableView {
            Label(model.recording ? "Listening to \(model.sourceName)" : "Mine words as you play", systemImage: "text.bubble")
        } description: {
            Text(model.recording
                 ? "Play your game, then return here to choose a word."
                 : "Turn game dialogue into cards for Meguri or Anki.")
        } actions: {
            VStack(spacing: 12) {
                if !model.recording {
                    Button(model.choosingWindow ? "Choose the Game in macOS…" : model.installingModel != nil ? "View Installation…" : model.modelsReady ? "Start Capture…" : "Speech Settings…", action: openCaptureSetup)
                        .buttonStyle(.borderedProminent).controlSize(.regular).disabled(model.choosingWindow || model.starting)
                }
                if model.loadingModels {
                    HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Preparing speech recognition…").font(.callout).foregroundStyle(.secondary) }
                } else if let progress = model.installationProgress {
                    HStack(spacing: 8) { ProgressView().controlSize(.small); Text(progress.message).font(.callout).foregroundStyle(.secondary) }
                } else if !model.modelsReady && !model.recording {
                    Text("One model download. Then capture dialogue locally.").font(.callout).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func openCaptureSetup() {
        if model.modelsReady && model.installingModel == nil {
            showingCaptureSetup = true
        } else {
            model.settingsPage = .speech
            openSettings()
        }
    }

    private var transcript: some View {
        ScrollViewReader { scroll in
            VStack(spacing: 0) {
                HStack {
                    if model.recording {
                        Label {
                            Text(model.sourceName).lineLimit(1)
                        } icon: {
                            Image(systemName: "circle.fill").font(.caption2).foregroundStyle(.red)
                        }
                        .accessibilityLabel("Recording \(model.sourceName)")
                    }
                    Text("\((model.rows.first?.language ?? model.language).name) · Last 30 minutes")
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    if !followingLive {
                        Button("Jump to latest", systemImage: "arrow.down") {
                            followingLive = true
                            if let id = model.rows.last?.id { scroll.scrollTo(id, anchor: .bottom) }
                        }.buttonStyle(.borderless)
                    }
                }.font(.caption).padding(.horizontal, 20).padding(.vertical, 10)
                List {
                    ForEach(model.rows) { row in
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 10) {
                                Text(row.capturedAt, format: .dateTime.hour().minute().second())
                                Text(row.speaker.map { "Speaker \($0 + 1)" } ?? "Speaker unknown")
                            }.font(.caption).foregroundStyle(.secondary)
                            WordFlowLayout(spacing: 3) {
                                ForEach(row.words.indices, id: \.self) { index in
                                    let word = row.words[index]
                                    let label = Text(word.text).font(.body).padding(2)
                                    if let term = word.selectionText {
                                        Button {
                                            followingLive = false
                                            model.select(word, in: row)
                                        } label: { label }
                                        .buttonStyle(.plain)
                                        .background(model.selected?.id == row.id && word == model.selectedToken ? Color.accentColor.opacity(0.2) : .clear, in: RoundedRectangle(cornerRadius: 3))
                                        .help("Show the meaning of \(term)")
                                    } else {
                                        label
                                    }
                                }
                            }
                        }
                        .padding(.vertical, 8)
                        .id(row.id)
                    }
                }
                .listStyle(.inset)
                .onScrollGeometryChange(for: TranscriptViewport.self) { geometry in
                    TranscriptViewport(geometry)
                } action: { old, new in
                    // Some keyboard and scrollbar movements have no drag phase.
                    if let follow = new.followChange(from: old), follow != followingLive { followingLive = follow }
                }
                .onScrollPhaseChange { old, phase, context in
                    if phase == .interacting {
                        followingLive = false
                    } else if phase == .idle, old == .interacting || old == .decelerating,
                              TranscriptViewport(context.geometry).atBottom {
                        followingLive = true
                    }
                }
                .onChange(of: model.rows.last, initial: true) {
                    if followingLive, let id = model.rows.last?.id { scroll.scrollTo(id, anchor: .bottom) }
                }
            }
        }
    }

    private struct TranscriptViewport: Equatable {
        let visible: CGRect
        let height: CGFloat
        var atBottom: Bool { visible.maxY >= height - 2 }

        init(_ geometry: ScrollGeometry) {
            visible = geometry.visibleRect
            height = geometry.contentSize.height
        }

        func followChange(from old: Self) -> Bool? {
            guard height == old.height, visible.size == old.visible.size else { return nil }
            if !atBottom && visible.minY < old.visible.minY { return false }
            if atBottom && !old.atBottom && visible.minY > old.visible.minY { return true }
            return nil
        }
    }
}

private struct CaptureSetupView: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openSettings) private var openSettings
    @ScaledMetric private var formHeight = 128.0
    @ScaledMetric private var glossaryRowHeight = 37.0
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Start Capture")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            Form {
                Section {
                    Picker("Language", selection: Binding(get: { model.language }, set: model.setCaptureLanguage)) {
                        ForEach(model.enabledLanguages, id: \.self) { Text($0.name).tag($0) }
                    }
                    .disabled(!model.canChangeTranscriptionModel)
                    if model.transcriptionModel.supportsGlossary {
                        LabeledContent("Game glossary") { GameGlossaryPicker(model: model) }
                    }
                    LabeledContent("Transcription") {
                        if model.loadingModels {
                            ProgressView().controlSize(.small).accessibilityLabel("Loading speech model")
                        } else {
                            Text(model.transcriptionModel.name).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .frame(height: formHeight + (model.transcriptionModel.supportsGlossary ? glossaryRowHeight : 0))
            if let status = model.languageStatus {
                Text(status).font(.callout).foregroundStyle(.secondary)
            }
            if !model.rows.isEmpty {
                Text("Starting a new capture replaces the current 30-minute buffer.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                if model.modelsReady {
                    Button("Language Settings…") { showSettings(.languages) }
                        .buttonStyle(.link)
                } else if !model.loadingModels {
                    Button("Speech Settings…") { showSettings(.speech) }
                        .buttonStyle(.link)
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Choose Game Window…") { dismiss(); model.chooseWindow() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.modelsReady || model.starting || model.choosingWindow)
            }
        }
        .padding(20)
        .frame(width: 480)
    }

    private func showSettings(_ page: SettingsPage) {
        model.settingsPage = page
        dismiss()
        openSettings()
    }
}

private struct WordInspector: View {
    @ObservedObject var model: AppModel
    @Environment(\.openSettings) private var openSettings
    @State private var screenshotImage: NSImage?
    var body: some View {
        if let selected = model.selected {
            VStack(spacing: 0) {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(model.learningWord ?? model.selectedWord).font(.title2).fontWeight(.semibold)
                        if let word = model.learningWord, word != model.selectedWord {
                            Text("In sentence: \(model.selectedWord)").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    TimelineView(.periodic(from: selected.capturedAt, by: 1)) { context in
                        let seconds = max(0, Int(ceil(selected.expiresAt.timeIntervalSince(context.date))))
                        Text(String(format: "%02d:%02d", seconds / 60, seconds % 60))
                    }
                    .font(.caption).monospacedDigit().foregroundStyle(.secondary).help("Time left in the 30-minute buffer")
                    Button { model.dismissSelection() } label: { Image(systemName: "xmark") }.buttonStyle(.borderless).accessibilityLabel("Close word preview")
                }.padding(.horizontal, 20).padding(.vertical, 12)
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        HStack(spacing: 8) {
                            if model.translating && model.learningWord == nil {
                                ProgressView().controlSize(.small)
                                Text("Preparing dictionary form…").font(.callout).foregroundStyle(.secondary)
                            } else if model.synthesizing {
                                ProgressView().controlSize(.small)
                                Text("Preparing word pronunciation…").font(.callout).foregroundStyle(.secondary)
                            } else if model.hasCurrentWordAudio {
                                Button(action: model.playWordAudio) { Label("Play word", systemImage: "speaker.wave.2") }
                                Text("Card term").font(.caption).foregroundStyle(.secondary)
                            } else {
                                Button(model.hasReplicateToken ? "Generate word audio" : "Set up word audio…", action: model.generatePronunciation)
                                    .disabled(model.learningWord == nil || model.translating)
                            }
                        }
                        if let error = model.pronunciationError { Text(error).font(.caption).foregroundStyle(.red) }
                        if let image = screenshotImage {
                            Image(nsImage: image).resizable().aspectRatio(contentMode: .fit).frame(maxWidth: .infinity)
                        } else if model.frameIndex < 0 {
                            ContentUnavailableView("Frame expired", systemImage: "photo",
                                description: Text(model.frames.isEmpty ? "No frames remain for this sentence." : "Choose another frame using the right arrow."))
                                .frame(height: 150)
                        } else {
                            ContentUnavailableView("No matching image", systemImage: "photo", description: Text("The game window may have stopped drawing in the background.")).frame(height: 150)
                        }
                        HStack {
                            Button { model.frameIndex -= 1 } label: { Label("Previous frame", systemImage: "chevron.left") }.disabled(model.frameIndex <= 0)
                            Spacer()
                            if let frame = model.chosenFrame { Text(frame.date, style: .time).foregroundStyle(.secondary) }
                            Spacer()
                            Button { model.frameIndex += 1 } label: { Label("Next frame", systemImage: "chevron.right") }.disabled(model.frameIndex + 1 >= model.frames.count)
                        }.font(.caption).buttonStyle(.borderless).labelStyle(.iconOnly)
                        if model.translating {
                            HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Preparing English…").font(.callout).foregroundStyle(.secondary) }
                        }
                        field("Dictionary form", text: $model.dictionaryForm)
                        Text("Cards and word audio use the dictionary form for single words and the original wording for phrases.")
                            .font(.caption).foregroundStyle(.secondary)
                        field("Meaning in this sentence", text: $model.definition)
                        Divider()
                        field("Original sentence", text: $model.sentence)
                        field("English translation", text: $model.sentenceTranslation)
                        HStack {
                            Button(action: model.playClip) { Label("Play sentence", systemImage: "play.fill") }
                            Spacer()
                            Text("\(selected.end - selected.start, specifier: "%.1f") s").font(.caption).foregroundStyle(.secondary)
                        }
                        Button("Regenerate English", action: model.explainSelection).controlSize(.small).disabled(model.translating)
                    }.padding(.horizontal, 20).padding(.bottom, 20)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
                Divider()
                HStack {
                    if let message = model.exportStatus { Label(message, systemImage: "checkmark.circle").font(.caption) }
                    else if let target = model.ankiTargetForSelection { Text(target.deckName).font(.caption).foregroundStyle(.secondary).lineLimit(1).help("\(target.profileName) · \(target.noteTypeName)") }
                    if !model.hasExportDestination { Button("Card Export Settings…") { model.settingsPage = .anki; openSettings() }.buttonStyle(.borderless) }
                    Spacer()
                    if model.sending { ProgressView().controlSize(.small) }
                    Button(model.ankiCatalog.map { "Send to \($0.appName)" } ?? "Export Card", action: model.exportCard)
                        .buttonStyle(.borderedProminent).disabled(!model.canSend)
                }.padding(16).frame(maxWidth: .infinity).background(.bar)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .task(id: model.chosenFrame?.id) {
                screenshotImage = model.chosenFrame.flatMap { NSImage(contentsOf: $0.url) }
            }
        }
    }
    private func field(_ label: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            TextField(label, text: text, axis: .vertical).textFieldStyle(.roundedBorder)
        }
    }
}

struct WordFlowLayout: Layout {
    var spacing: CGFloat

    struct Cache {
        let sizes: [CGSize]
        var spacing: CGFloat?
        var size = CGSize.zero
        var placements: [(point: CGPoint, proposal: ProposedViewSize)] = []
    }

    func makeCache(subviews: Subviews) -> Cache {
        Cache(sizes: subviews.map { $0.sizeThatFits(.unspecified) })
    }

    private func arrange(_ subviews: Subviews, width proposed: CGFloat, cache: inout Cache) {
        // SwiftUI can ask for the maximum size before proposing a finite width.
        let width = proposed.isFinite ? max(0, proposed) : cache.sizes.enumerated().reduce(CGFloat.zero) {
            $0 + ($1.offset == 0 ? 0 : spacing) + $1.element.width
        }
        guard cache.size.width != width || cache.spacing != spacing else { return }
        cache.spacing = spacing
        cache.placements.removeAll(keepingCapacity: true)
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0
        for (index, ideal) in cache.sizes.enumerated() {
            let constrained = width > 0 && ideal.width > width
            let proposal = constrained ? ProposedViewSize(width: width, height: nil) : .unspecified
            let size = constrained ? subviews[index].sizeThatFits(proposal) : ideal
            if x > 0 && x + size.width > width { x = 0; y += rowHeight + spacing; rowHeight = 0 }
            cache.placements.append((CGPoint(x: x, y: y), proposal))
            x = x + size.width + spacing; rowHeight = max(rowHeight, size.height)
        }
        cache.size = CGSize(width: width, height: y + rowHeight)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        arrange(subviews, width: proposal.width ?? 400, cache: &cache)
        return cache.size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        arrange(subviews, width: bounds.width, cache: &cache)
        for (index, view) in subviews.enumerated() {
            let (point, proposal) = cache.placements[index]
            view.place(at: CGPoint(x: bounds.minX + point.x, y: bounds.minY + point.y), proposal: proposal)
        }
    }
}

struct PronunciationKeyView: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var token = ""
    @State private var error: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Word pronunciation").font(.title2).fontWeight(.semibold)
            Text("Generate word pronunciation with \(model.pronunciationModel.name) on Replicate.")
            SecureField("Replicate API key", text: $token).textFieldStyle(.roundedBorder).onSubmit(save)
            Link("Get a Replicate API key", destination: URL(string: "https://replicate.com/account/api-tokens")!)
            Text("Your key is stored in macOS Keychain. Only the selected word is sent to Replicate and your selected voice provider. You can change the audio model in Settings.").font(.caption).foregroundStyle(.secondary)
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel") { token = ""; dismiss() }.keyboardShortcut(.cancelAction)
                Button(model.selected == nil ? "Save key" : "Save and generate", action: save)
                    .keyboardShortcut(.defaultAction).disabled(token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }.padding(24).frame(width: 440)
    }
    private func save() {
        do { try model.saveReplicateKey(token); token = ""; dismiss() }
        catch { self.error = error.localizedDescription }
    }
}
