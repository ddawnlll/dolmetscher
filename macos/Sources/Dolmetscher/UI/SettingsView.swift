import SwiftUI
import DolmetscherCore

struct SettingsView: View {
    private let initialSettings: AppSettings
    private let onSave: (AppSettings, [CredentialTarget: String]) throws -> Void
    private let onResetBudget: () -> String
    private let onRequestClose: () -> Void

    @State private var sttProvider: SttProviderKind
    @State private var commitStrategy: String
    @State private var deepgramModel: String
    @State private var sourceLanguage: SupportedLanguage
    @State private var targetLanguage: SupportedLanguage
    @State private var translationProvider: TranslationProviderKind
    @State private var openAiModel: String
    @State private var myMemoryEmail: String
    @State private var fontSize: Double
    @State private var overlayOpacity: Double
    @State private var spendLimitText: String
    @State private var hourlyRateText: String
    @State private var deepgramKey: String = ""
    @State private var groqKey: String = ""
    @State private var elevenLabsKey: String = ""
    @State private var googleKey: String = ""
    @State private var deepLKey: String = ""
    @State private var openAiKey: String = ""
    @State private var stored: [CredentialTarget: Bool]
    @State private var runtimeInfo: String
    @State private var errorMessage: String = ""
    @State private var showError: Bool = false

    init(
        settings: AppSettings,
        credentialStore: CredentialStore,
        runtimeInfo: String,
        onSave: @escaping (AppSettings, [CredentialTarget: String]) throws -> Void,
        onResetBudget: @escaping () -> String,
        onRequestClose: @escaping () -> Void
    ) {
        self.initialSettings = settings
        self.onSave = onSave
        self.onResetBudget = onResetBudget
        self.onRequestClose = onRequestClose
        _sttProvider = State(initialValue: settings.sttProvider)
        _commitStrategy = State(initialValue: settings.commitStrategy)
        _deepgramModel = State(initialValue: settings.deepgramModel)
        _sourceLanguage = State(initialValue: settings.sourceLanguage)
        _targetLanguage = State(initialValue: settings.targetLanguage)
        _translationProvider = State(initialValue: settings.translationProvider)
        _openAiModel = State(initialValue: settings.openAiModel)
        _myMemoryEmail = State(initialValue: settings.myMemoryEmail)
        _fontSize = State(initialValue: settings.fontSize)
        _overlayOpacity = State(initialValue: settings.overlayOpacity)
        _spendLimitText = State(initialValue: String(format: "%.2f", settings.sessionSpendLimitUsd))
        _hourlyRateText = State(initialValue: String(format: "%.2f", settings.elevenLabsHourlyRateUsd))
        _stored = State(initialValue: Dictionary(
            uniqueKeysWithValues: CredentialTarget.allCases.map { ($0, credentialStore.has($0)) }
        ))
        _runtimeInfo = State(initialValue: runtimeInfo)
    }

    private var labelColor: Color { Color(rgb: (226, 232, 240)) }
    private var mutedColor: Color { Color(rgb: (148, 163, 184)) }
    private var blueColor: Color { Color(rgb: (147, 197, 253)) }
    private var cardColor: Color { Color(rgb: (24, 29, 39)) }
    private var borderColor: Color { Color(rgb: (38, 48, 66)) }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 11, weight: .semibold))
            .foregroundColor(blueColor)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func card<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        content()
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 6).fill(cardColor))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(borderColor, lineWidth: 1))
    }

    private func fieldLabel(_ text: String) -> some View {
        Text(text)
            .foregroundColor(labelColor)
            .frame(width: 155, alignment: .leading)
    }

    private func credentialRow(_ label: String, text: Binding<String>, target: CredentialTarget) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .foregroundColor(labelColor)
                .frame(width: 155, alignment: .leading)
            SecureField(stored[target] == true ? "Stored — leave blank to keep" : "Enter new key…", text: text)
                .textFieldStyle(.roundedBorder)
            Text(stored[target] == true ? "Stored" : "Not set")
                .font(.system(size: 11))
                .foregroundColor(stored[target] == true ? Color(rgb: (74, 222, 128)) : mutedColor)
                .frame(width: 58, alignment: .leading)
        }
    }

    private func parseDouble(_ text: String, fallback: Double) -> Double {
        let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: ".")
        return Double(normalized) ?? fallback
    }

    private func save() {
        var updated = initialSettings
        updated.sttProvider = sttProvider
        updated.deepgramModel = deepgramModel
        updated.commitStrategy = commitStrategy
        updated.sourceLanguage = sourceLanguage
        updated.targetLanguage = targetLanguage
        updated.translationProvider = translationProvider
        updated.openAiModel = openAiModel
        updated.myMemoryEmail = myMemoryEmail
        updated.fontSize = fontSize
        updated.overlayOpacity = overlayOpacity
        updated.sessionSpendLimitUsd = parseDouble(spendLimitText, fallback: initialSettings.sessionSpendLimitUsd)
        updated.elevenLabsHourlyRateUsd = parseDouble(hourlyRateText, fallback: initialSettings.elevenLabsHourlyRateUsd)

        var secrets: [CredentialTarget: String] = [:]
        if !deepgramKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { secrets[.deepgram] = deepgramKey }
        if !groqKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { secrets[.groq] = groqKey }
        if !elevenLabsKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { secrets[.elevenLabs] = elevenLabsKey }
        if !googleKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { secrets[.googleTranslate] = googleKey }
        if !deepLKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { secrets[.deepL] = deepLKey }
        if !openAiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { secrets[.openAI] = openAiKey }

        do {
            try onSave(updated.clamped(), secrets)
            onRequestClose()
        } catch {
            errorMessage = error.localizedDescription
            showError = true
        }
    }

    var body: some View {
        ZStack {
            Color(rgb: (17, 20, 27)).ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Dolmetscher")
                        .font(.system(size: 19, weight: .semibold))
                        .foregroundColor(Color(rgb: (248, 250, 252)))
                    Text(runtimeInfo)
                        .font(.system(size: 12))
                        .foregroundColor(mutedColor)

                    sectionHeader("API CREDENTIALS (MACOS KEYCHAIN)")
                    card {
                        VStack(spacing: 8) {
                            credentialRow("Deepgram Key", text: $deepgramKey, target: .deepgram)
                            credentialRow("Groq Key (Free)", text: $groqKey, target: .groq)
                            credentialRow("ElevenLabs Key", text: $elevenLabsKey, target: .elevenLabs)
                            credentialRow("Google Cloud Key", text: $googleKey, target: .googleTranslate)
                            credentialRow("DeepL Key", text: $deepLKey, target: .deepL)
                            credentialRow("OpenAI Key", text: $openAiKey, target: .openAI)
                        }
                    }

                    sectionHeader("TRANSCRIPTION & TRANSLATION")
                    card {
                        Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 8) {
                            GridRow {
                                fieldLabel("STT Provider")
                                Picker("", selection: $sttProvider) {
                                    ForEach(SttProviderKind.allCases, id: \.self) { kind in
                                        Text(kind.displayName).tag(kind)
                                    }
                                }
                                .labelsHidden()
                            }
                            GridRow {
                                fieldLabel("Deepgram Model")
                                TextField("nova-3", text: $deepgramModel)
                                    .textFieldStyle(.roundedBorder)
                            }
                            GridRow {
                                fieldLabel("Source Language (spoken)")
                                Picker("", selection: $sourceLanguage) {
                                    ForEach(SupportedLanguage.allCases, id: \.self) { language in
                                        Text(language.displayName).tag(language)
                                    }
                                }
                                .labelsHidden()
                            }
                            GridRow {
                                fieldLabel("Target Language (overlay)")
                                Picker("", selection: $targetLanguage) {
                                    ForEach(SupportedLanguage.allCases, id: \.self) { language in
                                        Text(language.displayName).tag(language)
                                    }
                                }
                                .labelsHidden()
                            }
                            GridRow {
                                fieldLabel("Commit Strategy")
                                Picker("", selection: $commitStrategy) {
                                    Text("turn_prediction").tag("turn_prediction")
                                    Text("vad").tag("vad")
                                }
                                .labelsHidden()
                            }
                            GridRow {
                                fieldLabel("Translation Provider")
                                Picker("", selection: $translationProvider) {
                                    ForEach(TranslationProviderKind.allCases, id: \.self) { kind in
                                        Text(kind.displayName).tag(kind)
                                    }
                                }
                                .labelsHidden()
                            }
                            GridRow {
                                fieldLabel("OpenAI Model")
                                TextField("gpt-4o-mini", text: $openAiModel)
                                    .textFieldStyle(.roundedBorder)
                            }
                            GridRow {
                                fieldLabel("MyMemory Email (opt)")
                                TextField("optional", text: $myMemoryEmail)
                                    .textFieldStyle(.roundedBorder)
                            }
                        }
                    }

                    sectionHeader("OVERLAY & SESSION SPENDING LIMIT")
                    card {
                        Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 8) {
                            GridRow {
                                fieldLabel("Font Size")
                                Slider(value: $fontSize, in: 12...48, step: 1)
                                Text("\(Int(fontSize.rounded())) pt")
                                    .foregroundColor(labelColor)
                                    .frame(width: 52, alignment: .trailing)
                            }
                            GridRow {
                                fieldLabel("Overlay Opacity")
                                Slider(value: $overlayOpacity, in: 0.25...1.0)
                                Text("\(Int((overlayOpacity * 100).rounded()))%")
                                    .foregroundColor(labelColor)
                                    .frame(width: 52, alignment: .trailing)
                            }
                            GridRow {
                                fieldLabel("Session Limit (USD)")
                                TextField("1.00", text: $spendLimitText)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 120)
                            }
                            GridRow {
                                fieldLabel("STT Rate (USD/hr)")
                                TextField("0.40", text: $hourlyRateText)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 120)
                            }
                        }
                    }

                    HStack {
                        Button("Reset Session Spend") {
                            runtimeInfo = onResetBudget()
                        }
                        Spacer()
                        Button("Cancel") {
                            onRequestClose()
                        }
                        Button("Save") {
                            save()
                        }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                    }
                }
                .padding(EdgeInsets(top: 16, leading: 18, bottom: 18, trailing: 18))
            }
        }
        .preferredColorScheme(.dark)
        .frame(minWidth: 580, minHeight: 720)
        .alert("Dolmetscher Settings", isPresented: $showError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage)
        }
    }
}
