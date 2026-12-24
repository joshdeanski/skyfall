import AVFoundation
import SwiftUI

/// Settings → Voice: whether replies are read out, who reads them (ElevenLabs, OpenRouter or the
/// Mac), their keys, voices and tuning, and a sample to hear the choice.
struct VoiceSettingsView: View {
    @State private var store = SkyfallStore.shared
    @State private var controller = PilotController.shared

    @State private var elevenLabsKeyDraft = ""
    @State private var openRouterKeyDraft = ""
    @State private var elevenVoices: [ElevenLabsVoice] = []
    @State private var isLoadingVoices = false
    @State private var voiceLoadError: String?
    @State private var loadedForKey = ""
    @State private var openRouterModels: [OpenRouterTTSModel] = []
    @State private var isLoadingOpenRouterModels = false
    @State private var openRouterModelsError: String?
    @State private var openRouterRealtimeError: String?
    @State private var openRouterLoadedFor = ""
    @State private var macVoices: [ChoiceItem] = []
    @State private var isTesting = false
    @State private var testMessage: String?
    @State private var testFailed = false

    private static let sample = "Hello! This is Skyfall, speaking in the voice you chose."

    private var speech: SpeechSettings { controller.settings.speech }

    var body: some View {
        Form {
            Section {
                Toggle("Speak replies out loud", isOn: Live.binding(controller, \PilotController.settings.speakReplies))
                Toggle("Stop reading out when I start talking", isOn: Live.binding(controller, \PilotController.settings.stopsSpeakingWhenITalk))
                    .disabled(!controller.settings.speakReplies)
                Picker("Voice", selection: providerBinding) {
                    ForEach(SpeechProvider.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                Text(providerDescription)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } header: {
                Text("Speaking")
            } footer: {
                Text("Skyfall reads out its questions and what it tells you. While it speaks it still listens, and leaves its own words alone, so you can say “stop” at any time. If ElevenLabs or OpenRouter can't speak (no key, no connection, no credit left), the Mac's own voice reads the reply instead.")
            }

            switch speech.provider {
            case .elevenLabs: elevenLabsSections
            case .openRouter: openRouterSections
            case .system: EmptyView()
            }

            macVoiceSection
            previewSection
        }
        .formStyle(.grouped)
        .task {
            elevenLabsKeyDraft = ""
            openRouterKeyDraft = ""
            if macVoices.isEmpty { macVoices = Self.macVoiceChoices() }
            await loadForProvider(speech.provider)
        }
        .onDisappear { stopTest() }
        .onChange(of: speech.provider) { _, provider in
            stopTest()
            testMessage = nil
            Task { await loadForProvider(provider) }
        }
    }

    private func loadForProvider(_ provider: SpeechProvider) async {
        switch provider {
        case .elevenLabs: await loadElevenLabsVoices(force: false)
        case .openRouter: await loadOpenRouterTTSModels(force: false)
        case .system: break
        }
    }

    // MARK: - Provider

    private var providerBinding: Binding<SpeechProvider> {
        Live.binding(
            controller, \PilotController.settings.speech.provider,
            set: { provider in
                guard speech.provider != provider else { return }
                update { $0.provider = provider }
            }
        )
    }

    private var providerDescription: String {
        switch speech.provider {
        case .elevenLabs:
            "Natural voices from your ElevenLabs account. Save an API key, then choose a voice from your library. The reply's text is sent to api.elevenlabs.io."
        case .openRouter:
            "Text-to-speech and realtime models through OpenRouter, billed to your OpenRouter account. Save an API key, pick a model, then one of its voices. The reply's text is sent to openrouter.ai."
        case .system:
            "The voice built into macOS. Nothing leaves this Mac."
        }
    }

    // MARK: - Keys

    /// A key row like the Anthropic one: saved shows "Saved in Keychain" and Remove; otherwise a field to paste it in.
    @ViewBuilder
    private func keyRow(_ title: String, saved: Bool, draft: Binding<String>, save: @escaping () -> Void, remove: @escaping () -> Void) -> some View {
        if saved {
            LabeledContent(title) {
                HStack {
                    Text("Saved in Keychain").foregroundStyle(.secondary)
                    Button("Remove", action: remove)
                }
            }
        } else {
            HStack {
                SecureField(title, text: draft)
                Button("Save", action: save)
                    .disabled(draft.wrappedValue.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
    }

    // MARK: - ElevenLabs

    private var elevenLabsModelChoices: [ChoiceItem] {
        var items: [ChoiceItem] = [
            ChoiceItem(id: "eleven_v4", title: "Eleven v4", subtitle: "Most expressive · best quality", symbol: "sparkles", badge: "BEST"),
            ChoiceItem(id: "eleven_flash_v2_5", title: "Flash v2.5", subtitle: "Lowest latency · quickest to start talking", symbol: "bolt.fill", badge: "FAST"),
            ChoiceItem(id: "eleven_multilingual_v2", title: "Multilingual v2", subtitle: "Reliable all-rounder · 29 languages", symbol: "globe"),
            ChoiceItem(id: "eleven_turbo_v2_5", title: "Turbo v2.5", subtitle: "Balanced speed and quality", symbol: "speedometer")
        ]
        let current = speech.elevenLabsModelID.trimmingCharacters(in: .whitespacesAndNewlines)
        if !current.isEmpty, !items.contains(where: { $0.id == current }) {
            items.insert(ChoiceItem(id: current, title: "Saved ElevenLabs model", subtitle: current, symbol: "cpu"), at: 0)
        }
        return items
    }

    private var elevenVoiceChoices: [ChoiceItem] {
        var items = elevenVoices.map { voice in
            ChoiceItem(id: voice.id, title: voice.name, subtitle: voice.subtitle.isEmpty ? "ElevenLabs voice" : voice.subtitle, symbol: "waveform")
        }
        let currentID = speech.elevenLabsVoiceID
        if !currentID.isEmpty, !items.contains(where: { $0.id == currentID }) {
            let savedName = speech.elevenLabsVoiceName.trimmingCharacters(in: .whitespacesAndNewlines)
            items.insert(ChoiceItem(id: currentID, title: savedName.isEmpty ? "Saved voice" : savedName, subtitle: "Saved ElevenLabs voice", symbol: "waveform"), at: 0)
        }
        return items
    }

    @ViewBuilder
    private var elevenLabsSections: some View {
        Section {
            keyRow("ElevenLabs API key", saved: store.hasElevenLabsKey, draft: $elevenLabsKeyDraft, save: {
                if store.saveElevenLabsKey(elevenLabsKeyDraft) {
                    elevenLabsKeyDraft = ""
                    testMessage = nil
                    Task { await loadElevenLabsVoices(force: true) }
                }
            }, remove: {
                store.saveElevenLabsKey("")
                elevenVoices = []
                loadedForKey = ""
                voiceLoadError = nil
            })

            if store.hasElevenLabsKey {
                LabeledContent("Voice") {
                    HStack(spacing: 6) {
                        SearchableSelectField(
                            items: elevenVoiceChoices,
                            selectedID: speech.elevenLabsVoiceID.isEmpty ? nil : speech.elevenLabsVoiceID,
                            placeholder: isLoadingVoices ? "Loading voices…" : (elevenVoices.isEmpty ? "No voices loaded yet" : "Choose a voice"),
                            searchPlaceholder: "Search voices",
                            isLoading: isLoadingVoices,
                            isDisabled: elevenVoiceChoices.isEmpty && !isLoadingVoices,
                            emptyMessage: elevenVoices.isEmpty ? "Refresh to load your voices" : "No voices found"
                        ) { item in
                            update {
                                $0.elevenLabsVoiceID = item.id
                                $0.elevenLabsVoiceName = item.title
                            }
                        }
                        .frame(width: 290)

                        Button {
                            Task { await loadElevenLabsVoices(force: true) }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .buttonStyle(.borderless)
                        .disabled(isLoadingVoices)
                        .help("Refresh ElevenLabs voices")
                        .accessibilityLabel("Refresh ElevenLabs voices")
                    }
                }

                if let voiceLoadError {
                    problem(voiceLoadError) { Task { await loadElevenLabsVoices(force: true) } }
                }

                LabeledContent("Model") {
                    SearchableSelectField(
                        items: elevenLabsModelChoices,
                        selectedID: speech.elevenLabsModelID.trimmingCharacters(in: .whitespacesAndNewlines),
                        placeholder: "Eleven v4",
                        searchPlaceholder: "Search ElevenLabs models",
                        popoverWidth: 340
                    ) { item in
                        update { $0.elevenLabsModelID = item.id }
                    }
                    .frame(width: 320)
                }

                if let library = URL(string: "https://elevenlabs.io/app/voice-library") {
                    Link("Open the ElevenLabs voice library to add more voices", destination: library)
                }
            } else {
                Text("Get a key at elevenlabs.io, under API Keys. It's kept in your Keychain and only sent to ElevenLabs.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("ElevenLabs")
        } footer: {
            Text(voicePickerHint)
        }

        if store.hasElevenLabsKey {
            Section {
                sliderRow("Stability", value: settingBinding(\.elevenLabsStability), range: 0...1)
                sliderRow("Similarity", value: settingBinding(\.elevenLabsSimilarity), range: 0...1)
                sliderRow("Style", value: settingBinding(\.elevenLabsStyle), range: 0...1)
                sliderRow("Speed", value: settingBinding(\.elevenLabsSpeed), range: 0.7...1.2)
                Toggle("Speaker boost", isOn: settingBinding(\.elevenLabsSpeakerBoost))
            } header: {
                Text("Voice Tuning")
            } footer: {
                Text("Lower stability sounds livelier, higher steadier. Speaker boost adds clarity and presence for most voices.")
            }
        }
    }

    private var voicePickerHint: String {
        if !store.hasElevenLabsKey { return "Save an API key to load your voices." }
        if isLoadingVoices { return "Loading voices…" }
        if elevenVoices.isEmpty { return "Refresh to load your voices." }
        return "\(elevenVoices.count) \(elevenVoices.count == 1 ? "voice" : "voices") available."
    }

    private func loadElevenLabsVoices(force: Bool) async {
        let key = store.elevenLabsKey
        guard !key.isEmpty else {
            elevenVoices = []
            voiceLoadError = nil
            return
        }
        if !force, loadedForKey == key, !elevenVoices.isEmpty { return }
        if isLoadingVoices { return }
        isLoadingVoices = true
        voiceLoadError = nil
        defer { isLoadingVoices = false }

        do {
            let voices = try await TTSService.fetchElevenLabsVoices(apiKey: key)
            elevenVoices = voices
            loadedForKey = key
            let currentID = speech.elevenLabsVoiceID
            if let matched = voices.first(where: { $0.id == currentID }) {
                if speech.elevenLabsVoiceName != matched.name {
                    update { $0.elevenLabsVoiceName = matched.name }
                }
            } else if currentID.isEmpty, let first = voices.first {
                update {
                    $0.elevenLabsVoiceID = first.id
                    $0.elevenLabsVoiceName = first.name
                }
            }
        } catch {
            voiceLoadError = TTSService.friendlyMessage(for: error, provider: .elevenLabs)
        }
    }

    // MARK: - OpenRouter

    private var selectedOpenRouterModel: OpenRouterTTSModel? {
        let id = speech.openRouterTTSModel
        if let match = openRouterModels.first(where: { $0.id == id }) { return match }
        if speech.realtime != nil, openRouterRealtimeError != nil { return nil }
        return id.isEmpty && openRouterModels.isEmpty ? nil : openRouterModels.first
    }

    private var openRouterModelChoices: [ChoiceItem] {
        var items = openRouterModels.map { model in
            ChoiceItem(id: model.id, title: model.shortName, subtitle: model.summary, symbol: "waveform.badge.mic")
        }
        let current = speech.openRouterTTSModel
        if !current.isEmpty, !items.contains(where: { $0.id == current }) {
            let savedName = speech.openRouterTTSModelName.trimmingCharacters(in: .whitespacesAndNewlines)
            items.insert(ChoiceItem(id: current, title: savedName.isEmpty ? "Saved OpenRouter model" : savedName, subtitle: "Saved model", symbol: "arrow.triangle.branch"), at: 0)
        }
        return items
    }

    private var openRouterVoiceChoices: [ChoiceItem] {
        guard let model = selectedOpenRouterModel, !model.voices.isEmpty else { return [] }
        var items = model.voices.map { raw in
            ChoiceItem(id: raw, title: OpenRouterTTSModel.friendlyVoiceName(raw), symbol: "waveform")
        }
        let current = speech.openRouterTTSVoice
        if !current.isEmpty, !items.contains(where: { $0.id == current }) {
            let savedName = speech.openRouterTTSVoiceName.trimmingCharacters(in: .whitespacesAndNewlines)
            items.insert(ChoiceItem(id: current, title: savedName.isEmpty ? OpenRouterTTSModel.friendlyVoiceName(current) : savedName, subtitle: "Saved voice", symbol: "waveform"), at: 0)
        }
        return items
    }

    @ViewBuilder
    private var openRouterSections: some View {
        let model = selectedOpenRouterModel

        Section {
            keyRow("OpenRouter API key", saved: store.hasOpenRouterKey, draft: $openRouterKeyDraft, save: {
                if store.saveOpenRouterKey(openRouterKeyDraft) {
                    openRouterKeyDraft = ""
                    testMessage = nil
                    Task { await loadOpenRouterTTSModels(force: true) }
                }
            }, remove: {
                store.saveOpenRouterKey("")
                openRouterModels = []
                openRouterLoadedFor = ""
                openRouterModelsError = nil
            })

            if !store.hasOpenRouterKey {
                Text("Get a key at openrouter.ai, under Keys. It's kept in your Keychain and only sent to OpenRouter.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                LabeledContent("Model") {
                    HStack(spacing: 6) {
                        SearchableSelectField(
                            items: openRouterModelChoices,
                            selectedID: speech.openRouterTTSModel.isEmpty ? nil : speech.openRouterTTSModel,
                            placeholder: isLoadingOpenRouterModels ? "Loading models…" : (openRouterModels.isEmpty ? "No models loaded" : "Choose a model"),
                            searchPlaceholder: "Search models, or “realtime”",
                            isLoading: isLoadingOpenRouterModels,
                            isDisabled: openRouterModelChoices.isEmpty && !isLoadingOpenRouterModels,
                            emptyMessage: openRouterModels.isEmpty ? "Refresh to load the models" : "No models found",
                            popoverWidth: 350
                        ) { item in
                            if let selected = openRouterModels.first(where: { $0.id == item.id }) {
                                selectOpenRouterModel(selected)
                            }
                        }
                        .frame(width: 300)

                        Button {
                            Task { await loadOpenRouterTTSModels(force: true) }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .buttonStyle(.borderless)
                        .disabled(isLoadingOpenRouterModels)
                        .help("Refresh OpenRouter models")
                        .accessibilityLabel("Refresh OpenRouter models")
                    }
                }

                if let openRouterModelsError {
                    problem(openRouterModelsError) { Task { await loadOpenRouterTTSModels(force: true) } }
                } else if openRouterModels.isEmpty {
                    Text(isLoadingOpenRouterModels ? "Loading…" : "Refresh to load the models.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }

                if let openRouterRealtimeError {
                    problem(openRouterRealtimeError) { Task { await loadOpenRouterTTSModels(force: true) } }
                }

                if let model {
                    if model.voices.isEmpty {
                        LabeledContent("Voice") {
                            Text("This model chooses its own voice").foregroundStyle(.secondary)
                        }
                    } else {
                        LabeledContent("Voice") {
                            SearchableSelectField(
                                items: openRouterVoiceChoices,
                                selectedID: speech.openRouterTTSVoice.isEmpty ? nil : speech.openRouterTTSVoice,
                                placeholder: "Choose a voice",
                                searchPlaceholder: "Search voices",
                                emptyMessage: "No voices found",
                                popoverWidth: 340
                            ) { item in
                                update {
                                    $0.openRouterTTSVoice = item.id
                                    $0.openRouterTTSVoiceName = item.title
                                }
                            }
                            .frame(width: 320)
                        }
                    }
                    if model.formats.count > 1 {
                        Picker("Format", selection: settingBinding(\.openRouterTTSFormat)) {
                            ForEach(model.formats.filter { ["mp3", "wav", "pcm"].contains($0) }, id: \.self) { Text($0.uppercased()).tag($0) }
                            if !model.formats.contains(speech.openRouterTTSFormat) {
                                Text(speech.openRouterTTSFormat.uppercased()).tag(speech.openRouterTTSFormat)
                            }
                        }
                    }
                    if !model.description.isEmpty {
                        Text(model.description)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(3)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        } header: {
            Text("OpenRouter")
        } footer: {
            Text(store.hasOpenRouterKey && !openRouterModels.isEmpty
                 ? "\(openRouterModels.count) models available, \(openRouterModels.count { $0.realtime != nil }) of them realtime, which are heard while they're still being made. Audio is billed to your OpenRouter account."
                 : "Audio is billed to your OpenRouter account.")
        }

        if store.hasOpenRouterKey, let model {
            Section {
                sliderRow("Speed", value: openRouterSpeedBinding(model), range: openRouterSpeedRange(model))

                if model.supportsInstructions {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Delivery instructions")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        TextField("", text: settingBinding(\.openRouterTTSInstructions), prompt: Text("e.g. Speak warmly, clearly, and at a relaxed pace"))
                            .textFieldStyle(.roundedBorder)
                            .labelsHidden()
                            .multilineTextAlignment(.leading)
                        Text("Describe tone, pace or feeling. It goes to models that take delivery instructions.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Text("This model doesn't take delivery instructions through OpenRouter.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } header: {
                Text("Voice Tuning")
            } footer: {
                Text(model.supportsSpeed
                     ? "Speed is sent to this model with the request."
                     : "This model doesn't take a speed, so Skyfall plays its audio faster or slower on your Mac.")
            }
        }
    }

    private func loadOpenRouterTTSModels(force: Bool) async {
        let key = store.openRouterKey
        guard !key.isEmpty else {
            openRouterModels = []
            openRouterModelsError = nil
            return
        }
        if !force, openRouterLoadedFor == key, !openRouterModels.isEmpty {
            ensureOpenRouterSelection()
            return
        }
        if isLoadingOpenRouterModels { return }
        isLoadingOpenRouterModels = true
        openRouterModelsError = nil
        defer { isLoadingOpenRouterModels = false }

        do {
            async let realtime = OpenRouterRealtime.fetchModels(apiKey: key)
            let speech = try await TTSService.fetchOpenRouterTTSModels(apiKey: key, cacheMaxAge: force ? 0 : 12 * 60 * 60)
            // The realtime ones are in alpha and not open to every key; the rest work without them.
            openRouterRealtimeError = nil
            do {
                openRouterModels = try await speech + realtime
            } catch {
                openRouterModels = speech
                openRouterRealtimeError = "The realtime models couldn't be loaded. \(TTSService.friendlyMessage(for: error, provider: .openRouter))"
            }
            openRouterLoadedFor = key
            ensureOpenRouterSelection()
        } catch {
            openRouterModelsError = TTSService.friendlyMessage(for: error, provider: .openRouter)
        }
    }

    /// Keeps the saved model, voice, format and speed to what the chosen model accepts.
    private func ensureOpenRouterSelection() {
        guard !openRouterModels.isEmpty else { return }
        let settings = speech
        // A saved realtime model is kept when only the realtime list couldn't be loaded.
        if settings.realtime != nil, openRouterRealtimeError != nil { return }
        let model = openRouterModels.first(where: { $0.id == settings.openRouterTTSModel }) ?? openRouterModels[0]
        var voice = settings.openRouterTTSVoice
        if model.voices.isEmpty {
            voice = ""
        } else if !model.voices.contains(voice) {
            voice = model.voices[0]
        }
        let desiredSpeed = settings.openRouterTTSSpeed != 1.0 ? settings.openRouterTTSSpeed : settings.openRouterPlaybackRate
        let serverSpeed = model.supportsSpeed ? min(max(desiredSpeed, model.speedMin), model.speedMax) : 1.0
        let playbackRate = model.supportsSpeed ? 1.0 : min(max(desiredSpeed, 0.5), 2.0)
        let voiceName = voice.isEmpty ? "" : (voice == settings.openRouterTTSVoice && !settings.openRouterTTSVoiceName.isEmpty
                                               ? settings.openRouterTTSVoiceName : OpenRouterTTSModel.friendlyVoiceName(voice))
        let instructions = model.supportsInstructions ? settings.openRouterTTSInstructions : ""
        let format = model.formats.contains(settings.openRouterTTSFormat) ? settings.openRouterTTSFormat : model.preferredFormat
        var next = settings
        next.openRouterTTSModel = model.id
        next.openRouterTTSModelName = model.shortName
        next.openRouterRealtimeSchema = model.realtime?.rawValue ?? ""
        next.openRouterTTSVoice = voice
        next.openRouterTTSVoiceName = voiceName
        next.openRouterTTSFormat = format
        next.openRouterTTSSpeed = serverSpeed
        next.openRouterPlaybackRate = playbackRate
        next.openRouterTTSInstructions = instructions
        if next != settings { controller.settings.speech = next }
    }

    private func selectOpenRouterModel(_ model: OpenRouterTTSModel) {
        let voice = model.voices.first ?? ""
        let voiceName = voice.isEmpty ? "" : OpenRouterTTSModel.friendlyVoiceName(voice)
        update {
            let desiredSpeed = $0.openRouterTTSSpeed != 1.0 ? $0.openRouterTTSSpeed : $0.openRouterPlaybackRate
            $0.openRouterTTSModel = model.id
            $0.openRouterTTSModelName = model.shortName
            $0.openRouterRealtimeSchema = model.realtime?.rawValue ?? ""
            $0.openRouterTTSVoice = voice
            $0.openRouterTTSVoiceName = voiceName
            $0.openRouterTTSFormat = model.preferredFormat
            if model.supportsSpeed {
                $0.openRouterTTSSpeed = min(max(desiredSpeed, model.speedMin), model.speedMax)
                $0.openRouterPlaybackRate = 1.0
            } else {
                $0.openRouterTTSSpeed = 1.0
                $0.openRouterPlaybackRate = min(max(desiredSpeed, 0.5), 2.0)
            }
            if !model.supportsInstructions { $0.openRouterTTSInstructions = "" }
        }
    }

    private func openRouterSpeedRange(_ model: OpenRouterTTSModel) -> ClosedRange<Double> {
        model.supportsSpeed && model.speedMin < model.speedMax ? model.speedMin...model.speedMax : 0.5...2.0
    }

    private func openRouterSpeedBinding(_ model: OpenRouterTTSModel) -> Binding<Double> {
        Live.binding(
            controller, model.supportsSpeed ? \PilotController.settings.speech.openRouterTTSSpeed : \PilotController.settings.speech.openRouterPlaybackRate,
            set: { value in
                update {
                    if model.supportsSpeed {
                        $0.openRouterTTSSpeed = min(max(value, model.speedMin), model.speedMax)
                        $0.openRouterPlaybackRate = 1.0
                    } else {
                        $0.openRouterPlaybackRate = min(max(value, 0.5), 2.0)
                        $0.openRouterTTSSpeed = 1.0
                    }
                }
            }
        )
    }

    // MARK: - The Mac's voice

    private var macVoiceSection: some View {
        Section {
            LabeledContent("Mac voice") {
                SearchableSelectField(
                    items: macVoices,
                    selectedID: speech.systemVoiceID,
                    placeholder: "System voice",
                    searchPlaceholder: "Search macOS voices",
                    popoverWidth: 340
                ) { item in
                    update { $0.systemVoiceID = item.id }
                }
                .frame(width: 320)
            }
        } header: {
            Text("Mac Voice")
        } footer: {
            Text(speech.provider == .system
                 ? "System voice is the one chosen in System Settings → Accessibility → Spoken Content. More voices can be added there under System Voice → Manage Voices."
                 : "Reads replies when \(speech.provider.name) can't. System voice is the one chosen in System Settings → Accessibility → Spoken Content.")
        }
    }

    private static func macVoiceChoices() -> [ChoiceItem] {
        var items = [ChoiceItem(id: "", title: "System voice", subtitle: "The one in System Settings → Spoken Content", symbol: "laptopcomputer", badge: "AUTO")]
        let current = Locale.current.language.languageCode?.identifier ?? "en"
        func priority(_ language: String) -> Int { language.hasPrefix(current) ? 0 : language.hasPrefix("en") ? 1 : 2 }
        let voices = AVSpeechSynthesisVoice.speechVoices().sorted { lhs, rhs in
            let l = priority(lhs.language), r = priority(rhs.language)
            if l != r { return l < r }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
        for voice in voices {
            let code = voice.language.components(separatedBy: "-").first ?? voice.language
            let language = Locale.current.localizedString(forLanguageCode: code)?.capitalized ?? voice.language
            let quality: String
            switch voice.quality {
            case .premium: quality = "Premium"
            case .enhanced: quality = "Enhanced"
            default: quality = "Standard"
            }
            items.append(ChoiceItem(id: voice.identifier, title: voice.name, subtitle: "\(language) (\(voice.language)) · \(quality)", symbol: "waveform"))
        }
        return items
    }

    // MARK: - Preview

    private var previewSection: some View {
        Section {
            Text("“\(Self.sample)”")
                .font(.callout)
                .foregroundStyle(.secondary)
                .italic()
            HStack(spacing: 10) {
                Button(isTesting && controller.speaker.isSpeaking ? "Stop" : "Test voice") {
                    if isTesting && controller.speaker.isSpeaking {
                        stopTest()
                        testMessage = "Stopped."
                        testFailed = false
                    } else {
                        testVoice()
                    }
                }
                .buttonStyle(.borderedProminent)

                if let testMessage {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: testFailed ? "exclamationmark.triangle.fill" : (isTesting ? "waveform" : "checkmark.circle.fill"))
                            .foregroundStyle(testFailed ? Color.orange : Color.green)
                        Text(testMessage)
                            .font(.callout)
                            .foregroundStyle(testFailed ? Color.orange : Color.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
            }
        } header: {
            Text("Preview")
        }
    }

    private func testVoice() {
        isTesting = true
        testFailed = false
        let provider = speech.provider
        testMessage = provider == .system ? "Speaking…" : "Asking \(provider.name) for the audio…"
        controller.say(Self.sample, onFallback: { why in
            testFailed = true
            testMessage = "\(why) The Mac's own voice read it instead."
        }, onFinish: { error in
            isTesting = false
            if let error {
                testFailed = true
                testMessage = error
            } else if !testFailed {
                testMessage = "Played with \(provider == .system ? "the Mac's own voice" : provider.name)."
            }
        })
    }

    private func stopTest() {
        guard isTesting else { return }
        controller.speaker.stop()
        isTesting = false
    }

    // MARK: - Helpers

    private func update(_ change: (inout SpeechSettings) -> Void) {
        var next = controller.settings.speech
        change(&next)
        if next != controller.settings.speech { controller.settings.speech = next }
    }

    private func settingBinding<T>(_ keyPath: WritableKeyPath<SpeechSettings, T>) -> Binding<T> {
        Live.binding(controller, (\PilotController.settings.speech).appending(path: keyPath), set: { value in update { $0[keyPath: keyPath] = value } })
    }

    private func problem(_ message: String, retry: @escaping () -> Void) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
            Text(message).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button("Try again", action: retry).buttonStyle(.borderless)
        }
        .font(.callout)
        .foregroundStyle(.orange)
    }

    private func sliderRow(_ title: String, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        HStack(spacing: 12) {
            Text(title)
                .frame(width: 88, alignment: .leading)
            Slider(value: value, in: range)
                .accessibilityLabel(title)
            Text(String(format: "%.2f", value.wrappedValue))
                .font(.system(size: 11.5, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: 38, alignment: .trailing)
        }
    }
}
