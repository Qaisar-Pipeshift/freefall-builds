import FreefallClient
import FreefallCore
import SwiftUI

/// Settings > Custom: the user's own servers in one place. Each of the three
/// (model, speech to text, text to speech) has its own address, key and model,
/// and a key is only ever sent to the server it was saved for.
struct CustomPane: View {
    @ObservedObject var state: AppState
    @ViewState var showAdvanced = false

    var usesCustomModel: Bool { state.provider == CustomEndpoint.providerName }

    var body: some View {
        Form {
            modelSection
            if usesCustomModel { behaviourSection }
            listenSection
            speakSection
        }
        // Typing changes a setting per key press; the brain restarts once, after a pause.
        .task(id: state.custom) {
            try? await Task.sleep(nanoseconds: 900_000_000)
            guard !Task.isCancelled else { return }
            state.applyCustomSettings()
        }
        .onDisappear { state.applyCustomSettings() }
    }

    func note(_ text: String) -> some View {
        Text(text).font(T.callout).foregroundStyle(P.ink2).fixedSize(horizontal: false, vertical: true)
    }

    func problem(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle.fill").font(T.callout).foregroundStyle(P.ink2)
            .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: Model

    var modelSection: some View {
        Section(header: FormHeader("Model")) {
            Toggle(isOn: Binding(get: { usesCustomModel }, set: { on in
                state.provider = on ? CustomEndpoint.providerName : "OpenRouter"
                state.model = state.startingModel(for: state.provider)
                state.brainSettingsChanged()
            })) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Plan with my own model server")
                    note("It sees your screen and decides each step. It must read images. Off: the model in Settings > Models.")
                }
            }
            if usesCustomModel {
                CustomEndpointForm(state: state, list: state.customModels)
            }
        }
    }

    var behaviourSection: some View {
        Section(header: FormHeader("How the model is asked")) {
            Picker("Reasoning effort", selection: $state.custom.effort) {
                ForEach(CustomSettings.efforts, id: \.self) { Text($0.isEmpty ? "Not sent" : $0).tag($0) }
            }
            note("Sent as reasoning_effort. Use it with Thinking above. Not every server reads it.")
            Toggle(isOn: $state.custom.checkWithModel) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Let this model check risky actions")
                    note("Before a click or key that may send, delete or pay, the same server judges it. Off: offline rules on this Mac, which are faster and miss more.")
                }
            }
            DisclosureGroup("Advanced", isExpanded: $showAdvanced) { advanced }
        }
    }

    @ViewBuilder var advanced: some View {
        Picker("Pointing", selection: $state.custom.coordinates) {
            ForEach(CustomSettings.Coordinates.allCases, id: \.self) { Text($0.title).tag($0) }
        }
        note("How the model writes positions. If clicks land in the wrong place, try the other one.")
        number("Temperature", value: $state.custom.temperature, format: .number.precision(.fractionLength(0...2)))
        number("Longest reply per step (tokens)", value: $state.custom.maxTokens, format: .number.grouping(.never))
        number("Steps per task", value: $state.custom.maxTurns, format: .number.grouping(.never))
        number("Time per task (seconds)", value: $state.custom.maxSeconds, format: .number.grouping(.never))
        LabeledContent("Extra request fields") {
            TextField("", text: $state.custom.extraBody, prompt: Text("{\"top_p\": 0.9}"))
                .font(T.mono).settingsField(260).autocorrectionDisabled()
        }
        if let why = state.custom.extraBodyProblem { problem(why) } else {
            note("A JSON object added to every request. It wins over the settings above.")
        }
    }

    func number<V, F: ParseableFormatStyle>(_ title: String, value: Binding<V>, format: F) -> some View
    where F.FormatInput == V, F.FormatOutput == String {
        LabeledContent(title) {
            TextField("", value: value, format: format).font(T.mono).textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.trailing).labelsHidden().frame(width: 90).accessibilityLabel(title)
        }
    }

    // MARK: Speech

    var listenSection: some View {
        Section(header: FormHeader("Speech to text")) {
            Toggle(isOn: $state.custom.listen.on) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Use my own server for push to talk")
                    note("Your recording goes to its /audio/transcriptions.")
                }
            }
            if state.custom.listen.on {
                ServiceFields(state: state, service: $state.custom.listen, account: CustomSettings.listenKeyAccount,
                              modelPrompt: "e.g. whisper-1", httpAllowed: true)
                LabeledContent("Custom words") {
                    TextField("", text: $state.custom.words, prompt: Text("names, products, jargon"))
                        .settingsField(260).accessibilityLabel("Custom words")
                }
                note("Separated by commas. Keep it short: some models repeat these words when you say nothing.")
                if state.voiceKeptLocal {
                    problem("Voice stays on this Mac is on (Settings > Voice), so this server is not used.")
                }
            }
        }
    }

    var speaks: Bool { state.voiceOn && state.voiceEngine == .custom }

    var speakSection: some View {
        Section(header: FormHeader("Text to speech")) {
            Toggle(isOn: Binding(get: { speaks }, set: { on in
                if on { state.voiceOn = true }
                state.voiceEngine = on ? .custom : .system
            })) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Speak replies with my own server")
                    note("The text of each reply goes to its /audio/speech and plays as it streams. Off: the voice in Settings > Voice.")
                }
            }
            if speaks {
                ServiceFields(state: state, service: $state.custom.speak, account: CustomSettings.speakKeyAccount,
                              modelPrompt: "e.g. tts-1", httpAllowed: false)
                LabeledContent("Voice") {
                    TextField("", text: $state.custom.voice, prompt: Text("alloy"))
                        .font(T.mono).settingsField(160).autocorrectionDisabled()
                        .accessibilityLabel("Voice")
                }
                HStack {
                    Text("Speed").accessibilityHidden(true)
                    Spacer()
                    Text("Slow").font(T.caption).foregroundStyle(P.ink3)
                    Slider(value: $state.voiceRate, in: 0...1).labelsHidden().frame(width: 150).accessibilityLabel("Speech speed")
                    Text("Fast").font(T.caption).foregroundStyle(P.ink3)
                }
                LabeledContent("Test") { Button("Play a test reply") { state.playTestReply() } }
                note("If the server does not answer, this Mac's own voice speaks instead.")
            }
        }
    }
}

/// Address, key, model and a connection check for one speech server.
struct ServiceFields: View {
    @ObservedObject var state: AppState
    @Binding var service: CustomSettings.Service
    let account: String
    let modelPrompt: String
    /// The brain may use http:// to another computer when the user allows it;
    /// a request the app makes itself may not (App Transport Security).
    let httpAllowed: Bool

    @ViewState var keyDraft = KeychainDraft()
    @ViewState var savedKey: Bool?
    @ViewState var checking = false
    @ViewState var checked: CustomEndpoint.ListResult?

    var keySaved: Bool { savedKey ?? state.keyIsSaved(account) }
    var urlReady: Bool { CustomEndpoint.ready(baseURL: service.url, allowCleartext: service.allowCleartext) }

    var body: some View {
        LabeledContent("Server") {
            TextField("", text: $service.baseURL, prompt: Text("https://speech.example.com/v1"))
                .font(T.mono).settingsField(300).autocorrectionDisabled()
                .accessibilityLabel("Server address")
        }
        if CustomEndpoint.isCleartextRemote(service.url) {
            if httpAllowed {
                Toggle("Allow http:// to this server (unencrypted)", isOn: Binding(
                    get: { service.allowCleartext },
                    set: { service.cleartextOrigin = $0 ? service.origin : nil }))
            } else {
                warning("macOS lets Freefall use http:// only to this Mac. Use https:// for this server.")
            }
        }
        LabeledContent("Model") {
            TextField("", text: $service.model, prompt: Text(modelPrompt))
                .font(T.mono).settingsField(300).autocorrectionDisabled()
                .accessibilityLabel("Model name")
        }
        LabeledContent("API key") { keyRow }
        if keyDraft.saveFailed { warning("Could not save to Keychain. Try again.") }
        LabeledContent("Connection") {
            HStack(spacing: 8) {
                if checking { ProgressView().controlSize(.small) }
                Button("Check") { check() }.disabled(!urlReady || checking)
            }
        }
        if let checked { status(checked) } else if let why = service.problem, !service.baseURL.isEmpty { warning(why) }
    }

    @ViewBuilder var keyRow: some View {
        HStack(spacing: 8) {
            if keySaved && service.keyApplies {
                Label("Saved in Keychain", systemImage: "checkmark.circle.fill").foregroundStyle(P.landed)
                Button("Remove") { removeKey() }
            } else if keySaved && service.keyOrigin != nil && service.keyOrigin != service.origin {
                Text("Saved for another server, not sent here.").foregroundStyle(P.ink2)
                Button("Use here") { service.keyOrigin = service.origin }.disabled(!urlReady)
                Button("Remove") { removeKey() }
            } else if keySaved && service.keyOrigin != nil {
                Text("Saved. Finish the fields above to use it.").foregroundStyle(P.ink2)
                Button("Remove") { removeKey() }
            } else {
                SecureField("", text: $keyDraft.value, prompt: Text("Only if your server asks for one"))
                    .settingsField(220).onSubmit { saveKey() }
                    .accessibilityLabel("API key")
                Button("Save") { saveKey() }.disabled(!keyDraft.canSave || !urlReady)
            }
        }
    }

    func warning(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle.fill").font(T.callout).foregroundStyle(P.ink2)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// Only whether the server answers and takes the key: a gateway's model
    /// list often leaves its speech models out, so the list is not shown.
    @ViewBuilder func status(_ result: CustomEndpoint.ListResult) -> some View {
        switch result {
        case .models, .empty:
            Label(service.keyApplies ? "The server answered and took the key." : "The server answered.",
                  systemImage: "checkmark.circle.fill").font(T.callout).foregroundStyle(P.landed)
        case .unavailable(let why):
            warning(why.replacingOccurrences(of: ", or enter the model ID by hand", with: "")
                .replacingOccurrences(of: " Enter the model ID by hand.", with: ""))
        default: warning(result.message)
        }
    }

    func check() {
        let asked = service
        let key = asked.keyApplies ? KeychainStore.read(account: account) : nil
        checking = true
        checked = nil
        Task { @MainActor in
            let result = await CustomEndpoint.listModels(baseURL: asked.url, key: key, allowCleartext: asked.allowCleartext,
                                                         send: CustomModelList.send)
            checking = false
            if asked == service { checked = result }  // an answer for an older address says nothing about this one
        }
    }

    func saveKey() {
        guard keyDraft.canSave, urlReady, let origin = service.origin else { return }
        if keyDraft.save(using: { KeychainStore.save($0, account: account) }) {
            savedKey = true
            service.keyOrigin = origin
            checked = nil
            state.keySaved(account: account)
        }
    }

    func removeKey() {
        guard KeychainStore.delete(account: account) || !KeychainStore.has(account: account) else { return }
        keyDraft = KeychainDraft()
        savedKey = false
        service.keyOrigin = nil
        checked = nil
        state.keySaved(account: account)
    }
}
