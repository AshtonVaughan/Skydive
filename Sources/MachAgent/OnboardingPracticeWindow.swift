import AppKit
import ApplicationServices
import AVFoundation
import MachCore
import MachShared
import Speech
import SwiftUI

/// First-run onboarding & zero-key interactive practice window for Slipstream.
/// Lets users experience local command execution in milliseconds without any API key,
/// review macOS permissions without ever trapping setup, and pick their intelligence/privacy tier.
@MainActor
package final class OnboardingPracticeWindowController: NSObject, NSWindowDelegate {
    package static let shared = OnboardingPracticeWindowController()

    private var window: NSWindow?
    private var onComplete: (() -> Void)?

    private override init() {
        super.init()
    }

    package func show(settingsStore: AppSettingsStore, onComplete: (() -> Void)? = nil) {
        self.onComplete = onComplete

        if let existing = window {
            existing.contentView = makeHostingView(settingsStore: settingsStore)
            if existing.isMiniaturized { existing.deminiaturize(nil) }
            NSApp.activate()
            existing.makeKeyAndOrderFront(nil)
            ScreenCapturePipeline.overlayWindowsDidChange()
            return
        }

        let created = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 700, height: 600),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        created.title = "Welcome to Slipstream"
        created.isReleasedWhenClosed = false
        created.isRestorable = false
        created.tabbingMode = .disallowed
        created.sharingType = ScreenCapturePipeline.preferredWindowSharingType
        created.delegate = self
        created.contentView = makeHostingView(settingsStore: settingsStore)
        created.center()
        window = created

        NSApp.activate()
        created.makeKeyAndOrderFront(nil)
        ScreenCapturePipeline.overlayWindowsDidChange()
    }

    private func makeHostingView(settingsStore: AppSettingsStore) -> NSHostingView<OnboardingPracticeRootView> {
        let root = OnboardingPracticeRootView(settingsStore: settingsStore) { [weak self] in
            self?.finishOnboarding(settingsStore: settingsStore)
        }
        let host = NSHostingView(rootView: root)
        host.sizingOptions = []
        return host
    }

    private func finishOnboarding(settingsStore: AppSettingsStore) {
        settingsStore.settings.completedOnboarding = true
        let completion = onComplete
        onComplete = nil
        window?.close()
        completion?()
    }

    package func windowWillClose(_ notification: Notification) {
        window?.contentView = nil
        window = nil
        onComplete = nil
        ScreenCapturePipeline.overlayWindowsDidChange()
    }
}

// MARK: - Root Wizard View

private enum OnboardingStep: Int, CaseIterable, Identifiable {
    case practice = 0
    case permissions = 1
    case intelligence = 2

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .practice: "Try It Now"
        case .permissions: "Permissions"
        case .intelligence: "Intelligence & Privacy"
        }
    }

    var badgeNumber: String { "\(rawValue + 1)" }
}

private struct OnboardingPracticeRootView: View {
    @ObservedObject var settingsStore: AppSettingsStore
    let onLaunch: () -> Void

    @State private var step: OnboardingStep = .practice
    @State private var selectedTier: IntelligenceTier
    @State private var localProvider: ModelProviderID
    @State private var byokProvider: ModelProviderID
    @State private var apiKeyDraft = ""
    @State private var keyConfigured = false
    @State private var savingKey = false
    @State private var keyStatusMessage: String?
    @State private var keyErrorMessage: String?

    init(settingsStore: AppSettingsStore, onLaunch: @escaping () -> Void) {
        self.settingsStore = settingsStore
        self.onLaunch = onLaunch

        let settings = settingsStore.settings
        if settings.localOnly || settings.provider == .localMLX || settings.provider == .ollama {
            _selectedTier = State(initialValue: .localOnly)
            _localProvider = State(initialValue: settings.provider == .ollama ? .ollama : .localMLX)
            _byokProvider = State(initialValue: .openai)
        } else if [.openai, .anthropic, .openrouter, .deepseek].contains(settings.provider) {
            _selectedTier = State(initialValue: .byok)
            _localProvider = State(initialValue: .localMLX)
            _byokProvider = State(initialValue: settings.provider)
        } else {
            _selectedTier = State(initialValue: .localOnly)
            _localProvider = State(initialValue: .localMLX)
            _byokProvider = State(initialValue: .openai)
        }
    }

    private var activeProvider: ModelProviderID {
        switch selectedTier {
        case .localOnly: localProvider
        case .byok: byokProvider
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()

            Group {
                switch step {
                case .practice:
                    PracticeDeckStepView()
                case .permissions:
                    PermissionsStepView()
                case .intelligence:
                    IntelligencePrivacyStepView(
                        settingsStore: settingsStore,
                        selectedTier: $selectedTier,
                        localProvider: $localProvider,
                        byokProvider: $byokProvider,
                        apiKeyDraft: $apiKeyDraft,
                        keyConfigured: $keyConfigured,
                        savingKey: $savingKey,
                        keyStatusMessage: $keyStatusMessage,
                        keyErrorMessage: $keyErrorMessage
                    )
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()
            footer
        }
        .frame(width: 700, height: 600)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [Color.accentColor, Color.cyan],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .frame(width: 38, height: 38)
                    Image(systemName: "wind")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(.white)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("Slipstream")
                        .font(.title3.weight(.semibold))
                    Text("Local-first macOS desktop steering — try it safely before granting anything.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            HStack(spacing: 8) {
                ForEach(OnboardingStep.allCases) { item in
                    let isCurrent = item == step
                    let isDone = item.rawValue < step.rawValue
                    Button {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            step = item
                        }
                    } label: {
                        HStack(spacing: 7) {
                            ZStack {
                                Circle()
                                    .fill(isCurrent ? Color.accentColor : (isDone ? Color.green : Color.secondary.opacity(0.2)))
                                    .frame(width: 20, height: 20)
                                if isDone {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 10, weight: .bold))
                                        .foregroundStyle(.white)
                                } else {
                                    Text(item.badgeNumber)
                                        .font(.caption2.weight(.bold))
                                        .foregroundStyle(isCurrent ? .white : .secondary)
                                }
                            }
                            Text(item.title)
                                .font(.callout.weight(isCurrent ? .semibold : .regular))
                                .foregroundStyle(isCurrent ? .primary : .secondary)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(
                            Capsule()
                                .fill(isCurrent ? Color.accentColor.opacity(0.12) : Color.secondary.opacity(0.06))
                        )
                        .overlay(
                            Capsule()
                                .strokeBorder(isCurrent ? Color.accentColor.opacity(0.45) : Color.clear, lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                }
                Spacer()
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 16)
    }

    private var footer: some View {
        HStack {
            if step != .practice {
                Button("Back") {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        if let prev = OnboardingStep(rawValue: step.rawValue - 1) {
                            step = prev
                        }
                    }
                }
                .controlSize(.large)
            } else {
                Label("Offline sandbox · 0 bytes sent", systemImage: "lock.shield")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if step != .intelligence {
                Button("Continue") {
                    if let next = OnboardingStep(rawValue: step.rawValue + 1) {
                        step = next
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            } else {
                Button(savingKey ? "Saving Key…" : "Launch Slipstream") {
                    commitAndLaunch()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(savingKey)
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 14)
    }

    private func commitAndLaunch() {
        applyTierSelection()
        let trimmedKey = apiKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let provider = activeProvider
        let requiresKey = selectedTier != .localOnly && ProviderRegistry.preset(for: provider).requiresAPIKey

        if requiresKey && !trimmedKey.isEmpty {
            savingKey = true
            keyErrorMessage = nil
            Task {
                do {
                    try await Task.detached(priority: .userInitiated) {
                        try DeepSeekKeychain.save(trimmedKey, provider: provider)
                    }.value
                    apiKeyDraft = ""
                    keyConfigured = true
                    savingKey = false
                    onLaunch()
                } catch {
                    savingKey = false
                    keyErrorMessage = error.localizedDescription
                }
            }
        } else {
            onLaunch()
        }
    }

    private func applyTierSelection() {
        switch selectedTier {
        case .localOnly:
            settingsStore.settings.provider = localProvider
            settingsStore.settings.localOnly = true
        case .byok:
            settingsStore.settings.provider = byokProvider
            settingsStore.settings.localOnly = false
        }
    }
}

// MARK: - Step 1: Zero-Key Interactive Practice Deck

private enum PracticeControlID: String, CaseIterable, Identifiable {
    case saveDraft = "Save Draft"
    case exportPDF = "Export PDF"
    case archiveNote = "Archive Note"
    case shareLink = "Share Link"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .saveDraft: "square.and.arrow.down"
        case .exportPDF: "doc.richtext"
        case .archiveNote: "archivebox"
        case .shareLink: "link"
        }
    }

    var subtitle: String {
        switch self {
        case .saveDraft: "Store local revision"
        case .exportPDF: "Render print-ready PDF"
        case .archiveNote: "Move to archive folder"
        case .shareLink: "Copy read-only link"
        }
    }

    var activeBadge: String {
        switch self {
        case .saveDraft: "Saved ✓"
        case .exportPDF: "Exported ✓"
        case .archiveNote: "Archived ✓"
        case .shareLink: "Copied ✓"
        }
    }

    var keywords: [String] {
        switch self {
        case .saveDraft: ["save", "draft"]
        case .exportPDF: ["export", "pdf"]
        case .archiveNote: ["archive", "note"]
        case .shareLink: ["share", "link"]
        }
    }

    /// Paired neighbor for `"the other one"` target swaps.
    var alternate: PracticeControlID {
        switch self {
        case .saveDraft: .exportPDF
        case .exportPDF: .saveDraft
        case .archiveNote: .shareLink
        case .shareLink: .archiveNote
        }
    }
}

private struct PracticeDeckStepView: View {
    @State private var commandText = ""
    @State private var highlighted: PracticeControlID? = nil
    @State private var previousTarget: PracticeControlID? = nil
    @State private var toggledControls: Set<PracticeControlID> = []
    @State private var glowPulse = false
    @State private var lastStatus = "Click a quick-try pill or type a command below to test local steering."
    @State private var lastLatencyMs: Double? = nil
    @State private var wasStopped = false

    private let quickPills = [
        "highlight Export PDF",
        "actually, the other one",
        "click Save Draft",
        "stop"
    ]

    private let columns = [
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12)
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Try It Right Now — Zero API Key, Zero Risk")
                        .font(.headline)
                    Text("Every command below executes 100% locally against this mock document toolbar. Watch how Slipstream highlights, swaps targets, toggles controls, and halts on command.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }

                // Mock native macOS app toolbar deck
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        HStack(spacing: 6) {
                            Circle().fill(Color.red.opacity(0.75)).frame(width: 9, height: 9)
                            Circle().fill(Color.yellow.opacity(0.75)).frame(width: 9, height: 9)
                            Circle().fill(Color.green.opacity(0.75)).frame(width: 9, height: 9)
                        }
                        Text("Practice Sandbox — Quarterly Notes.md")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                        Spacer()
                        if let highlighted {
                            Label("Targeted: \(highlighted.rawValue)", systemImage: "scope")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Color.accentColor)
                        } else if wasStopped {
                            Label("Halted", systemImage: "hand.raised.fill")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.orange)
                        } else {
                            Text("Ready")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                    }

                    LazyVGrid(columns: columns, spacing: 12) {
                        ForEach(PracticeControlID.allCases) { control in
                            practiceCard(for: control)
                        }
                    }
                }
                .padding(16)
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(Color(nsColor: .controlBackgroundColor))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
                )

                // Inline command input + quick-try pills
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        Image(systemName: "terminal")
                            .foregroundStyle(.secondary)
                        TextField("Try “highlight Export PDF”, “click Save Draft”, or “stop”…", text: $commandText)
                            .textFieldStyle(.plain)
                            .font(.body)
                            .onSubmit {
                                execute(commandText)
                            }
                        Button("Run") {
                            execute(commandText)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(commandText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Color(nsColor: .textBackgroundColor))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.14), lineWidth: 1)
                    )

                    HStack(spacing: 8) {
                        ForEach(quickPills, id: \.self) { pill in
                            Button {
                                commandText = pill
                                execute(pill)
                            } label: {
                                Text(pill)
                                    .font(.caption.weight(.medium))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(
                                        Capsule()
                                            .fill(pill == "stop" ? Color.orange.opacity(0.14) : Color.accentColor.opacity(0.12))
                                    )
                                    .foregroundStyle(pill == "stop" ? Color.orange : Color.accentColor)
                            }
                            .buttonStyle(.plain)
                        }
                        Spacer()
                    }
                }

                // Live local latency + status bar
                HStack(spacing: 10) {
                    Image(systemName: wasStopped ? "stop.circle.fill" : "bolt.circle.fill")
                        .foregroundStyle(wasStopped ? .orange : .green)
                    Text(lastStatus)
                        .font(.callout)
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                    Spacer()
                    if let ms = lastLatencyMs {
                        Text(String(format: "%.2f ms", ms))
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(Capsule().fill(Color.green.opacity(0.14)))
                            .foregroundStyle(.green)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.secondary.opacity(0.07))
                )
            }
            .padding(24)
        }
    }

    private func practiceCard(for control: PracticeControlID) -> some View {
        let isHighlighted = highlighted == control
        let isToggled = toggledControls.contains(control)

        return Button {
            execute("click \(control.rawValue)")
        } label: {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(
                            isHighlighted
                                ? Color.accentColor.opacity(0.22)
                                : (isToggled ? Color.green.opacity(0.16) : Color.secondary.opacity(0.1))
                        )
                        .frame(width: 36, height: 36)
                    Image(systemName: control.icon)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(isHighlighted ? Color.accentColor : (isToggled ? .green : .primary))
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(control.rawValue)
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text(isToggled ? control.activeBadge : control.subtitle)
                        .font(.caption)
                        .foregroundStyle(isToggled ? .green : .secondary)
                }

                Spacer(minLength: 4)

                if isToggled {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(Color(nsColor: .windowBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(
                        isHighlighted ? Color.accentColor : (isToggled ? Color.green.opacity(0.5) : Color.primary.opacity(0.1)),
                        lineWidth: isHighlighted ? 2.5 : 1
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .stroke(Color.accentColor.opacity(isHighlighted ? (glowPulse ? 0.5 : 0.2) : 0), lineWidth: 3)
                    .padding(-3)
                    .allowsHitTesting(false)
            )
            .shadow(
                color: isHighlighted ? Color.accentColor.opacity(glowPulse ? 0.55 : 0.3) : .clear,
                radius: isHighlighted ? (glowPulse ? 14 : 7) : 0
            )
            .scaleEffect(isHighlighted ? 1.018 : 1.0)
            .animation(.spring(response: 0.24, dampingFraction: 0.72), value: isHighlighted)
            .animation(
                isHighlighted ? .easeInOut(duration: 0.75).repeatForever(autoreverses: true) : .easeOut(duration: 0.15),
                value: glowPulse
            )
        }
        .buttonStyle(.plain)
    }

    private func execute(_ rawInput: String) {
        let startNs = MachClock.nowNanos()
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let lower = trimmed.lowercased()
        let classifier = VoiceSteeringClassifier()
        let intent = classifier.classifyFinal(trimmed, expectingClarification: false)

        // 1. Stop / cancel
        if intent == .hardStop || lower == "stop" || lower == "cancel" || lower == "clear" {
            withAnimation(.easeOut(duration: 0.16)) {
                highlighted = nil
                glowPulse = false
                wasStopped = true
            }
            lastLatencyMs = max(0.01, MachClock.elapsedMs(since: startNs))
            lastStatus = "Stopped cleanly — highlight ring and active command cancelled."
            return
        }

        // 2. Relative swap ("actually, the other one", "the other one", "next one")
        if case .relativeAdjustment = intent {
            let nextTarget: PracticeControlID
            if let current = highlighted {
                previousTarget = current
                nextTarget = current.alternate
            } else if let prev = previousTarget {
                nextTarget = prev.alternate
            } else {
                nextTarget = .saveDraft
            }
            withAnimation(.spring(response: 0.25, dampingFraction: 0.72)) {
                highlighted = nextTarget
                glowPulse = true
                wasStopped = false
            }
            lastLatencyMs = max(0.01, MachClock.elapsedMs(since: startNs))
            lastStatus = "Swapped target locally → highlighted “\(nextTarget.rawValue)”."
            return
        }

        // 3. Click / toggle control
        let matchedControl = matchControl(in: lower)
        if lower.hasPrefix("click") || lower.hasPrefix("press") || lower.hasPrefix("tap") || lower.hasPrefix("toggle") {
            let target = matchedControl ?? highlighted
            if let target {
                if toggledControls.contains(target) {
                    toggledControls.remove(target)
                } else {
                    toggledControls.insert(target)
                }
                withAnimation(.spring(response: 0.25, dampingFraction: 0.72)) {
                    previousTarget = highlighted
                    highlighted = target
                    glowPulse = true
                    wasStopped = false
                }
                let stateWord = toggledControls.contains(target) ? target.activeBadge : "Reset"
                lastLatencyMs = max(0.01, MachClock.elapsedMs(since: startNs))
                lastStatus = "Clicked “\(target.rawValue)” → \(stateWord)."
            } else {
                lastLatencyMs = max(0.01, MachClock.elapsedMs(since: startNs))
                lastStatus = "Specify a control to click (e.g. “click Save Draft”)."
            }
            return
        }

        // 4. Highlight / direct control mention
        if let target = matchedControl {
            withAnimation(.spring(response: 0.25, dampingFraction: 0.72)) {
                previousTarget = highlighted
                highlighted = target
                glowPulse = true
                wasStopped = false
            }
            lastLatencyMs = max(0.01, MachClock.elapsedMs(since: startNs))
            lastStatus = "Highlighted “\(target.rawValue)” locally with glowing target ring."
            return
        }

        lastLatencyMs = max(0.01, MachClock.elapsedMs(since: startNs))
        wasStopped = false
        lastStatus = "Try “highlight Export PDF”, “actually, the other one”, “click Save Draft”, or “stop”."
    }

    private func matchControl(in lower: String) -> PracticeControlID? {
        if let exact = PracticeControlID.allCases.first(where: { lower.contains($0.rawValue.lowercased()) }) {
            return exact
        }
        return PracticeControlID.allCases.first { control in
            control.keywords.contains(where: { lower.contains($0) })
        }
    }
}

// MARK: - Step 2: Non-Trapping macOS Permissions

private struct PermissionsStepView: View {
    private enum PermissionRow: String, CaseIterable, Identifiable {
        case screenRecording = "Screen Recording"
        case accessibility = "Accessibility"
        case microphone = "Microphone"
        case speechRecognition = "Speech Recognition"

        var id: String { rawValue }

        var symbol: String {
            switch self {
            case .screenRecording: "display"
            case .accessibility: "accessibility"
            case .microphone: "mic"
            case .speechRecognition: "waveform"
            }
        }

        var detail: String {
            switch self {
            case .screenRecording: "Lets Slipstream see windows and run local OCR."
            case .accessibility: "Lets Slipstream read UI controls and perform background AX clicks."
            case .microphone: "Optional — enables hands-free voice steering."
            case .speechRecognition: "Optional — runs on-device speech recognition."
            }
        }

        var pane: String {
            switch self {
            case .screenRecording: "ScreenCapture"
            case .accessibility: "Accessibility"
            case .microphone: "Microphone"
            case .speechRecognition: "SpeechRecognition"
            }
        }

        var status: Status {
            switch self {
            case .screenRecording:
                return CGPreflightScreenCaptureAccess() ? .granted : .notGranted
            case .accessibility:
                return AXIsProcessTrusted() ? .granted : .notGranted
            case .microphone:
                switch AVCaptureDevice.authorizationStatus(for: .audio) {
                case .authorized: return .granted
                case .notDetermined: return .notRequested
                default: return .notGranted
                }
            case .speechRecognition:
                switch SFSpeechRecognizer.authorizationStatus() {
                case .authorized: return .granted
                case .notDetermined: return .notRequested
                default: return .notGranted
                }
            }
        }
    }

    private enum Status: Equatable {
        case granted
        case notRequested
        case notGranted

        var label: String {
            switch self {
            case .granted: "Granted"
            case .notRequested: "Not Requested"
            case .notGranted: "Not Granted"
            }
        }

        var color: Color {
            switch self {
            case .granted: .green
            case .notRequested: .secondary
            case .notGranted: .orange
            }
        }
    }

    @State private var statuses: [PermissionRow: Status] = Self.snapshot()
    @State private var requesting = false
    @State private var notice: String?

    private static func snapshot() -> [PermissionRow: Status] {
        Dictionary(uniqueKeysWithValues: PermissionRow.allCases.map { ($0, $0.status) })
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("macOS Permissions (Optional to Defer)")
                            .font(.headline)
                        Text("Grant permissions now for live desktop steering, or skip any of them and enable later in Settings. Onboarding never traps you.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        refresh()
                    } label: {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }
                    .controlSize(.small)
                }

                VStack(spacing: 10) {
                    ForEach(PermissionRow.allCases) { row in
                        permissionCard(row)
                    }
                }

                if let notice {
                    HStack(spacing: 8) {
                        Image(systemName: "info.circle.fill")
                            .foregroundStyle(.orange)
                        Text(notice)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(Color.orange.opacity(0.08))
                    )
                }

                HStack(spacing: 8) {
                    Image(systemName: "checkmark.shield")
                        .foregroundStyle(.green)
                    Text("You can continue right now even if every permission is deferred. Slipstream always works in preview and text mode.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.top, 2)
            }
            .padding(24)
        }
        .task {
            while !Task.isCancelled {
                refresh()
                try? await Task.sleep(for: .seconds(2))
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refresh()
        }
    }

    private func permissionCard(_ row: PermissionRow) -> some View {
        let state = statuses[row] ?? .notGranted
        return HStack(spacing: 12) {
            Image(systemName: row.symbol)
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(Color.accentColor)
                .frame(width: 28, height: 28)
                .background(Color.accentColor.opacity(0.1), in: RoundedRectangle(cornerRadius: 7, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text(row.rawValue)
                    .font(.callout.weight(.semibold))
                Text(row.detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            HStack(spacing: 5) {
                Image(systemName: state == .granted ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                    .foregroundStyle(state.color)
                Text(state.label)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(state == .granted ? .green : .secondary)
            }
            .fixedSize()

            Button(state == .notRequested ? "Request" : "System Settings") {
                handleAction(for: row, state: state)
            }
            .controlSize(.small)
            .frame(minWidth: 112)
            .disabled(requesting)
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    private func refresh() {
        let latest = Self.snapshot()
        if latest != statuses {
            statuses = latest
        }
    }

    private func handleAction(for row: PermissionRow, state: Status) {
        notice = nil
        if state == .notRequested && (row == .microphone || row == .speechRecognition) {
            let key = row == .speechRecognition ? "NSSpeechRecognitionUsageDescription" : "NSMicrophoneUsageDescription"
            guard let usage = Bundle.main.object(forInfoDictionaryKey: key) as? String,
                  !usage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                openSystemSettings(pane: row.pane)
                notice = "Launch Slipstream.app to trigger the \(row.rawValue) prompt, or enable it in System Settings."
                return
            }
            requesting = true
            Task {
                if row == .speechRecognition {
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
            return
        }

        if state != .granted {
            switch row {
            case .screenRecording:
                _ = CGRequestScreenCaptureAccess()
            case .accessibility:
                let opts = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
                _ = AXIsProcessTrustedWithOptions(opts)
            default:
                break
            }
        }
        openSystemSettings(pane: row.pane)
    }

    private func openSystemSettings(pane: String) {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_" + pane),
              NSWorkspace.shared.open(url) else {
            notice = "Open System Settings → Privacy & Security to manage access."
            return
        }
    }
}

// MARK: - Step 3: Intelligence & Privacy

private enum IntelligenceTier: String, CaseIterable, Identifiable {
    case localOnly
    case byok

    var id: String { rawValue }

    var title: String {
        switch self {
        case .localOnly: "100% Local on Apple Silicon (Recommended — Default)"
        case .byok: "Optional Cloud BYOK (OpenAI / Anthropic / OpenRouter / DeepSeek)"
        }
    }

    var subtitle: String {
        switch self {
        case .localOnly: "Local MLX Qwen3.5-9B-4bit or Ollama qwen3.5:9b · Zero bytes leave your Mac · $0 API bills."
        case .byok: "Opt in with your own cloud API key directly — zero proxy, stored only in macOS Keychain."
        }
    }

    var icon: String {
        switch self {
        case .localOnly: "lock.laptopcomputer"
        case .byok: "key.fill"
        }
    }
}

private struct IntelligencePrivacyStepView: View {
    @ObservedObject var settingsStore: AppSettingsStore
    @Binding var selectedTier: IntelligenceTier
    @Binding var localProvider: ModelProviderID
    @Binding var byokProvider: ModelProviderID
    @Binding var apiKeyDraft: String
    @Binding var keyConfigured: Bool
    @Binding var savingKey: Bool
    @Binding var keyStatusMessage: String?
    @Binding var keyErrorMessage: String?

    private let localChoices: [ModelProviderID] = [.localMLX, .ollama]
    private let byokChoices: [ModelProviderID] = [.openai, .anthropic, .openrouter, .deepseek]

    private var activeProvider: ModelProviderID {
        switch selectedTier {
        case .localOnly: localProvider
        case .byok: byokProvider
        }
    }

    private var activePreset: ProviderPreset {
        ProviderRegistry.preset(for: activeProvider)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Intelligence & Privacy")
                        .font(.headline)
                    Text("Slipstream defaults to 100% on-device Apple Silicon intelligence with zero cloud traffic and $0 API bills. Cloud BYOK is always optional.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }

                VStack(spacing: 8) {
                    ForEach(IntelligenceTier.allCases) { tier in
                        tierRow(tier)
                    }
                }

                if selectedTier == .localOnly {
                    HStack(spacing: 10) {
                        Text("Local Engine:")
                            .font(.callout.weight(.medium))
                        Picker("Local Engine", selection: $localProvider) {
                            ForEach(localChoices, id: \.self) { provider in
                                Text(provider == .localMLX ? "Local MLX (Qwen3.5-9B-4bit)" : "Ollama (qwen3.5:9b)")
                                    .tag(provider)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                    }
                    .padding(.top, 2)
                }

                if selectedTier == .byok {
                    HStack(spacing: 10) {
                        Text("BYOK Provider:")
                            .font(.callout.weight(.medium))
                        Picker("BYOK Provider", selection: $byokProvider) {
                            ForEach(byokChoices, id: \.self) { provider in
                                Text(ProviderRegistry.preset(for: provider).displayName).tag(provider)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                    }
                    .padding(.top, 2)
                }

                // Crisp "What leaves your Mac" privacy card from ProviderRegistry
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Label("What leaves your Mac", systemImage: selectedTier == .localOnly ? "checkmark.shield.fill" : "network")
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(selectedTier == .localOnly ? .green : Color.accentColor)
                        Spacer()
                        Text(selectedTier == .localOnly ? "100% On-Device · $0 API bills" : activePreset.displayName)
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(
                                Capsule().fill((selectedTier == .localOnly ? Color.green : Color.accentColor).opacity(0.14))
                            )
                            .foregroundStyle(selectedTier == .localOnly ? .green : Color.accentColor)
                    }

                    Text(activePreset.privacyDisclosure)
                        .font(.callout)
                        .foregroundStyle(.primary)

                    HStack(spacing: 14) {
                        let endpointText = ProviderRegistry.resolvedEndpoint(for: activeProvider)?.absoluteString ?? "Local only"
                        let modelText = ProviderRegistry.resolvedModel(for: activeProvider, speed: settingsStore.settings.modelSpeed)
                        Label(modelText.isEmpty ? "Default model" : modelText, systemImage: "cpu")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Label(endpointText, systemImage: "link")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill(Color(nsColor: .controlBackgroundColor))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .strokeBorder(
                            selectedTier == .localOnly ? Color.green.opacity(0.35) : Color.accentColor.opacity(0.3),
                            lineWidth: 1
                        )
                )

                // Optional quick API key entry saved via DeepSeekKeychain
                if selectedTier != .localOnly && activePreset.requiresAPIKey {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("Optional \(activePreset.displayName) API Key")
                                .font(.callout.weight(.medium))
                            Spacer()
                            if keyConfigured {
                                Label("Saved in Keychain", systemImage: "checkmark.circle.fill")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.green)
                            } else {
                                Text("Optional — can add later in Settings")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }

                        HStack(spacing: 8) {
                            OnboardingKeyEntry(
                                text: $apiKeyDraft,
                                placeholder: keyConfigured
                                    ? "Replace stored \(activePreset.environmentVariable)…"
                                    : "Paste \(activePreset.environmentVariable) (optional)",
                                onSubmit: saveKeyNow
                            )
                            .disabled(savingKey)

                            Button("Save Key", action: saveKeyNow)
                                .controlSize(.regular)
                                .disabled(savingKey || apiKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }

                        if let status = keyStatusMessage {
                            Text(status)
                                .font(.caption)
                                .foregroundStyle(.green)
                        }
                        if let error = keyErrorMessage {
                            Text(error)
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                    }
                    .padding(12)
                    .background(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .fill(Color(nsColor: .controlBackgroundColor))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
                    )
                }
            }
            .padding(24)
        }
        .task(id: activeProvider) {
            keyStatusMessage = nil
            keyErrorMessage = nil
            let provider = activeProvider
            let configured = await Task.detached(priority: .utility) {
                DeepSeekKeychain.isConfigured(provider: provider)
            }.value
            if !Task.isCancelled {
                keyConfigured = configured
            }
        }
    }

    private func tierRow(_ tier: IntelligenceTier) -> some View {
        let isSelected = selectedTier == tier
        return Button {
            selectedTier = tier
        } label: {
            HStack(spacing: 12) {
                Image(systemName: tier.icon)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                    .frame(width: 28, height: 28)
                    .background(
                        (isSelected ? Color.accentColor : Color.secondary).opacity(0.12),
                        in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                    )

                VStack(alignment: .leading, spacing: 2) {
                    Text(tier.title)
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text(tier.subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(isSelected ? Color.accentColor : .secondary)
            }
            .padding(11)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(isSelected ? Color.accentColor.opacity(0.08) : Color(nsColor: .controlBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(isSelected ? Color.accentColor.opacity(0.55) : Color.primary.opacity(0.08), lineWidth: isSelected ? 1.5 : 1)
            )
        }
        .buttonStyle(.plain)
    }

    private func saveKeyNow() {
        let secret = apiKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !savingKey, !secret.isEmpty else { return }
        let provider = activeProvider
        savingKey = true
        keyStatusMessage = nil
        keyErrorMessage = nil
        apiKeyDraft = ""
        Task {
            defer { savingKey = false }
            do {
                try await Task.detached(priority: .userInitiated) {
                    try DeepSeekKeychain.save(secret, provider: provider)
                }.value
                keyConfigured = true
                keyStatusMessage = "Saved \(ProviderRegistry.preset(for: provider).displayName) key to macOS Keychain."
            } catch {
                keyErrorMessage = error.localizedDescription
            }
        }
    }
}

private struct OnboardingKeyEntry: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    var onSubmit: () -> Void = {}

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var value: Binding<String>
        var onSubmit: () -> Void

        init(_ value: Binding<String>, onSubmit: @escaping () -> Void) {
            self.value = value
            self.onSubmit = onSubmit
        }

        func controlTextDidChange(_ notification: Notification) {
            if let field = notification.object as? NSSecureTextField {
                value.wrappedValue = field.stringValue
            }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                onSubmit()
                return true
            }
            return false
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator($text, onSubmit: onSubmit)
    }

    func makeNSView(context: Context) -> NSSecureTextField {
        let field = NSSecureTextField()
        field.setAccessibilityLabel("API Key")
        field.delegate = context.coordinator
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateNSView(_ field: NSSecureTextField, context: Context) {
        context.coordinator.onSubmit = onSubmit
        field.placeholderString = placeholder
        field.isEnabled = context.environment.isEnabled
        if field.stringValue != text {
            field.stringValue = text
        }
    }
}
