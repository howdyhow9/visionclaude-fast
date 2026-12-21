import SwiftUI

struct SettingsView: View {
    @Binding var config: ClaudeConfig
    @Binding var activeFrameSource: FrameSourceType
    let isConnected: Bool
    let frameSourceStatus: FrameSourceStatus
    @ObservedObject var rayBanManager: RayBanManager
    @ObservedObject var modeManager: ModeManager
    let provider: AssistantProvider
    let shareFrame: Bool
    let onConnect: (AssistantProvider, Bool) -> Void
    let onRemoveKey: () -> Void
    @State private var selection: AssistantProvider = .claude
    @State private var frames = false
    @State private var newKey = ""
    @State private var hasKey = false
    @State private var keyError: String?
    @State private var loaded = false
    @AppStorage(WakeWord.enabledKey) private var wakeWordEnabled = true
    @AppStorage(NoiseFilter.enabledKey) private var noiseFilterEnabled = true
    @State private var micModeName = NoiseFilter.micModeName
    @ObservedObject private var voiceID = VoiceID.shared
    @AppStorage(VoiceID.enabledKey) private var voiceIDEnabled = true
    @AppStorage(VoiceID.sensitivityKey) private var voiceIDSensitivity = VoiceID.Sensitivity.normal.rawValue
    @State private var showVoiceSetup = false
    @State private var confirmForgetVoice = false
    @AppStorage(DirectModel.key) private var directModel = DirectModel.haiku.rawValue
    @AppStorage(DirectRouting.key) private var directRouting = DirectRouting.phoneFirst.rawValue
    @State private var newClaudeKey = ""
    @State private var hasClaudeKey = false
    let onConnectGlasses: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var testResult: String?
    @State private var isTesting = false
    @State private var confirmUnlink = false
    @State private var showRayBanInstructions = false
    @State private var showAddCustomMode = false

    // Anthropic brand accent
    private let accentColor = Color(red: 232/255, green: 123/255, blue: 53/255)

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        Task { await rayBanManager.openGlassesUpdate() }
                    } label: {
                        Label("Update glasses app in Meta AI", systemImage: "arrow.down.circle.fill")
                            .font(.headline)
                    }
                    .disabled(!rayBanManager.isRegistered)
                    if let issue = rayBanManager.updateIssue {
                        Text(issue).foregroundStyle(.red)
                    }
                } footer: {
                    Text(rayBanManager.isRegistered ? "After updating, return here and tap Retry glasses camera." : "Connect Glasses via Meta AI first.")
                }
                Section {
                    Picker("AI provider", selection: $selection) {
                        ForEach(AssistantProvider.allCases, id: \.self) { item in
                            Text(item.rawValue).tag(item)
                        }
                    }.pickerStyle(.segmented)
                } header: {
                    Text("AI provider")
                }
                if selection == .grok {
                    grokSettings
                } else {
                    if provider == .claude { connectionStatusSection }
                    directSection
                    serverSection
                }

                existingGrokBotSection

                // -- Modes --
                modesSection

                // -- Camera Source --
                if selection == .claude || frames { cameraSection }

                // -- Meta Ray-Ban Glasses --
                if selection == .claude || frames { rayBanSection }

                // -- Voice & Speech --
                voiceSection

                // -- ElevenLabs --
                if selection == .claude { elevenLabsSection }
            }
            .onAppear {
                guard !loaded else { return }
                loaded = true
                selection = provider
                frames = shareFrame
                hasKey = GrokKey.read() != nil
                hasClaudeKey = ClaudeKey.exists
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.large)
            .tint(accentColor)
            .sheet(isPresented: $showRayBanInstructions) {
                RayBanInstructionsView()
            }
            .sheet(isPresented: $showAddCustomMode) {
                AddCustomModeView(modeManager: modeManager)
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(selection == .grok ? "Cancel" : "Done") {
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                        if selection == .grok {
                            let key = newKey.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !key.isEmpty {
                                guard !key.contains(where: { $0.isWhitespace }), GrokKey.save(key) else {
                                    keyError = "Check your key and try saving again."
                                    return
                                }
                                newKey = ""
                            } else if !hasKey {
                                keyError = "Enter an xAI API key first."
                                return
                            }
                        } else {
                            let key = newClaudeKey.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !key.isEmpty {
                                guard key.hasPrefix("sk-ant-"), !key.contains(where: { $0.isWhitespace }),
                                      ClaudeKey.save(key) else {
                                    keyError = "That doesn't look like an Anthropic API key (sk-ant-…)."
                                    return
                                }
                                newClaudeKey = ""
                                hasClaudeKey = true
                            }
                        }
                        onConnect(selection, frames)
                        dismiss()
                    } label: {
                        Text(selection == .grok ? "Use Grok" : "Connect")
                            .fontWeight(.semibold)
                    }
                }
            }
        }
    }

    // MARK: - Phone-direct Claude

    private var directSection: some View {
        Section {
            SecureField(hasClaudeKey ? "Replace saved Anthropic key" : "Paste Anthropic API key (sk-ant-…)", text: $newClaudeKey)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            if let keyError, selection == .claude {
                Text(keyError).font(.caption).foregroundStyle(.red)
            }
            Picker("Model", selection: $directModel) {
                ForEach(DirectModel.allCases, id: \.rawValue) { Text($0.label).tag($0.rawValue) }
            }
            Picker("When the Mac is connected", selection: $directRouting) {
                ForEach(DirectRouting.allCases, id: \.rawValue) { Text($0.rawValue).tag($0.rawValue) }
            }
            if hasClaudeKey {
                Button("Remove Anthropic key", role: .destructive) {
                    if ClaudeKey.remove() { hasClaudeKey = false }
                }
            }
        } header: {
            Label("Phone-direct Claude", systemImage: "iphone")
                .textCase(nil)
                .font(.subheadline.weight(.semibold))
        } footer: {
            Text(hasClaudeKey
                 ? "Key saved on this iPhone. Without the Mac, the phone answers by itself. “Phone first” also answers everyday questions on the phone when the Mac is on, and sends email, Drive, saving, notes and people questions to the Mac."
                 : "Add an Anthropic API key so Jarvis works without the Mac. Billed per use by Anthropic, separately from a Claude subscription. Tap Connect to save.")
        }
    }

    private var existingGrokBotSection: some View {
        Section {
            NavigationLink {
                BotRelayView()
            } label: {
                Label("Existing Grok Bot", systemImage: "bolt.horizontal.circle")
            }
        } footer: {
            Text("Route “Ask my bot …” to a Grok Bot webhook through the Mac tunnel. Jarvis/Claude stays the default for everything else. Only one glasses app can be connected — keep VisionClaude.")
        }
    }

    private var grokSettings: some View {
        Section {
            Label("Grok 4.7 · Apple voice", systemImage: "waveform")
            SecureField(hasKey ? "Replace saved key" : "Paste xAI API key", text: $newKey)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            if hasKey {
                Button("Remove saved key", role: .destructive) {
                    guard GrokKey.remove() else {
                        keyError = "Could not remove the key."
                        return
                    }
                    newKey = ""
                    hasKey = false
                    onRemoveKey()
                }
            }
            if let keyError { Text(keyError).foregroundStyle(.red) }
            Link("Get an xAI API key", destination: URL(string: "https://console.x.ai/")!)
            Toggle("Include camera frame", isOn: $frames)
        } header: {
            Text("Direct to xAI")
        } footer: {
            Text("Tap Use Grok to save your key in this iPhone’s Keychain. Each question sends text and recent Grok turns to xAI. Camera sharing adds one image per question. API charges apply.")
        }
    }

    // MARK: - Connection Status

    private var connectionStatusSection: some View {
        Section {
            HStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(isConnected ? .green.opacity(0.15) : .red.opacity(0.15))
                        .frame(width: 36, height: 36)
                    Image(systemName: isConnected ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .font(.system(size: 20))
                        .foregroundStyle(isConnected ? .green : .red)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(isConnected ? "Connected" : "Disconnected")
                        .font(.headline)
                    Text(isConnected ? "Gateway is reachable" : "Tap Connect to establish a session")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Circle()
                    .fill(isConnected ? .green : .red)
                    .frame(width: 10, height: 10)
                    .shadow(color: isConnected ? .green.opacity(0.5) : .clear, radius: 4)
            }
            .padding(.vertical, 4)
        }
    }

    // MARK: - Server Settings

    private var serverSection: some View {
        Section {
            HStack(spacing: 14) {
                settingIcon("server.rack", color: .blue)
                Text("Host")
                Spacer()
                TextField("hostname.local", text: $config.gatewayHost)
                    .multilineTextAlignment(.trailing)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 14) {
                settingIcon("number", color: .blue)
                Text("Port")
                Spacer()
                TextField("18790", text: Binding(
                    get: { String(config.gatewayPort) },
                    set: { config.gatewayPort = Int($0) ?? 18790 }
                ))
                    .multilineTextAlignment(.trailing)
                    .keyboardType(.numberPad)
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 14) {
                settingIcon("key.fill", color: .blue)
                Text("Channel Token")
                Spacer()
                SecureField("paste token", text: $config.channelToken)
                    .multilineTextAlignment(.trailing)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }

            // Test Connection Button
            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                testConnection()
            } label: {
                HStack(spacing: 14) {
                    settingIcon("bolt.horizontal.circle.fill", color: accentColor)

                    Text("Test Connection")
                        .foregroundStyle(.primary)

                    Spacer()

                    if isTesting {
                        ProgressView()
                            .tint(accentColor)
                    } else if let result = testResult {
                        HStack(spacing: 4) {
                            Image(systemName: result.contains("OK") ? "checkmark.circle.fill" : "xmark.circle.fill")
                                .foregroundStyle(result.contains("OK") ? .green : .red)
                            Text(result)
                                .font(.caption)
                                .foregroundStyle(result.contains("OK") ? .green : .red)
                        }
                    } else {
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                }
            }
        } header: {
            Label("Gateway Connection", systemImage: "network")
                .textCase(nil)
                .font(.subheadline.weight(.semibold))
        } footer: {
            Text("Enter the address of your VisionClaude gateway server. The channel token enables direct Claude Code integration.")
        }
    }

    // MARK: - Modes Section

    private var modesSection: some View {
        Section {
            // Active mode display
            HStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(modeManager.activeMode.swiftColor.opacity(0.15))
                        .frame(width: 36, height: 36)
                    Image(systemName: modeManager.activeMode.icon)
                        .font(.system(size: 18))
                        .foregroundStyle(modeManager.activeMode.swiftColor)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("Active: \(modeManager.activeMode.name)")
                        .font(.headline)
                    Text(modeManager.activeMode.systemPrompt.prefix(60) + "...")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
            }
            .padding(.vertical, 2)

            // Built-in modes with visibility toggles
            ForEach(VisionMode.builtInModes) { mode in
                HStack(spacing: 14) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(mode.swiftColor.opacity(0.15))
                            .frame(width: 30, height: 30)
                        Image(systemName: mode.icon)
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(mode.swiftColor)
                    }
                    Text(mode.name)
                    Spacer()
                    Toggle("", isOn: Binding(
                        get: { modeManager.isBuiltInModeVisible(mode.id) },
                        set: { _ in modeManager.toggleBuiltInModeVisibility(id: mode.id) }
                    ))
                    .labelsHidden()
                }
            }

            // Custom modes (swipe to delete)
            let customModes = modeManager.allModes.filter { !$0.isBuiltIn }
            if !customModes.isEmpty {
                ForEach(customModes) { mode in
                    HStack(spacing: 14) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(mode.swiftColor.opacity(0.15))
                                .frame(width: 30, height: 30)
                            Image(systemName: mode.icon)
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(mode.swiftColor)
                        }
                        VStack(alignment: .leading, spacing: 1) {
                            Text(mode.name)
                                .font(.body)
                            Text("Custom")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "star.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(mode.swiftColor.opacity(0.6))
                    }
                }
                .onDelete { indexSet in
                    for index in indexSet {
                        let mode = customModes[index]
                        modeManager.deleteCustomMode(id: mode.id)
                    }
                }
            }

            // Add Custom Mode button
            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                showAddCustomMode = true
            } label: {
                HStack(spacing: 14) {
                    settingIcon("plus.circle.fill", color: accentColor)
                    Text("Add Custom Mode")
                        .foregroundStyle(.primary)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
            }
        } header: {
            Label("Vision Modes", systemImage: "eye.circle")
                .textCase(nil)
                .font(.subheadline.weight(.semibold))
        } footer: {
            Text("Modes guide visual answers. Toggle built-in modes to show or hide them from the quick selector.")
        }
    }

    // MARK: - Camera Source

    private var cameraSection: some View {
        Section {
            Picker("Source", selection: $activeFrameSource) {
                ForEach(FrameSourceType.allCases) { source in
                    Label(source.rawValue, systemImage: source.icon)
                        .tag(source)
                }
            }
            .pickerStyle(.segmented)
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))

            HStack(spacing: 14) {
                settingIcon("camera.badge.ellipsis", color: .purple)
                Text("Status")
                Spacer()
                HStack(spacing: 6) {
                    Circle()
                        .fill(frameStatusDotColor)
                        .frame(width: 8, height: 8)
                    Text(frameSourceStatus.label)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 14) {
                    settingIcon("timer", color: .purple)
                    Text("Frame Interval")
                    Spacer()
                    Text("\(config.videoFrameInterval, specifier: "%.1f")s")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Slider(value: $config.videoFrameInterval, in: 0.5...5.0, step: 0.5)
                    .tint(accentColor)
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 14) {
                    settingIcon("photo.badge.checkmark", color: .purple)
                    Text("JPEG Quality")
                    Spacer()
                    Text("\(Int(config.videoJPEGQuality * 100))%")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Slider(value: $config.videoJPEGQuality, in: 0.1...1.0, step: 0.1)
                    .tint(accentColor)
            }
        } header: {
            Label("Camera Source", systemImage: "camera")
                .textCase(nil)
                .font(.subheadline.weight(.semibold))
        } footer: {
            Text("Choose between the iPhone camera or Meta Ray-Ban glasses for the video feed. Adjust capture rate and quality to balance performance.")
        }
    }

    // MARK: - Ray-Ban Section

    private var rayBanSection: some View {
        Section {
            // Device row
            HStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(accentColor.opacity(0.15))
                        .frame(width: 36, height: 36)
                    Image(systemName: "eyeglasses")
                        .font(.system(size: 18))
                        .foregroundStyle(accentColor)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(rayBanManager.glassesName)
                        .font(.body)
                    if activeFrameSource == .rayBan {
                        Text("Stream: \(frameSourceStatus.label)")
                            .font(.caption)
                            .foregroundStyle(frameSourceStatus.isConnected ? .green : accentColor)
                    }
                }

                Spacer()

                if rayBanManager.hasActiveDevice {
                    HStack(spacing: 4) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                        Text("Paired")
                            .font(.caption)
                            .foregroundStyle(.green)
                    }
                }
            }
            .padding(.vertical, 2)

            // Registration status
            HStack(spacing: 14) {
                settingIcon("person.badge.key", color: .mint)
                Text("Registration")
                Spacer()
                Text(rayBanManager.isRegistered ? "Registered" : "Not Registered")
                    .font(.subheadline)
                    .foregroundStyle(rayBanManager.isRegistered ? .green : accentColor)
            }

            if case .error(let message) = rayBanManager.connectionStatus {
                Text(message).foregroundStyle(.red)
            }
            if activeFrameSource == .rayBan && rayBanManager.isRegistered {
                LabeledContent("Bluetooth access", value: rayBanManager.bluetoothAccess)
                LabeledContent("iOS accessory", value: rayBanManager.accessoryStatus)
                LabeledContent("Meta SDK", value: "1.0.1")
                LabeledContent("Meta devices", value: String(rayBanManager.deviceCount))
                if rayBanManager.bluetoothAccess == "Denied" {
                    Button("Open iPhone app settings") {
                        UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!)
                    }
                }
                LabeledContent("Meta link", value: rayBanManager.metaLink)
                LabeledContent("Camera", value: rayBanManager.streamDetail)
                LabeledContent("Frames received", value: String(rayBanManager.frameCount))
                Picker("Resolution", selection: Binding(
                    get: { rayBanManager.quality },
                    set: { rayBanManager.selectQuality($0) }
                )) {
                    ForEach(RayBanManager.Quality.allCases, id: \.self) { level in
                        Text(level.rawValue).tag(level)
                    }
                }
                LabeledContent("Received frame", value: rayBanManager.frameSize)
                Button("Retry glasses camera") {
                    rayBanManager.retry()
                }
            }

            if rayBanManager.isRegistered && !rayBanManager.isRunning {
                Button("Disconnect VisionClaude from Meta AI", role: .destructive) {
                    confirmUnlink = true
                }
                .confirmationDialog("Disconnect VisionClaude only?", isPresented: $confirmUnlink, titleVisibility: .visible) {
                    Button("Disconnect app", role: .destructive) {
                        Task { await rayBanManager.unlinkApp() }
                    }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("Your glasses stay paired. After disconnecting, tap Connect Glasses via Meta AI to authorize VisionClaude again.")
                }
            }

            // Connect button
            if !rayBanManager.isRegistered {
                Button {
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    onConnectGlasses()
                } label: {
                    HStack(spacing: 14) {
                        settingIcon("link.circle.fill", color: accentColor)
                        Text("Connect Glasses via Meta AI")
                            .foregroundStyle(.primary)
                        Spacer()
                        Image(systemName: "arrow.up.right.square")
                            .font(.subheadline)
                            .foregroundStyle(.tertiary)
                    }
                }
            }

            // Setup instructions
            Button {
                showRayBanInstructions = true
            } label: {
                HStack(spacing: 14) {
                    settingIcon("book.closed.fill", color: .indigo)
                    Text("Setup Instructions")
                        .foregroundStyle(.primary)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
            }
        } header: {
            Label("Meta Ray-Ban Glasses", systemImage: "eyeglasses")
                .textCase(nil)
                .font(.subheadline.weight(.semibold))
        } footer: {
            if activeFrameSource == .rayBan && !frameSourceStatus.isConnected {
                if !rayBanManager.isRegistered {
                    Text("Tap 'Connect Glasses via Meta AI' to register. This will open the Meta AI app for approval.")
                } else {
                    Text("Registered but stream not active. Make sure glasses are powered on with hinges open, and Developer Mode is enabled.")
                }
            } else {
                Text("Pair your Meta Ray-Ban smart glasses to use their camera as a live video source.")
            }
        }
    }

    // MARK: - Voice Section

    private var voiceSection: some View {
        Section {
            HStack(spacing: 14) {
                settingIcon("ear", color: .green)
                Toggle("Wake phrase “Hey Jarvis”", isOn: $wakeWordEnabled)
            }

            HStack(spacing: 14) {
                settingIcon("waveform.badge.minus", color: .green)
                Toggle("Noise filtering", isOn: $noiseFilterEnabled)
            }

            if noiseFilterEnabled {
                Button {
                    NoiseFilter.showMicModePicker()
                } label: {
                    HStack(spacing: 14) {
                        settingIcon("person.wave.2", color: .green)
                        Text("Mic Mode")
                            .foregroundStyle(.primary)
                        Spacer()
                        Text(micModeName)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                    micModeName = NoiseFilter.micModeName
                }
            }

            voiceIDRows

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 14) {
                    settingIcon("waveform", color: .green)
                    Text("Pause Threshold")
                    Spacer()
                    Text("\(config.speechPauseThreshold, specifier: "%.1f")s")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Slider(value: $config.speechPauseThreshold, in: 0.5...3.0, step: 0.5)
                    .tint(accentColor)
            }

            HStack(spacing: 14) {
                settingIcon("speaker.wave.3.fill", color: .green)
                Text("TTS Provider")
                Spacer()
                Text(selection == .grok || config.elevenLabsAPIKey.isEmpty ? "Apple (Basic)" : "ElevenLabs")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(.fill.tertiary, in: Capsule())
            }
        } header: {
            Label("Voice & Speech", systemImage: "mic.circle")
                .textCase(nil)
                .font(.subheadline.weight(.semibold))
        } footer: {
            Text("Voice ID learns your voice from 3 sentences and ignores requests from anyone else. It runs only on this phone; your voiceprint never leaves it. If it ignores you, choose Relaxed or re-record with your glasses on. Noise filtering removes background noise and echo. For crowded places, set Mic Mode to Voice Isolation (it works once the mic has been on; changes apply after you reconnect). With the wake phrase on, only what you say after “Hey Jarvis” is sent. Follow-ups within 10 seconds of a reply need no wake phrase. Pause threshold controls how long VisionClaude waits after you stop speaking before sending.")
        }
    }

    // MARK: - Voice ID

    @ViewBuilder
    private var voiceIDRows: some View {
        if voiceID.isEnrolled {
            HStack(spacing: 14) {
                settingIcon("person.crop.circle.badge.checkmark", color: .green)
                Toggle("Voice ID (only my voice)", isOn: $voiceIDEnabled)
            }
            if voiceIDEnabled {
                HStack(spacing: 14) {
                    settingIcon("slider.horizontal.3", color: .green)
                    Picker("Strictness", selection: $voiceIDSensitivity) {
                        ForEach(VoiceID.Sensitivity.allCases) { Text($0.rawValue).tag($0.rawValue) }
                    }
                }
                if let score = voiceID.lastScore, let ok = voiceID.lastAccepted {
                    HStack(spacing: 14) {
                        settingIcon(ok ? "checkmark.seal" : "xmark.seal", color: ok ? .green : .orange)
                        Text("Last request")
                        Spacer()
                        Text("\(ok ? "You" : "Not you") · \(Int(score * 100))% match")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                }
            }
            Button("Re-record My Voice") { showVoiceSetup = true }
                .sheet(isPresented: $showVoiceSetup) { VoiceIDSetupView() }
            Button("Forget My Voice", role: .destructive) { confirmForgetVoice = true }
                .confirmationDialog("Delete your voiceprint from this phone?", isPresented: $confirmForgetVoice, titleVisibility: .visible) {
                    Button("Forget My Voice", role: .destructive) { voiceID.forget() }
                }
        } else {
            Button {
                showVoiceSetup = true
            } label: {
                HStack(spacing: 14) {
                    settingIcon("person.crop.circle.badge.plus", color: .green)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Set Up Voice ID").foregroundStyle(.primary)
                        Text("Only respond to your voice").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .sheet(isPresented: $showVoiceSetup) { VoiceIDSetupView() }
        }
    }

    // MARK: - ElevenLabs Section

    private var elevenLabsSection: some View {
        Section {
            HStack(spacing: 14) {
                settingIcon("key.fill", color: .cyan)
                Text("API Key")
                Spacer()
                SecureField("ElevenLabs API key", text: $config.elevenLabsAPIKey)
                    .multilineTextAlignment(.trailing)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }

            if !config.elevenLabsAPIKey.isEmpty {
                let selectedVoice = ElevenLabsVoice.voice(for: config.elevenLabsVoiceId)

                // Voice picker (Navigation-style for better UX)
                Picker(selection: $config.elevenLabsVoiceId) {
                    ForEach(ElevenLabsVoice.allVoices) { voice in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(voice.name)
                                    .font(.body)
                                Text(voice.description)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .tag(voice.id)
                    }
                } label: {
                    HStack(spacing: 14) {
                        settingIcon("person.wave.2.fill", color: .cyan)
                        Text("Voice")
                        Spacer()
                        Text(selectedVoice.name)
                            .foregroundStyle(.secondary)
                    }
                }
                .onChange(of: config.elevenLabsVoiceId) { _, newValue in
                    let voice = ElevenLabsVoice.voice(for: newValue)
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    print("[Settings] Voice changed to: \(voice.name)")
                }
            }
        } header: {
            Label("ElevenLabs TTS", systemImage: "waveform.circle")
                .textCase(nil)
                .font(.subheadline.weight(.semibold))
        } footer: {
            Text("Add an ElevenLabs API key to unlock premium text-to-speech voices with natural intonation.")
        }
    }

    // MARK: - Helpers

    private func settingIcon(_ name: String, color: Color) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(color.opacity(0.15))
                .frame(width: 30, height: 30)
            Image(systemName: name)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(color)
        }
    }

    private var frameStatusDotColor: Color {
        switch frameSourceStatus {
        case .connected: return .green
        case .connecting: return .yellow
        case .error: return .red
        default: return .gray
        }
    }

    private func testConnection() {
        isTesting = true
        testResult = nil

        Task {
            do {
                let bridge = ClaudeBridge(config: config)
                let health = try await bridge.checkHealth()
                testResult = "OK (\(health.status))"
                UINotificationFeedbackGenerator().notificationOccurred(.success)
            } catch {
                testResult = "Failed"
                UINotificationFeedbackGenerator().notificationOccurred(.error)
            }
            isTesting = false
        }
    }
}

// MARK: - Add Custom Mode Sheet

struct AddCustomModeView: View {
    @ObservedObject var modeManager: ModeManager
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var selectedIcon = "star.fill"
    @State private var selectedColor = "#E87B35"
    @State private var systemPrompt = ""
    @State private var quickActionsText = ""

    private let accentColor = Color(red: 232/255, green: 123/255, blue: 53/255)

    // Grid of common SF Symbols for the icon picker
    private let iconOptions: [String] = [
        "star.fill", "heart.fill", "flame.fill", "leaf.fill",
        "hammer.fill", "paintbrush.fill", "wrench.fill", "scissors",
        "cart.fill", "bag.fill", "creditcard.fill", "house.fill",
        "building.2.fill", "car.fill", "airplane", "bus.fill",
        "cross.case.fill", "stethoscope", "pill.fill", "syringe.fill",
        "book.fill", "graduationcap.fill", "pencil", "ruler.fill",
        "music.note", "film.fill", "camera.fill", "photo.fill",
        "gamecontroller.fill", "sportscourt.fill", "figure.walk", "dumbbell.fill",
        "cup.and.saucer.fill", "fork.knife", "wineglass.fill", "birthday.cake.fill",
        "pawprint.fill", "globe", "map.fill", "location.fill",
        "magnifyingglass", "lightbulb.fill", "antenna.radiowaves.left.and.right", "wifi",
        "lock.fill", "key.fill", "shield.fill", "checkmark.seal.fill",
        "chart.bar.fill", "chart.pie.fill", "function", "number"
    ]

    // Preset colors for the color picker
    private let colorOptions: [String] = [
        "#E87B35", "#EF4444", "#F59E0B", "#EAB308",
        "#22C55E", "#06B6D4", "#3B82F6", "#6366F1",
        "#A855F7", "#EC4899", "#F43F5E", "#84CC16"
    ]

    var body: some View {
        NavigationStack {
            Form {
                // Name
                Section("Mode Name") {
                    TextField("e.g. Chef, Gardener, Tutor", text: $name)
                }

                // Icon
                Section("Icon") {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 8), spacing: 8) {
                        ForEach(iconOptions, id: \.self) { icon in
                            Button {
                                selectedIcon = icon
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            } label: {
                                Image(systemName: icon)
                                    .font(.system(size: 16, weight: .medium))
                                    .foregroundStyle(selectedIcon == icon ? .white : .primary)
                                    .frame(width: 36, height: 36)
                                    .background(
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .fill(selectedIcon == icon ? previewColor : Color(.systemGray5))
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                // Color
                Section("Color") {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 6), spacing: 8) {
                        ForEach(colorOptions, id: \.self) { hex in
                            let color = hexToColor(hex)
                            Button {
                                selectedColor = hex
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            } label: {
                                ZStack {
                                    Circle()
                                        .fill(color)
                                        .frame(width: 36, height: 36)
                                    if selectedColor == hex {
                                        Circle()
                                            .strokeBorder(.white, lineWidth: 2.5)
                                            .frame(width: 36, height: 36)
                                        Image(systemName: "checkmark")
                                            .font(.system(size: 12, weight: .bold))
                                            .foregroundStyle(.white)
                                    }
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                // System Prompt
                Section {
                    TextEditor(text: $systemPrompt)
                        .frame(minHeight: 100)
                        .font(.body)
                } header: {
                    Text("System Prompt")
                } footer: {
                    Text("Instructions for visual answers in this mode. Be specific about the expertise and response style you want.")
                }

                // Quick Actions
                Section {
                    TextField("What is this?, Check condition, Read label", text: $quickActionsText)
                } header: {
                    Text("Quick Actions (comma-separated)")
                } footer: {
                    Text("Suggested voice commands shown when this mode is selected.")
                }

                // Preview
                Section("Preview") {
                    HStack(spacing: 12) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(previewColor.opacity(0.15))
                                .frame(width: 40, height: 40)
                            Image(systemName: selectedIcon)
                                .font(.system(size: 20, weight: .medium))
                                .foregroundStyle(previewColor)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(name.isEmpty ? "Untitled Mode" : name)
                                .font(.headline)
                            Text(systemPrompt.isEmpty ? "No system prompt" : String(systemPrompt.prefix(50)) + "...")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
            }
            .navigationTitle("New Custom Mode")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Save") {
                        saveMode()
                    }
                    .fontWeight(.semibold)
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || systemPrompt.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
    }

    private var previewColor: Color {
        hexToColor(selectedColor)
    }

    private func hexToColor(_ hex: String) -> Color {
        let cleaned = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        guard cleaned.count == 6, let value = UInt64(cleaned, radix: 16) else { return .orange }
        let r = Double((value >> 16) & 0xFF) / 255.0
        let g = Double((value >> 8) & 0xFF) / 255.0
        let b = Double(value & 0xFF) / 255.0
        return Color(red: r, green: g, blue: b)
    }

    private func saveMode() {
        let actions = quickActionsText
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        modeManager.addCustomMode(
            name: name.trimmingCharacters(in: .whitespaces),
            icon: selectedIcon,
            color: selectedColor,
            prompt: systemPrompt.trimmingCharacters(in: .whitespaces),
            quickActions: actions
        )

        UINotificationFeedbackGenerator().notificationOccurred(.success)
        dismiss()
    }
}

// MARK: - Ray-Ban Setup Instructions Sheet

struct RayBanInstructionsView: View {
    @Environment(\.dismiss) private var dismiss
    private let accentColor = Color(red: 232/255, green: 123/255, blue: 53/255)

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    // Header
                    HStack(spacing: 16) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .fill(accentColor.opacity(0.15))
                                .frame(width: 56, height: 56)
                            Image(systemName: "eyeglasses")
                                .font(.system(size: 28))
                                .foregroundStyle(accentColor)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Meta Ray-Ban Setup")
                                .font(.title2.bold())
                            Text("Developer Mode Configuration")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.bottom, 4)

                    Divider()

                    // Prerequisites
                    sectionHeader("Prerequisites", icon: "checkmark.circle")
                    bulletPoint("Meta Ray-Ban Smart Glasses or Ray-Ban Display glasses")
                    bulletPoint("Meta AI app installed on this iPhone")
                    bulletPoint("Glasses paired and connected via Meta AI app")
                    linkButton("Download Meta AI App", url: "https://apps.apple.com/app/meta-ai/id1662457680")

                    Divider()

                    // Step-by-step
                    sectionHeader("Step 1: Pair Your Glasses", icon: "wave.3.right")
                    stepView(1, "Open the Meta AI app on your iPhone")
                    stepView(2, "Sign in with your Meta account")
                    stepView(3, "Follow the in-app pairing flow to connect your glasses via Bluetooth")
                    stepView(4, "Make sure glasses are fully updated (Meta AI app will prompt if needed)")

                    Divider()

                    sectionHeader("Step 2: Enable Developer Mode", icon: "wrench.and.screwdriver")
                    stepView(5, "In the Meta AI app, go to:\nSettings → Your glasses → Developer Mode")
                    stepView(6, "Toggle Developer Mode ON")
                    stepView(7, "Restart your glasses:\n• Hold the button for 15 seconds to power off\n• Press the button to power back on")

                    Divider()

                    sectionHeader("Step 3: Connect in VisionClaude", icon: "eyeglasses")
                    stepView(8, "Return to VisionClaude")
                    stepView(9, "Go to Settings → Camera Source → select Meta Ray-Ban")
                    stepView(10, "Tap \"Connect\" — VisionClaude will register with Meta AI")
                    stepView(11, "You may be redirected to the Meta AI app to approve the connection — tap Allow")
                    stepView(12, "Once connected, the camera feed from your glasses will appear in VisionClaude")

                    Divider()

                    sectionHeader("Troubleshooting", icon: "questionmark.circle")
                    bulletPoint("No device found: Make sure glasses are powered on with hinges open")
                    bulletPoint("Stream won't start: Check Developer Mode is ON in Meta AI app")
                    bulletPoint("Glasses need update: Open Meta AI app and follow update prompts")
                    bulletPoint("Connection lost: Close and reopen VisionClaude, or restart glasses")
                    linkButton("DAT Developer Docs", url: "https://wearables.developer.meta.com/docs/develop/")
                    linkButton("Community Forum", url: "https://github.com/facebook/meta-wearables-dat-ios/discussions")

                    Spacer(minLength: 40)
                }
                .padding(20)
            }
            .navigationTitle("Ray-Ban Setup")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .fontWeight(.semibold)
                }
            }
        }
    }

    private func sectionHeader(_ title: String, icon: String) -> some View {
        Label(title, systemImage: icon)
            .font(.headline)
            .foregroundStyle(accentColor)
    }

    private func bulletPoint(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "circle.fill")
                .font(.system(size: 5))
                .foregroundStyle(accentColor)
                .padding(.top, 7)
            Text(text)
                .font(.body)
        }
        .padding(.leading, 4)
    }

    private func stepView(_ number: Int, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 14) {
            ZStack {
                Circle()
                    .fill(accentColor)
                    .frame(width: 28, height: 28)
                Text("\(number)")
                    .font(.caption.bold())
                    .foregroundStyle(.white)
            }
            Text(text)
                .font(.body)
        }
        .padding(.leading, 4)
    }

    private func linkButton(_ title: String, url: String) -> some View {
        Link(destination: URL(string: url)!) {
            HStack(spacing: 6) {
                Image(systemName: "arrow.up.right.square")
                Text(title)
            }
            .font(.subheadline)
            .foregroundStyle(accentColor)
        }
        .padding(.leading, 18)
    }
}
