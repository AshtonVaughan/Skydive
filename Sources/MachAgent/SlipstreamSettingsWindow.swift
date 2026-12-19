import AppKit
import AVFoundation
import MachCore
import Speech
import SwiftUI

/// Keep one window, and only the currently visible pane. Closing the window
/// tears down its refresh tasks and discards any unsaved secure field.
@MainActor
final class SlipstreamSettingsWindow: NSWindowController, NSWindowDelegate, NSToolbarDelegate {
    private enum Pane: String, CaseIterable {
        case permissions = "Permissions"
        case controls = "Controls"
        case memory = "Memory"
        case skills = "Skills"
        case models = "Models"

        var identifier: NSToolbarItem.Identifier { .init(rawValue) }
        var symbol: String {
            switch self {
            case .permissions: "hand.raised"
            case .controls: "slider.horizontal.3"
            case .memory: "text.bubble"
            case .skills: "sparkles"
            case .models: "cpu"
            }
        }

        var height: CGFloat {
            switch self {
            case .permissions: 492
            case .controls: 640
            case .memory: 358
            case .skills: 540
            case .models: 600
            }
        }
    }

    var onClose: (() -> Void)?
    private let forceLocalOnly: Bool
    private let store: AppSettingsStore
    private let helper: HoloHelper
    private let memoryStore: MemoryStore?
    private let skillEngine: SkillEngine?
    private let resetMemory: @MainActor () async throws -> Void
    private var selected: Pane = .permissions
    private var skillsViewModel: MemorySkillsViewModel?

    init(store: AppSettingsStore, helper: HoloHelper, memoryStore: MemoryStore? = nil,
         skillEngine: SkillEngine? = nil, forceLocalOnly: Bool = false,
         resetMemory: @escaping @MainActor () async throws -> Void) {
        self.forceLocalOnly = forceLocalOnly
        self.store = store
        self.helper = helper
        self.memoryStore = memoryStore
        self.skillEngine = skillEngine
        self.resetMemory = resetMemory
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 604, height: Pane.permissions.height),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: true)
        super.init(window: window)
        window.title = "Slipstream Settings"
        window.minSize = CGSize(width: 540, height: 320)
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.tabbingMode = .disallowed
        window.sharingType = ScreenCapturePipeline.preferredWindowSharingType
        window.delegate = self
        let toolbar = NSToolbar(identifier: "Slipstream.Settings")
        toolbar.delegate = self
        toolbar.displayMode = .iconAndLabel
        toolbar.allowsDisplayModeCustomization = false
        window.toolbarStyle = .preference
        window.toolbar = toolbar
        toolbar.selectedItemIdentifier = selected.identifier
        window.center()
    }

    required init?(coder: NSCoder) { nil }

    func present() {
        guard let window else { return }
        if !window.isVisible || window.contentView == nil { loadPane() }
        if window.isMiniaturized { window.deminiaturize(nil) }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        ScreenCapturePipeline.overlayWindowsDidChange()
    }

    func windowWillClose(_ notification: Notification) {
        window?.contentView = nil
        skillsViewModel = nil
        ScreenCapturePipeline.overlayWindowsDidChange()
        onClose?()
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        Pane.allCases.map(\.identifier)
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbarSelectableItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        guard let pane = Pane(rawValue: identifier.rawValue) else { return nil }
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.label = pane.rawValue
        item.image = NSImage(systemSymbolName: pane.symbol, accessibilityDescription: pane.rawValue)
        item.target = self
        item.action = #selector(selectPane(_:))
        return item
    }

    @objc private func selectPane(_ sender: NSToolbarItem) {
        guard let pane = Pane(rawValue: sender.itemIdentifier.rawValue), pane != selected else { return }
        selected = pane
        loadPane()
    }

    private func loadPane() {
        guard let window else { return }
        if selected == .skills {
            skillsViewModel = makeSkillsViewModel()
        } else {
            skillsViewModel = nil
        }
        let host = NSHostingView(rootView: contents)
        host.sizingOptions = []
        var frame = window.frame
        let contentWidth = max(604, frame.width)
        let height = window.frameRect(forContentRect: CGRect(x: 0, y: 0, width: contentWidth, height: selected.height)).height
        frame.origin.y = frame.maxY - height
        frame.size.height = height
        window.contentView = host
        window.setFrame(window.constrainFrameRect(frame, to: window.screen), display: true,
                        animate: window.isVisible && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }

    @ViewBuilder private var contents: some View {
        switch selected {
        case .permissions: PermissionSettings()
        case .controls: ControlSettings(store: store, forceLocalOnly: forceLocalOnly)
        case .memory: MemorySettings(store: store, reset: resetMemory)
        case .skills: MemorySkillsSettingsView(viewModel: skillsViewModel ?? makeSkillsViewModel())
        case .models: ModelSettings(store: store, helper: helper)
        }
    }

    private func makeSkillsViewModel() -> MemorySkillsViewModel {
        let entries = (memoryStore?.standing.allEntries() ?? []).map { entry in
            SettingsMemoryItem(id: entry.key, scope: SettingsMemoryItem.Scope(rawValue: entry.scope) ?? .rule,
                               key: entry.key, value: entry.value)
        }
        let learned = (skillEngine?.learnedPlaybooks() ?? []).map { book in
            SettingsSkillItem(id: book.id, name: book.name, summary: book.entrypoints.first ?? "",
                              successCount: book.successCount, failureCount: book.failureCount)
        }
        let callbacks = MemorySkillsSettingsCallbacks(
            onAddInstruction: { [weak self] item in
                _ = self?.memoryStore?.remember(scope: item.scope.rawValue, key: item.key, value: item.value)
            },
            onDeleteInstruction: { [weak self] key in
                _ = self?.memoryStore?.forget(key: key)
            },
            onDeleteSkill: { [weak self] id in
                try? self?.skillEngine?.deleteLearned(id: id)
            },
            onResetAllAsync: { [weak self] in
                guard let self else { return }
                try await self.resetMemory()
            },
            onToggleChanged: { [weak self] toggle, enabled in
                guard let self else { return }
                switch toggle {
                case .ambientTimeline: self.store.settings.ambientTimelineEnabled = enabled
                case .readOnlyNativeTools: self.store.settings.readOnlyNativeToolsEnabled = enabled
                case .autoSkillDistillation: self.store.settings.autoSkillDistillationEnabled = enabled
                }
            }
        )
        return MemorySkillsViewModel(
            instructions: entries, learnedSkills: learned,
            builtInSkillCount: BuiltInSkills.all.count,
            ambientTimelineEnabled: store.settings.ambientTimelineEnabled,
            readOnlyNativeToolsEnabled: store.settings.readOnlyNativeToolsEnabled,
            autoSkillDistillationEnabled: store.settings.autoSkillDistillationEnabled,
            callbacks: callbacks
        )
    }
}

private struct SettingStatus: View {
    let text: String
    let granted: Bool

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .foregroundStyle(granted ? Color.green : .orange)
                .accessibilityHidden(true)
            Text(text).foregroundStyle(.secondary)
        }
        .font(.callout)
        .fixedSize()
    }
}

private struct PermissionSettings: View {
    private enum Permission: String, CaseIterable {
        case screen = "Screen Recording"
        case access = "Accessibility"
        case input = "Input Monitoring"
        case microphone = "Microphone"
        case speech = "Speech Recognition"

        var pane: String {
            switch self {
            case .screen: "ScreenCapture"
            case .access: "Accessibility"
            case .input: "ListenEvent"
            case .microphone: "Microphone"
            case .speech: "SpeechRecognition"
            }
        }

        var symbol: String {
            switch self {
            case .screen: "display"
            case .access: "accessibility"
            case .input: "keyboard"
            case .microphone: "mic"
            case .speech: "waveform"
            }
        }

        var accessState: AccessState {
            switch self {
            case .screen: return CGPreflightScreenCaptureAccess() ? .allowed : .missing
            case .access: return AXIsProcessTrusted() ? .allowed : .missing
            case .input: return CGPreflightListenEventAccess() ? .allowed : .missing
            case .microphone:
                switch AVCaptureDevice.authorizationStatus(for: .audio) {
                case .authorized: return .allowed
                case .notDetermined: return .requestable
                default: return .missing
                }
            case .speech:
                switch SFSpeechRecognizer.authorizationStatus() {
                case .authorized: return .allowed
                case .notDetermined: return .requestable
                default: return .missing
                }
            }
        }
    }

    private enum AccessState: String {
        case allowed = "Allowed"
        case missing = "Not allowed"
        case requestable = "Not requested"
    }

    @State private var states = Self.currentPermissions()
    @State private var dictationAvailable = Self.checkDictationAvailable()
    @State private var nativeSpeechStatus = SpeechEngine.supportsNativeSpeechAnalyzer ? "checking" : "unsupported"
    @State private var downloadingModel = false
    @State private var requesting = false
    @State private var issue: String?

    private static func currentPermissions() -> [Permission: AccessState] {
        Dictionary(uniqueKeysWithValues: Permission.allCases.map { ($0, $0.accessState) })
    }

    private static func checkDictationAvailable() -> Bool {
        SFSpeechRecognizer()?.isAvailable == true
    }

    var body: some View {
        Form {
            Section {
                permission(.screen)
                permission(.access)
                permission(.input)
            } header: {
                Text("Desktop control")
            } footer: {
                Text("Slipstream uses Screen Recording to see controls, Accessibility to act, and Input Monitoring for instant takeover.")
            }

            Section {
                permission(.microphone)
                permission(.speech)
                if states[.speech] == .allowed {
                    if nativeSpeechStatus == "installed" {
                        HStack(spacing: 12) {
                            Image(systemName: "cpu")
                                .frame(width: 20)
                                .foregroundStyle(.green)
                                .accessibilityHidden(true)
                            Text("On-Device Speech")
                            Spacer()
                            SettingStatus(text: "On-device ready", granted: true)
                        }
                        .frame(minHeight: 30)
                    } else if nativeSpeechStatus == "downloading" || downloadingModel {
                        HStack(spacing: 12) {
                            ProgressView()
                                .controlSize(.small)
                                .frame(width: 20)
                            Text("Downloading on-device speech model…")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                            Spacer()
                            if !dictationAvailable {
                                Button("Open Keyboard Settings", action: openKeyboardSettings)
                            }
                        }
                        .frame(minHeight: 30)
                    } else if !dictationAvailable && nativeSpeechStatus != "checking" {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 12) {
                                Image(systemName: nativeSpeechStatus == "supported" ? "arrow.down.circle" : "keyboard")
                                    .frame(width: 20)
                                    .foregroundStyle(.orange)
                                    .accessibilityHidden(true)
                                SettingStatus(
                                    text: nativeSpeechStatus == "supported"
                                        ? "On-device model not installed (or enable Dictation)"
                                        : "Enable Dictation in Keyboard Settings",
                                    granted: false
                                )
                                Spacer()
                            }
                            HStack(spacing: 8) {
                                Spacer()
                                if nativeSpeechStatus == "supported" {
                                    Button("Download On-Device Model", action: downloadNativeModel)
                                        .disabled(downloadingModel)
                                }
                                Button("Open Keyboard Settings", action: openKeyboardSettings)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
            } header: {
                Text("Voice input")
            } footer: {
                Text("Voice commands are recognized on this Mac. You can always type instead.")
            }
            if let issue { Text(issue).foregroundStyle(.red) }
        }
        .formStyle(.grouped)
        .task {
            while !Task.isCancelled {
                refresh()
                await refreshNativeSpeech()
                try? await Task.sleep(for: .seconds(2))
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refresh()
            Task { await refreshNativeSpeech() }
        }
    }

    private func refresh() {
        let latest = Self.currentPermissions()
        if latest != states { states = latest }
        let available = Self.checkDictationAvailable()
        if available != dictationAvailable { dictationAvailable = available }
    }

    private func refreshNativeSpeech() async {
        let status = await SpeechEngine.nativeSpeechStatus()
        if status != nativeSpeechStatus { nativeSpeechStatus = status }
    }

    private func downloadNativeModel() {
        guard !downloadingModel else { return }
        issue = nil
        downloadingModel = true
        Task {
            defer { downloadingModel = false }
            do {
                _ = try await SpeechEngine.installNativeSpeechModel()
                await refreshNativeSpeech()
                refresh()
            } catch {
                issue = error.localizedDescription
                await refreshNativeSpeech()
            }
        }
    }

    private func openKeyboardSettings() {
        issue = nil
        let urls = [
            "x-apple.systempreferences:com.apple.Keyboard-Settings.extension",
            "x-apple.systempreferences:com.apple.preference.keyboard"
        ].compactMap(URL.init(string:))
        if !urls.contains(where: { NSWorkspace.shared.open($0) }) {
            issue = "Open Keyboard in System Settings and turn on Dictation."
        }
    }

    private func permission(_ item: Permission) -> some View {
        let state = states[item] ?? .missing
        return HStack(spacing: 12) {
            Image(systemName: item.symbol).frame(width: 20).foregroundStyle(Color.accentColor)
                .accessibilityHidden(true)
            Text(item.rawValue)
            Spacer()
            SettingStatus(text: state.rawValue, granted: state == .allowed)
            Button {
                issue = nil
                if state == .requestable {
                    request(item)
                } else {
                    if state != .allowed {
                        switch item {
                        case .screen: _ = CGRequestScreenCaptureAccess()
                        case .access:
                            let opts = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
                            _ = AXIsProcessTrustedWithOptions(opts)
                        case .input: _ = CGRequestListenEventAccess()
                        default: break
                        }
                    }
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_" + item.pane),
                       !NSWorkspace.shared.open(url) {
                        issue = "Open Privacy & Security in System Settings to manage access."
                    }
                }
            } label: {
                Text(state == .requestable ? "Request" : "Open Settings…").frame(width: 108)
            }
            .accessibilityLabel("\(state == .requestable ? "Request" : "Manage") \(item.rawValue) access")
            .disabled(requesting)
        }
        .frame(minHeight: 30)
    }

    private func request(_ item: Permission) {
        let key = item == .speech ? "NSSpeechRecognitionUsageDescription" : "NSMicrophoneUsageDescription"
        guard let usage = Bundle.main.object(forInfoDictionaryKey: key) as? String,
              !usage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            issue = "Open Slipstream.app to request \(item.rawValue) access."
            return
        }
        requesting = true
        Task {
            if item == .speech {
                _ = await withCheckedContinuation { continuation in
                    SFSpeechRecognizer.requestAuthorization { @Sendable status in
                        continuation.resume(returning: status)
                    }
                }
            } else {
                _ = await AVCaptureDevice.requestAccess(for: .audio)
            }
            requesting = false
            refresh()
        }
    }
}

private struct ControlSettings: View {
    @ObservedObject var store: AppSettingsStore
    let forceLocalOnly: Bool
    private var localRequired: Bool { forceLocalOnly || store.settings.mode == .observe }
    private var offline: Bool { localRequired || store.settings.localOnly }
    private var hasLocalLoopbackPlanner: Bool {
        store.settings.mode != .observe &&
            store.settings.provider.isLocalLoopback(customBaseURL: store.settings.customBaseURL)
    }

    private var activePreset: ProviderPreset {
        ProviderRegistry.preset(for: store.settings.provider)
    }

    private var hint: String {
        switch store.settings.mode {
        case .control: "Run a single instruction at a time."
        case .collaborate: "Work together and confirm sensitive actions."
        case .teach: "Show instructions and highlights while you do the work."
        case .observe: "Watch for changes locally with no cloud calls or input."
        case .execute: "Run a sequence of actions and check the results."
        case .background: "Background AX — acts on unfocused windows with 0 px cursor theft and no focus steal."
        }
    }

    var body: some View {
        Form {
            Section("Operating mode") {
                VStack(alignment: .leading, spacing: 8) {
                    Picker("Operating mode", selection: $store.settings.mode) {
                        ForEach(OperatingMode.allCases, id: \.self) { mode in Text(mode.rawValue).tag(mode) }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(maxWidth: .infinity)
                    Text(hint).font(.callout).foregroundStyle(.secondary)
                }
            }
            Section {
                Picker("Model speed", selection: $store.settings.modelSpeed) {
                    ForEach(ModelSpeed.allCases, id: \.self) { speed in Text(speed.rawValue).tag(speed) }
                }
                .pickerStyle(.segmented)
                .disabled(offline && !hasLocalLoopbackPlanner)
                .help("Fast answers directly. Deep gives \(activePreset.displayName) more time to think.")
                Picker("Cursor speed", selection: $store.settings.cursorSpeed) {
                    ForEach(CursorSpeed.allCases, id: \.self) { speed in
                        Text("\(speed.rawValue.capitalized) · \(Int((speed.glideDuration * 1000).rounded())) ms").tag(speed)
                    }
                }
                Toggle("Spoken replies", isOn: $store.settings.voiceRepliesEnabled)
                    .help("Speak short replies aloud using a local macOS voice when the microphone is off.")
                Toggle("Adaptive Voice Endpointing (280–480 ms)", isOn: $store.settings.adaptiveVoiceEndpointing)
                    .help("Dynamically tightens silence detection between 280 ms and 480 ms based on phrasing completeness.")
                Toggle("Keep Focus in Slipstream", isOn: $store.settings.keepFocus)
                    .help("Return the insertion point to the capsule after each task.")
                Toggle("Local-Only Mode", isOn: localRequired ? .constant(true) : $store.settings.localOnly)
                    .disabled(localRequired)
            } footer: {
                Text(offline
                     ? (hasLocalLoopbackPlanner
                        ? "Local-Only Mode active. Planning runs 100% locally via \(activePreset.displayName) — zero bytes leave your Mac."
                        : "Cloud requests are off. Slipstream uses local controls and on-device recognition.")
                     : activePreset.privacyDisclosure)
            }
            .toggleStyle(.switch)
            Section("Practice sandbox") {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Interactive practice")
                        Text("Try instant local commands and review permissions without an API key.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Try Practice Sandbox…") {
                        OnboardingPracticeWindowController.shared.show(settingsStore: store)
                    }
                }
            }
            Section("Keyboard shortcuts") {
                shortcut("Toggle capsule", "⌃Space")
                shortcut("Toggle voice", "⌃⌥D")
                shortcut("Hard stop", "Esc ×2")
            }
            if let error = store.saveError { Text(error).foregroundStyle(.red) }
        }
        .formStyle(.grouped)
    }

    private func shortcut(_ label: String, _ shortcut: String) -> some View {
        LabeledContent(label) {
            Text(shortcut).font(.callout.weight(.medium)).foregroundStyle(.primary)
                .padding(.vertical, 2).padding(.horizontal, 7)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 5))
        }
    }
}

private struct MemorySettings: View {
    @ObservedObject var store: AppSettingsStore
    let reset: @MainActor () async throws -> Void
    @State private var confirmingReset = false
    @State private var resetting = false
    @State private var result: String?

    var body: some View {
        Form {
            Section {
                TextEditor(text: $store.settings.customInstructions)
                    .scrollContentBackground(.hidden)
                    .frame(height: 112)
                    .overlay(alignment: .topLeading) {
                        if store.settings.customInstructions.isEmpty {
                            Text("For example, prefer keyboard shortcuts when available.")
                                .foregroundStyle(.tertiary)
                                .padding(.leading, 5)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                    }
                    .accessibilityLabel("Custom instructions")
            } header: {
                Text("Custom instructions")
            } footer: {
                Text("These preferences accompany requests to \(ProviderRegistry.preset(for: store.settings.provider).displayName). Leave out passwords and private keys.")
            }
            Section("Memory") {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(result ?? "Session, memory & learned skills")
                        Text("Clears conversation history, standing instructions, experience cache, and learned playbooks. Settings stay the same.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Reset Memory", role: .destructive) {
                        confirmingReset = true
                    }
                    .disabled(resetting)
                }
            }
            if let error = store.saveError { Text(error).foregroundStyle(.red) }
        }
        .formStyle(.grouped)
        .confirmationDialog("Reset all memory and learned skills?", isPresented: $confirmingReset) {
            Button("Reset Memory", role: .destructive) {
                resetting = true
                result = nil
                Task {
                    defer { resetting = false }
                    do {
                        try await reset()
                        result = "Memory cleared ✓"
                    } catch {
                        result = error.localizedDescription
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Conversation history, standing instructions, experience cache, and learned playbooks will be removed. Settings stay the same.")
        }
    }
}

private struct ModelSettings: View {
    @ObservedObject var store: AppSettingsStore
    @ObservedObject var helper: HoloHelper
    @State private var configured: Bool?
    @State private var needsResave = false
    @State private var saving = false
    @State private var key = ""
    @State private var issue: String?
    @State private var showEndpointOverrides = false
    @State private var loopbackStatus: (text: String, online: Bool)?

    private var preset: ProviderPreset {
        ProviderRegistry.preset(for: store.settings.provider)
    }

    private var isLocalLoopback: Bool {
        store.settings.provider.isLocalLoopback(customBaseURL: store.settings.customBaseURL)
    }

    private var showsDirectEndpointFields: Bool {
        store.settings.provider == .localMLX || store.settings.provider == .ollama || store.settings.provider == .custom
    }

    private var hasOverrides: Bool {
        !store.settings.customBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
            !store.settings.customModelName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var loopbackTaskID: String {
        "\(store.settings.provider.rawValue)|\(store.settings.customBaseURL)"
    }

    var body: some View {
        Form {
            Section {
                Picker("Provider", selection: $store.settings.provider) {
                    ForEach(ProviderRegistry.allPresets, id: \.id) { item in
                        Text(item.displayName).tag(item.id)
                    }
                }

                if preset.requiresAPIKey || store.settings.provider == .custom {
                    LabeledContent(preset.requiresAPIKey ? "API key" : "API key (optional)") {
                        if let configured {
                            SettingStatus(
                                text: configured
                                    ? "Configured in Keychain"
                                    : (needsResave
                                        ? "Re-save key for Slipstream.app"
                                        : (preset.requiresAPIKey ? "Not set" : "Optional — not set")),
                                granted: configured || !preset.requiresAPIKey
                            )
                        } else {
                            Text("Checking…")
                        }
                    }
                    HStack(spacing: 10) {
                        KeyEntry(
                            text: $key,
                            placeholder: configured == true
                                ? "Enter a replacement key"
                                : (preset.requiresAPIKey ? "Enter \(preset.displayName) API key" : "Optional Bearer token"),
                            accessibilityLabel: "\(preset.displayName) API key",
                            onSubmit: save
                        )
                        .disabled(saving)
                        Button("Save", action: save)
                            .disabled(saving || key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        if configured == true || needsResave {
                            Button("Clear", role: .destructive, action: clearKey)
                                .disabled(saving)
                        }
                    }
                } else {
                    LabeledContent("API key") {
                        SettingStatus(text: "Not required (100% local)", granted: true)
                    }
                }

                if isLocalLoopback {
                    LabeledContent("Loopback status") {
                        if let status = loopbackStatus {
                            SettingStatus(text: status.text, granted: status.online)
                        } else {
                            Text("Checking…")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                if showsDirectEndpointFields {
                    endpointFields
                } else {
                    DisclosureGroup("Endpoint & model override", isExpanded: $showEndpointOverrides) {
                        endpointFields
                    }
                }

                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: isLocalLoopback ? "lock.shield.fill" : "hand.raised.square.fill")
                        .foregroundStyle(isLocalLoopback ? Color.green : Color.secondary)
                        .padding(.top, 2)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("What leaves your Mac")
                            .font(.callout.weight(.semibold))
                        Text(preset.privacyDisclosure)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.vertical, 4)

                if let issue { Text(issue).foregroundStyle(.red) }
            } header: {
                Text("Model Provider")
            } footer: {
                Text("Local MLX (Apple Silicon) and Ollama run 100% locally with zero API keys. Optional cloud keys are stored only in your macOS Keychain (\(preset.keychainAccount)).")
            }

            Section {
                HStack {
                    Text("Holo-3.1-0.8B MLX 8-bit")
                    Spacer()
                    if helper.status.hasPrefix("Online") || helper.status == "Offline" {
                        SettingStatus(text: helper.status, granted: helper.status.hasPrefix("Online"))
                    } else {
                        Text(helper.status).font(.callout).foregroundStyle(.secondary)
                    }
                    if store.settings.mode != .observe && (helper.canStart || helper.canRestart) {
                        Button(helper.canRestart ? "Restart" : "Start") { helper.startOrRestart() }
                    }
                }
            } header: {
                Text("Local grounding model")
            } footer: {
                Text("Holo uses the GPU on this Mac to locate controls in a window.")
            }
        }
        .formStyle(.grouped)
        .onChange(of: store.settings.provider) { _, _ in
            key = ""
            issue = nil
            configured = nil
            needsResave = false
            if hasOverrides && !showsDirectEndpointFields {
                showEndpointOverrides = true
            }
        }
        .task(id: store.settings.provider) {
            if hasOverrides && !showsDirectEndpointFields {
                showEndpointOverrides = true
            }
            let provider = store.settings.provider
            let (available, unreadable) = await Task.detached(priority: .utility) {
                (DeepSeekKeychain.isConfigured(provider: provider),
                 DeepSeekKeychain.hasUnreadableEntry(provider: provider))
            }.value
            if !Task.isCancelled && !saving && store.settings.provider == provider {
                configured = available
                needsResave = unreadable
            }
        }
        .task(id: store.settings.mode) {
            guard store.settings.mode != .observe else { return }
            while !Task.isCancelled {
                helper.refresh()
                try? await Task.sleep(for: .seconds(4))
            }
        }
        .task(id: loopbackTaskID) {
            loopbackStatus = nil
            let provider = store.settings.provider
            let customBase = store.settings.customBaseURL
            guard provider.isLocalLoopback(customBaseURL: customBase) else { return }
            while !Task.isCancelled {
                let latest = await Self.probeLoopbackStatus(provider: provider, customBaseURL: customBase)
                if !Task.isCancelled {
                    loopbackStatus = latest
                }
                try? await Task.sleep(for: .seconds(4))
            }
        }
    }

    private static func probeLoopbackStatus(
        provider: ModelProviderID,
        customBaseURL: String
    ) async -> (text: String, online: Bool) {
        guard let baseURL = ProviderRegistry.resolvedBaseURL(for: provider, customBaseURL: customBaseURL),
              ProviderRegistry.isLoopbackURL(baseURL) else {
            return ("Not loopback", false)
        }
        let hostPort: String = {
            let host = baseURL.host ?? "127.0.0.1"
            if let port = baseURL.port { return "\(host):\(port)" }
            return host
        }()
        let probeURL: URL
        switch provider {
        case .localMLX:
            var comps = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)
            comps?.path = "/health"
            probeURL = comps?.url ?? LocalBrainHelper.defaultEndpoint.appending(path: "health")
        case .ollama:
            var comps = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)
            comps?.path = "/api/tags"
            probeURL = comps?.url ?? URL(string: "http://127.0.0.1:11434/api/tags")!
        default:
            probeURL = baseURL.appending(path: "models")
        }
        guard ProviderRegistry.isLoopbackURL(probeURL) else {
            return ("Not loopback", false)
        }
        var request = URLRequest(url: probeURL)
        request.timeoutInterval = 1.0
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 1.0
        cfg.timeoutIntervalForResource = 1.5
        cfg.connectionProxyDictionary = [:]
        let session = URLSession(configuration: cfg)
        defer { session.finishTasksAndInvalidate() }
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                return ("Offline · \(hostPort)", false)
            }
            if provider == .localMLX,
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let ready = obj["ready"] as? Bool, !ready {
                return ("Warming up · \(hostPort)", false)
            }
            return ("Online · \(hostPort)", true)
        } catch {
            return ("Offline · \(hostPort)", false)
        }
    }

    @ViewBuilder
    private var endpointFields: some View {
        LabeledContent("Base URL") {
            TextField(
                "",
                text: $store.settings.customBaseURL,
                prompt: Text(preset.defaultBaseURL.isEmpty ? "https://api.example.com/v1" : preset.defaultBaseURL)
            )
            .textFieldStyle(.roundedBorder)
            .accessibilityLabel("Base URL")
        }
        LabeledContent("Model ID") {
            TextField(
                "",
                text: $store.settings.customModelName,
                prompt: Text(preset.defaultFastModel.isEmpty ? "model-id" : preset.defaultFastModel)
            )
            .textFieldStyle(.roundedBorder)
            .accessibilityLabel("Model ID")
        }
        if hasOverrides {
            HStack {
                Spacer()
                Button("Reset to Preset Defaults") {
                    store.settings.customBaseURL = ""
                    store.settings.customModelName = ""
                }
                .controlSize(.small)
            }
        }
    }

    private func save() {
        let secret = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !saving, !secret.isEmpty else { return }
        let provider = store.settings.provider
        saving = true
        issue = nil
        key = ""
        Task {
            defer { saving = false }
            do {
                try await Task.detached(priority: .userInitiated) {
                    try DeepSeekKeychain.save(secret, provider: provider)
                }.value
                if store.settings.provider == provider {
                    configured = true
                    needsResave = false
                }
            } catch {
                if store.settings.provider == provider {
                    issue = error.localizedDescription
                }
            }
        }
    }

    private func clearKey() {
        guard !saving else { return }
        let provider = store.settings.provider
        saving = true
        issue = nil
        key = ""
        Task {
            defer { saving = false }
            do {
                try await Task.detached(priority: .userInitiated) {
                    try DeepSeekKeychain.delete(provider: provider)
                }.value
                if store.settings.provider == provider {
                    configured = false
                    needsResave = false
                }
            } catch {
                if store.settings.provider == provider {
                    issue = error.localizedDescription
                }
            }
        }
    }
}

private struct KeyEntry: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    var accessibilityLabel: String = "API key"
    var onSubmit: () -> Void = {}

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var value: Binding<String>
        var onSubmit: () -> Void
        init(_ value: Binding<String>, onSubmit: @escaping () -> Void) {
            self.value = value
            self.onSubmit = onSubmit
        }

        func controlTextDidChange(_ notification: Notification) {
            if let field = notification.object as? NSSecureTextField { value.wrappedValue = field.stringValue }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                onSubmit()
                return true
            }
            return false
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator($text, onSubmit: onSubmit) }

    func makeNSView(context: Context) -> NSSecureTextField {
        let field = NSSecureTextField()
        field.setAccessibilityLabel(accessibilityLabel)
        field.delegate = context.coordinator
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateNSView(_ field: NSSecureTextField, context: Context) {
        context.coordinator.onSubmit = onSubmit
        field.setAccessibilityLabel(accessibilityLabel)
        field.placeholderString = placeholder
        field.isEnabled = context.environment.isEnabled
        if field.stringValue != text { field.stringValue = text }
    }
}
