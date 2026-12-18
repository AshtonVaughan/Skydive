import AppKit
import ApplicationServices
import AVFoundation
import CoreGraphics
import Darwin
import Foundation
import MachCore
import MachShared
import Metal
import ScreenCaptureKit
import Speech

// MARK: - CLI Entry Point

package func runDoctor(_ options: ArraySlice<String>) async throws {
    var jsonOutput = false
    var liveCheck = false

    for option in options {
        switch option {
        case "--json":
            jsonOutput = true
        case "--live-check":
            liveCheck = true
        case "--help", "-h":
            print("""
            mach-agent doctor [--json] [--live-check]

            Runs hardware, OS, macOS TCC permission, Accessibility, ScreenCaptureKit,
            local loopback brain (Local MLX 127.0.0.1:4791 & Ollama 127.0.0.1:11434),
            optional local Holo-3.1-0.8B helper, BYOK/Keychain credential readiness,
            and synthetic coordinate/parser checks. Never prints secret values.
            """)
            return
        default:
            throw AgentError("Unknown doctor option \(option). Supported flags: --json, --live-check.")
        }
    }

    let report = await DoctorReport.build(liveCheck: liveCheck)
    if jsonOutput {
        print(try report.renderJSON())
    } else {
        print(report.renderTerminal())
    }
}

// MARK: - Diagnostic Report Types

package enum DoctorCheckStatus: String, Codable, Sendable, Equatable {
    case pass
    case warn
    case fail

    package var symbol: String {
        switch self {
        case .pass: return "✓"
        case .warn: return "!"
        case .fail: return "✗"
        }
    }
}

package struct DoctorHardwareCheck: Codable, Sendable, Equatable {
    package let status: DoctorCheckStatus
    package let chip: String
    package let architecture: String
    package let isAppleSilicon: Bool
    package let cpuCores: Int
    package let physicalRamGB: Double
    package let macOSVersion: String
    package let macOSSemver: String
    package let metalDevice: String?
    package let metal4Supported: Bool
    package let detail: String
}

package struct DoctorPermissionCheck: Codable, Sendable, Equatable {
    package let id: String
    package let label: String
    package let granted: Bool
    package let required: Bool
    package let status: DoctorCheckStatus
    package let remediation: String
}

package struct DoctorFunctionalAXCheck: Codable, Sendable, Equatable {
    package let status: DoctorCheckStatus
    package let frontmostApp: String?
    package let bundleId: String?
    package let visibleWindowCount: Int
    package let axReadable: Bool
    package let axControlCount: Int?
    package let latencyMs: Double?
    package let detail: String
}

package struct DoctorScreenCaptureCheck: Codable, Sendable, Equatable {
    package let status: DoctorCheckStatus
    package let permitted: Bool
    package let displayCount: Int?
    package let shareableWindowCount: Int?
    package let latencyMs: Double?
    package let detail: String
}

package struct DoctorHoloCheck: Codable, Sendable, Equatable {
    package let optional: Bool
    package let endpoint: String
    package let status: DoctorCheckStatus
    package let online: Bool
    package let ready: Bool
    package let activeMemoryGB: Double?
    package let latencyMs: Double?
    package let detail: String
}

package struct DoctorLocalBrainEndpoint: Codable, Sendable, Equatable {
    package let provider: String
    package let endpoint: String
    package let online: Bool
    package let ready: Bool
    package let model: String?
    package let latencyMs: Double?
    package let detail: String
}

package struct DoctorLocalBrainCheck: Codable, Sendable, Equatable {
    package let status: DoctorCheckStatus
    package let localOnlyReady: Bool
    package let localMLX: DoctorLocalBrainEndpoint
    package let ollama: DoctorLocalBrainEndpoint
    package let detail: String
}

package struct DoctorProviderCredentialStatus: Codable, Sendable, Equatable {
    package let provider: String
    package let envVar: String
    package let envConfigured: Bool
    package let keychainConfigured: Bool
    package let configured: Bool
}

package struct DoctorCredentialsCheck: Codable, Sendable, Equatable {
    package let status: DoctorCheckStatus
    package let anyCloudConfigured: Bool
    package let keychainDeepSeekConfigured: Bool
    package let keychainNeedsResave: Bool
    package let providers: [DoctorProviderCredentialStatus]
    package let detail: String
}

package struct DoctorSyntheticCheck: Codable, Sendable, Equatable {
    package let status: DoctorCheckStatus
    package let coordinateConversionPassed: Bool
    package let actionParserPassed: Bool
    package let latencyMs: Double
    package let detail: String
}

package struct DoctorSummary: Codable, Sendable, Equatable {
    package let status: String
    package let passCount: Int
    package let warnCount: Int
    package let failCount: Int
    package let liveCheck: Bool
    package let timestamp: String
}

package struct DoctorReport: Codable, Sendable, Equatable {
    package let hardware: DoctorHardwareCheck
    package let permissions: [DoctorPermissionCheck]
    package let voiceUsageDescriptionsPresent: Bool
    package let functionalAX: DoctorFunctionalAXCheck
    package let screenCaptureKit: DoctorScreenCaptureCheck
    package let localBrain: DoctorLocalBrainCheck
    package let holoHelper: DoctorHoloCheck
    package let credentials: DoctorCredentialsCheck
    package let syntheticCheck: DoctorSyntheticCheck
    package let summary: DoctorSummary
}

// MARK: - Report Builder

extension DoctorReport {
    package static func build(liveCheck: Bool) async -> DoctorReport {
        let hardware = probeHardware()
        let permissions = probePermissions()
        let voiceUsageDescriptionsPresent = ["NSMicrophoneUsageDescription", "NSSpeechRecognitionUsageDescription"]
            .allSatisfy { Bundle.main.object(forInfoDictionaryKey: $0) is String }
        let functionalAX = probeFunctionalAX(liveCheck: liveCheck)
        let screenCaptureKit = await probeScreenCaptureKit(liveCheck: liveCheck)
        let localBrain = await probeLocalBrain()
        let holoHelper = await probeHoloHelper()
        let credentials = probeCredentials(
            environment: ProcessInfo.processInfo.environment,
            keychainDeepSeekConfigured: DeepSeekKeychain.isConfigured(),
            keychainNeedsResave: DeepSeekKeychain.hasUnreadableEntry()
        )
        let syntheticCheck = runSyntheticFunctionalCheck()

        return assemble(
            hardware: hardware,
            permissions: permissions,
            voiceUsageDescriptionsPresent: voiceUsageDescriptionsPresent,
            functionalAX: functionalAX,
            screenCaptureKit: screenCaptureKit,
            localBrain: localBrain,
            holoHelper: holoHelper,
            credentials: credentials,
            syntheticCheck: syntheticCheck,
            liveCheck: liveCheck
        )
    }

    /// Pure offline builder for unit tests: avoids Keychain, WindowServer, SCK, and network probes.
    package static func buildOfflineForTest(
        environment: [String: String],
        keychainConfigured: Bool = false,
        keychainNeedsResave: Bool = false,
        holoOnline: Bool = false,
        localMLXOnline: Bool = false,
        ollamaOnline: Bool = false
    ) -> DoctorReport {
        let hardware = probeHardware()
        let permissions: [DoctorPermissionCheck] = [
            makePermissionCheck(id: "screenRecording", label: "Screen Recording", granted: true, required: true,
                                remediation: "System Settings → Privacy & Security → Screen & System Audio Recording"),
            makePermissionCheck(id: "accessibility", label: "Accessibility", granted: true, required: true,
                                remediation: "System Settings → Privacy & Security → Accessibility"),
            makePermissionCheck(id: "postEvents", label: "Post Events", granted: true, required: true,
                                remediation: "System Settings → Privacy & Security → Accessibility"),
            makePermissionCheck(id: "listenEvents", label: "Input Monitoring", granted: true, required: true,
                                remediation: "System Settings → Privacy & Security → Input Monitoring"),
            makePermissionCheck(id: "microphone", label: "Microphone", granted: false, required: false,
                                remediation: "System Settings → Privacy & Security → Microphone"),
            makePermissionCheck(id: "speechRecognition", label: "Speech Recognition", granted: false, required: false,
                                remediation: "System Settings → Privacy & Security → Speech Recognition")
        ]
        let ax = DoctorFunctionalAXCheck(
            status: .pass,
            frontmostApp: "SyntheticApp",
            bundleId: "dev.slipstream.synthetic",
            visibleWindowCount: 1,
            axReadable: true,
            axControlCount: 12,
            latencyMs: 1.5,
            detail: "Frontmost app SyntheticApp (1 visible window)."
        )
        let sck = DoctorScreenCaptureCheck(
            status: .pass,
            permitted: true,
            displayCount: 1,
            shareableWindowCount: 4,
            latencyMs: 3.2,
            detail: "ScreenCaptureKit ready (1 display, 4 shareable windows)."
        )
        let localMLX = DoctorLocalBrainEndpoint(
            provider: ModelProviderID.localMLX.rawValue,
            endpoint: "http://127.0.0.1:4791/health",
            online: localMLXOnline,
            ready: localMLXOnline,
            model: localMLXOnline ? ProviderRegistry.preset(for: .localMLX).defaultFastModel : nil,
            latencyMs: localMLXOnline ? 1.8 : nil,
            detail: localMLXOnline
                ? "Local MLX brain online and ready (mlx-community/Qwen3.5-9B-4bit)."
                : "Local MLX brain offline on http://127.0.0.1:4791/health (auto-starts when Slipstream launches)."
        )
        let ollama = DoctorLocalBrainEndpoint(
            provider: ModelProviderID.ollama.rawValue,
            endpoint: "http://127.0.0.1:11434/api/tags",
            online: ollamaOnline,
            ready: ollamaOnline,
            model: ollamaOnline ? ProviderRegistry.preset(for: .ollama).defaultFastModel : nil,
            latencyMs: ollamaOnline ? 2.4 : nil,
            detail: ollamaOnline
                ? "Ollama loopback online (qwen3.5:9b)."
                : "Ollama loopback offline on http://127.0.0.1:11434/api/tags."
        )
        let localReady = localMLX.ready || ollama.ready
        let localBrain = DoctorLocalBrainCheck(
            status: localReady ? .pass : .warn,
            localOnlyReady: localReady,
            localMLX: localMLX,
            ollama: ollama,
            detail: localReady
                ? "Local-Only brain ready on loopback (\(localMLX.ready ? "Local MLX" : "Ollama")). Zero bytes leave this Mac."
                : "No local loopback brain currently running on 127.0.0.1:4791 (Local MLX) or 127.0.0.1:11434 (Ollama)."
        )
        let holo = DoctorHoloCheck(
            optional: true,
            endpoint: "http://127.0.0.1:4790",
            status: holoOnline ? .pass : .warn,
            online: holoOnline,
            ready: holoOnline,
            activeMemoryGB: holoOnline ? 1.42 : nil,
            latencyMs: holoOnline ? 2.1 : nil,
            detail: holoOnline
                ? "Optional local Holo-3.1-0.8B helper online and ready (1.42 GB)."
                : "Optional local Holo-3.1-0.8B helper offline (not a blocker; AX, Vision OCR, and cloud paths work without it)."
        )
        let credentials = probeCredentials(
            environment: environment,
            keychainDeepSeekConfigured: keychainConfigured,
            keychainNeedsResave: keychainNeedsResave
        )
        let synthetic = runSyntheticFunctionalCheck()
        return assemble(
            hardware: hardware,
            permissions: permissions,
            voiceUsageDescriptionsPresent: true,
            functionalAX: ax,
            screenCaptureKit: sck,
            localBrain: localBrain,
            holoHelper: holo,
            credentials: credentials,
            syntheticCheck: synthetic,
            liveCheck: false
        )
    }

    private static func assemble(
        hardware: DoctorHardwareCheck,
        permissions: [DoctorPermissionCheck],
        voiceUsageDescriptionsPresent: Bool,
        functionalAX: DoctorFunctionalAXCheck,
        screenCaptureKit: DoctorScreenCaptureCheck,
        localBrain: DoctorLocalBrainCheck,
        holoHelper: DoctorHoloCheck,
        credentials: DoctorCredentialsCheck,
        syntheticCheck: DoctorSyntheticCheck,
        liveCheck: Bool
    ) -> DoctorReport {
        var statuses: [DoctorCheckStatus] = [
            hardware.status,
            functionalAX.status,
            screenCaptureKit.status,
            localBrain.status,
            holoHelper.status,
            credentials.status,
            syntheticCheck.status
        ]
        statuses.append(contentsOf: permissions.map(\.status))

        let passCount = statuses.filter { $0 == .pass }.count
        let warnCount = statuses.filter { $0 == .warn }.count
        let failCount = statuses.filter { $0 == .fail }.count
        let overall: String
        if failCount > 0 {
            overall = "action_required"
        } else if warnCount > 0 {
            overall = "degraded"
        } else {
            overall = "ok"
        }

        let summary = DoctorSummary(
            status: overall,
            passCount: passCount,
            warnCount: warnCount,
            failCount: failCount,
            liveCheck: liveCheck,
            timestamp: ISO8601DateFormatter().string(from: Date())
        )
        return DoctorReport(
            hardware: hardware,
            permissions: permissions,
            voiceUsageDescriptionsPresent: voiceUsageDescriptionsPresent,
            functionalAX: functionalAX,
            screenCaptureKit: screenCaptureKit,
            localBrain: localBrain,
            holoHelper: holoHelper,
            credentials: credentials,
            syntheticCheck: syntheticCheck,
            summary: summary
        )
    }

    // MARK: - Individual Probes

    private static func sysctlString(_ name: String) -> String? {
        var size: size_t = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 1 else { return nil }
        var buf = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buf, &size, nil, 0) == 0 else { return nil }
        let trimmed = String(cString: buf).trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func probeHardware() -> DoctorHardwareCheck {
        #if arch(arm64)
        let arch = "arm64"
        let isAppleSilicon = true
        #else
        let arch = "x86_64"
        let isAppleSilicon = false
        #endif
        let chip = sysctlString("machdep.cpu.brand_string") ?? (isAppleSilicon ? "Apple Silicon" : "Intel x86_64")
        let ramGB = (Double(ProcessInfo.processInfo.physicalMemory) / Double(1024 * 1024 * 1024) * 10).rounded() / 10
        let cores = ProcessInfo.processInfo.processorCount
        let osVer = ProcessInfo.processInfo.operatingSystemVersion
        let semver = "\(osVer.majorVersion).\(osVer.minorVersion).\(osVer.patchVersion)"
        let osString = ProcessInfo.processInfo.operatingSystemVersionString
        let device = MTLCreateSystemDefaultDevice()
        let metal4: Bool
        if #available(macOS 26.0, *), let device {
            metal4 = device.supportsFamily(.metal4)
        } else {
            metal4 = false
        }

        let status: DoctorCheckStatus
        let detail: String
        if !isAppleSilicon || device == nil {
            status = .warn
            detail = "\(chip) (\(arch)), \(ramGB) GB RAM, macOS \(semver), Metal: \(device?.name ?? "unavailable")."
        } else if metal4 {
            status = .pass
            detail = "\(chip), \(ramGB) GB RAM, \(cores) cores, macOS \(semver), Metal 4 ready (\(device!.name))."
        } else {
            status = .pass
            detail = "\(chip), \(ramGB) GB RAM, \(cores) cores, macOS \(semver), Metal ready (\(device!.name); Metal 4 requires macOS 26+)."
        }

        return DoctorHardwareCheck(
            status: status,
            chip: chip,
            architecture: arch,
            isAppleSilicon: isAppleSilicon,
            cpuCores: cores,
            physicalRamGB: ramGB,
            macOSVersion: osString,
            macOSSemver: semver,
            metalDevice: device?.name,
            metal4Supported: metal4,
            detail: detail
        )
    }

    private static func makePermissionCheck(id: String, label: String, granted: Bool, required: Bool,
                                            remediation: String) -> DoctorPermissionCheck {
        let status: DoctorCheckStatus = granted ? .pass : (required ? .fail : .warn)
        return DoctorPermissionCheck(id: id, label: label, granted: granted, required: required,
                                     status: status, remediation: remediation)
    }

    private static func probePermissions() -> [DoctorPermissionCheck] {
        [
            makePermissionCheck(
                id: "screenRecording",
                label: "Screen Recording",
                granted: CGPreflightScreenCaptureAccess(),
                required: true,
                remediation: "Enable in System Settings → Privacy & Security → Screen & System Audio Recording, then relaunch."
            ),
            makePermissionCheck(
                id: "accessibility",
                label: "Accessibility",
                granted: AXIsProcessTrusted(),
                required: true,
                remediation: "Enable in System Settings → Privacy & Security → Accessibility."
            ),
            makePermissionCheck(
                id: "postEvents",
                label: "Post Events",
                granted: CGPreflightPostEventAccess(),
                required: true,
                remediation: "Enable Accessibility in System Settings → Privacy & Security → Accessibility (re-toggle if stale after rebuild)."
            ),
            makePermissionCheck(
                id: "listenEvents",
                label: "Input Monitoring",
                granted: CGPreflightListenEventAccess(),
                required: true,
                remediation: "Enable in System Settings → Privacy & Security → Input Monitoring."
            ),
            makePermissionCheck(
                id: "microphone",
                label: "Microphone",
                granted: AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
                required: false,
                remediation: "Enable in System Settings → Privacy & Security → Microphone (needed for voice mode)."
            ),
            makePermissionCheck(
                id: "speechRecognition",
                label: "Speech Recognition",
                granted: SFSpeechRecognizer.authorizationStatus() == .authorized,
                required: false,
                remediation: "Enable in System Settings → Privacy & Security → Speech Recognition (needed for voice mode)."
            )
        ]
    }

    private static func probeFunctionalAX(liveCheck: Bool) -> DoctorFunctionalAXCheck {
        let start = MachClock.nowNanos()
        let front = NSWorkspace.shared.frontmostApplication
        let appName = front?.localizedName
        let bundleId = front?.bundleIdentifier
        let pid = front?.processIdentifier

        let rawWindows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                    kCGNullWindowID) as? [NSDictionary] ?? []
        let appWindows = pid.map { targetPID in
            rawWindows.filter { ($0[kCGWindowOwnerPID] as? pid_t) == targetPID && (($0[kCGWindowLayer] as? Int) ?? -1) == 0 }.count
        } ?? 0

        let trusted = AXIsProcessTrusted()
        var axReadable = false
        var controlCount: Int? = nil

        if trusted, let context = try? DesktopStateEngine.frontmost() {
            axReadable = true
            if liveCheck {
                controlCount = (try? DesktopStateEngine.accessibilityTargets(in: context, budgetMs: 250))?.count
            }
        } else if trusted, let pid {
            let appRef = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(appRef, 0.15)
            var titleRef: CFTypeRef?
            axReadable = AXUIElementCopyAttributeValue(appRef, kAXTitleAttribute as CFString, &titleRef) == .success
        }

        let elapsed = (MachClock.elapsedMs(since: start) * 100).rounded() / 100

        if !trusted {
            return DoctorFunctionalAXCheck(
                status: .fail,
                frontmostApp: appName,
                bundleId: bundleId,
                visibleWindowCount: appWindows,
                axReadable: false,
                axControlCount: nil,
                latencyMs: elapsed,
                detail: "Accessibility not trusted. Frontmost app: \(appName ?? "unknown") (\(appWindows) visible windows)."
            )
        }
        let controlsSuffix = controlCount.map { ", \($0) live AX controls" } ?? ""
        return DoctorFunctionalAXCheck(
            status: axReadable ? .pass : .warn,
            frontmostApp: appName,
            bundleId: bundleId,
            visibleWindowCount: appWindows,
            axReadable: axReadable,
            axControlCount: controlCount,
            latencyMs: elapsed,
            detail: axReadable
                ? "Read frontmost app \(appName ?? "unknown") (\(appWindows) visible windows\(controlsSuffix)) in \(elapsed) ms."
                : "Accessibility trusted, but frontmost app \(appName ?? "unknown") exposed no readable AX window."
        )
    }

    private static func probeScreenCaptureKit(liveCheck: Bool) async -> DoctorScreenCaptureCheck {
        let permitted = CGPreflightScreenCaptureAccess()
        guard permitted else {
            return DoctorScreenCaptureCheck(
                status: .fail,
                permitted: false,
                displayCount: nil,
                shareableWindowCount: nil,
                latencyMs: nil,
                detail: "Screen Recording permission not granted. Enable in System Settings → Privacy & Security → Screen & System Audio Recording."
            )
        }

        let start = MachClock.nowNanos()
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            let elapsed = (MachClock.elapsedMs(since: start) * 100).rounded() / 100
            let displays = content.displays.count
            let windows = content.windows.count
            let mode = liveCheck ? "Live ScreenCaptureKit check" : "ScreenCaptureKit"
            return DoctorScreenCaptureCheck(
                status: displays > 0 ? .pass : .warn,
                permitted: true,
                displayCount: displays,
                shareableWindowCount: windows,
                latencyMs: elapsed,
                detail: "\(mode) enumerated \(displays) display(s) and \(windows) on-screen window(s) in \(elapsed) ms."
            )
        } catch {
            let elapsed = (MachClock.elapsedMs(since: start) * 100).rounded() / 100
            return DoctorScreenCaptureCheck(
                status: .warn,
                permitted: true,
                displayCount: nil,
                shareableWindowCount: nil,
                latencyMs: elapsed,
                detail: "ScreenCaptureKit enumeration failed: \(error.localizedDescription)"
            )
        }
    }

    private static func probeLocalBrain() async -> DoctorLocalBrainCheck {
        async let mlxResult = probeLocalMLXHealth()
        async let ollamaResult = probeOllamaTags()
        let (localMLX, ollama) = await (mlxResult, ollamaResult)

        let readyBackends = [
            localMLX.ready ? "Local MLX (127.0.0.1:4791)" : nil,
            ollama.ready ? "Ollama (127.0.0.1:11434)" : nil
        ].compactMap { $0 }
        let localOnlyReady = !readyBackends.isEmpty
        let status: DoctorCheckStatus = localOnlyReady ? .pass : .warn
        let detail: String
        if localOnlyReady {
            detail = "Local-Only brain ready via \(readyBackends.joined(separator: " + ")). Zero bytes leave your Mac."
        } else if localMLX.online || ollama.online {
            detail = "Local loopback server reachable but model is still loading or not pulled yet."
        } else {
            detail = "No local loopback brain running on 127.0.0.1:4791 (Local MLX) or 127.0.0.1:11434 (Ollama); Local MLX auto-starts with Slipstream."
        }
        return DoctorLocalBrainCheck(
            status: status,
            localOnlyReady: localOnlyReady,
            localMLX: localMLX,
            ollama: ollama,
            detail: detail
        )
    }

    private static func probeLocalMLXHealth() async -> DoctorLocalBrainEndpoint {
        let healthURL = LocalBrainHelper.defaultEndpoint.appending(path: "health")
        var request = URLRequest(url: healthURL)
        request.timeoutInterval = 0.75
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 0.75
        cfg.timeoutIntervalForResource = 1.0
        cfg.connectionProxyDictionary = [:]
        let session = URLSession(configuration: cfg)
        defer { session.finishTasksAndInvalidate() }

        let start = MachClock.nowNanos()
        do {
            let (data, response) = try await session.data(for: request)
            let elapsed = (MachClock.elapsedMs(since: start) * 100).rounded() / 100
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                return DoctorLocalBrainEndpoint(
                    provider: ModelProviderID.localMLX.rawValue,
                    endpoint: healthURL.absoluteString,
                    online: false,
                    ready: false,
                    model: nil,
                    latencyMs: elapsed,
                    detail: "Local MLX brain offline on \(healthURL.absoluteString) (non-200 response)."
                )
            }
            struct HealthPayload: Decodable {
                let ok: Bool?
                let ready: Bool?
                let model: String?
            }
            let payload = try? JSONDecoder().decode(HealthPayload.self, from: data)
            let online = payload?.ok ?? true
            let ready = online && (payload?.ready ?? true)
            let modelName = payload?.model ?? ProviderRegistry.preset(for: .localMLX).defaultFastModel
            return DoctorLocalBrainEndpoint(
                provider: ModelProviderID.localMLX.rawValue,
                endpoint: healthURL.absoluteString,
                online: online,
                ready: ready,
                model: modelName,
                latencyMs: elapsed,
                detail: ready
                    ? "Local MLX brain online and ready (\(modelName)) in \(elapsed) ms."
                    : "Local MLX brain reachable on \(healthURL.absoluteString) but still warming up."
            )
        } catch {
            return DoctorLocalBrainEndpoint(
                provider: ModelProviderID.localMLX.rawValue,
                endpoint: healthURL.absoluteString,
                online: false,
                ready: false,
                model: nil,
                latencyMs: nil,
                detail: "Local MLX brain offline on \(healthURL.absoluteString) (auto-starts when Slipstream launches)."
            )
        }
    }

    private static func probeOllamaTags() async -> DoctorLocalBrainEndpoint {
        let tagsURL = URL(string: "http://127.0.0.1:11434/api/tags")!
        var request = URLRequest(url: tagsURL)
        request.timeoutInterval = 0.75
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 0.75
        cfg.timeoutIntervalForResource = 1.0
        cfg.connectionProxyDictionary = [:]
        let session = URLSession(configuration: cfg)
        defer { session.finishTasksAndInvalidate() }

        let start = MachClock.nowNanos()
        do {
            let (data, response) = try await session.data(for: request)
            let elapsed = (MachClock.elapsedMs(since: start) * 100).rounded() / 100
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                return DoctorLocalBrainEndpoint(
                    provider: ModelProviderID.ollama.rawValue,
                    endpoint: tagsURL.absoluteString,
                    online: false,
                    ready: false,
                    model: nil,
                    latencyMs: elapsed,
                    detail: "Ollama loopback offline on \(tagsURL.absoluteString) (non-200 response)."
                )
            }
            struct TagsPayload: Decodable {
                struct ModelEntry: Decodable { let name: String }
                let models: [ModelEntry]?
            }
            let payload = try? JSONDecoder().decode(TagsPayload.self, from: data)
            let names = (payload?.models ?? []).map(\.name)
            let preferred = names.first(where: { $0.localizedCaseInsensitiveContains("qwen3.5") }) ?? names.first
            let ready = !names.isEmpty
            let sample = names.prefix(3).joined(separator: ", ")
            return DoctorLocalBrainEndpoint(
                provider: ModelProviderID.ollama.rawValue,
                endpoint: tagsURL.absoluteString,
                online: true,
                ready: ready,
                model: preferred,
                latencyMs: elapsed,
                detail: ready
                    ? "Ollama loopback online (\(names.count) model(s): \(sample)) in \(elapsed) ms."
                    : "Ollama loopback online on 127.0.0.1:11434 but no models installed (run: ollama pull qwen3.5:9b)."
            )
        } catch {
            return DoctorLocalBrainEndpoint(
                provider: ModelProviderID.ollama.rawValue,
                endpoint: tagsURL.absoluteString,
                online: false,
                ready: false,
                model: nil,
                latencyMs: nil,
                detail: "Ollama loopback offline on \(tagsURL.absoluteString)."
            )
        }
    }

    private static func probeHoloHelper() async -> DoctorHoloCheck {
        let rawEndpoint = ProcessInfo.processInfo.environment["HOLO_SERVER_URL"] ?? "http://127.0.0.1:4790"
        guard var components = URLComponents(string: rawEndpoint),
              let host = components.host?.lowercased(),
              ["127.0.0.1", "localhost", "[::1]", "::1"].contains(host) else {
            return DoctorHoloCheck(
                optional: true,
                endpoint: rawEndpoint,
                status: .warn,
                online: false,
                ready: false,
                activeMemoryGB: nil,
                latencyMs: nil,
                detail: "Optional local Holo-3.1-0.8B endpoint is not loopback; skipped."
            )
        }
        if host == "localhost" { components.host = "127.0.0.1" }
        guard let baseURL = components.url else {
            return DoctorHoloCheck(
                optional: true,
                endpoint: rawEndpoint,
                status: .warn,
                online: false,
                ready: false,
                activeMemoryGB: nil,
                latencyMs: nil,
                detail: "Optional local Holo-3.1-0.8B URL invalid."
            )
        }

        let healthURL = baseURL.appendingPathComponent("health")
        var request = URLRequest(url: healthURL)
        request.timeoutInterval = 0.75
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 0.75
        cfg.timeoutIntervalForResource = 1.0
        cfg.connectionProxyDictionary = [:]
        let session = URLSession(configuration: cfg)
        defer { session.finishTasksAndInvalidate() }

        let start = MachClock.nowNanos()
        do {
            let (data, response) = try await session.data(for: request)
            let elapsed = (MachClock.elapsedMs(since: start) * 100).rounded() / 100
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                return DoctorHoloCheck(
                    optional: true,
                    endpoint: baseURL.absoluteString,
                    status: .warn,
                    online: false,
                    ready: false,
                    activeMemoryGB: nil,
                    latencyMs: elapsed,
                    detail: "Optional local Holo-3.1-0.8B helper offline (non-200 response). Not a blocker."
                )
            }
            struct HealthPayload: Decodable {
                let ok: Bool
                let ready: Bool
                let active_memory_gb: Double?
            }
            let payload = try JSONDecoder().decode(HealthPayload.self, from: data)
            let ready = payload.ok && payload.ready
            let memText = payload.active_memory_gb.map { String(format: " (%.2f GB)", $0) } ?? ""
            return DoctorHoloCheck(
                optional: true,
                endpoint: baseURL.absoluteString,
                status: ready ? .pass : .warn,
                online: payload.ok,
                ready: ready,
                activeMemoryGB: payload.active_memory_gb,
                latencyMs: elapsed,
                detail: ready
                    ? "Optional local Holo-3.1-0.8B helper online and ready\(memText) in \(elapsed) ms."
                    : "Optional local Holo-3.1-0.8B helper reachable but still warming up."
            )
        } catch {
            return DoctorHoloCheck(
                optional: true,
                endpoint: baseURL.absoluteString,
                status: .warn,
                online: false,
                ready: false,
                activeMemoryGB: nil,
                latencyMs: nil,
                detail: "Optional local Holo-3.1-0.8B helper offline on \(baseURL.absoluteString) (not a blocker; AX, Vision OCR, and cloud paths work without it)."
            )
        }
    }

    /// Checks Keychain & env var readiness strictly as booleans. NEVER reads or
    /// copies secret contents into any struct, JSON, or terminal string.
    private static func probeCredentials(
        environment: [String: String],
        keychainDeepSeekConfigured: Bool,
        keychainNeedsResave: Bool
    ) -> DoctorCredentialsCheck {
        func hasNonEmptyEnv(_ name: String) -> Bool {
            guard let value = environment[name] else { return false }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return !trimmed.isEmpty && trimmed.rangeOfCharacter(from: .newlines) == nil
        }

        let specs: [(provider: String, envVar: String, keychain: Bool)] = [
            ("DeepSeek", "DEEPSEEK_API_KEY", keychainDeepSeekConfigured),
            ("OpenRouter", "OPENROUTER_API_KEY", false),
            ("OpenAI", "OPENAI_API_KEY", false),
            ("Anthropic", "ANTHROPIC_API_KEY", false),
            ("Gemini", "GEMINI_API_KEY", false)
        ]

        let providers = specs.map { spec -> DoctorProviderCredentialStatus in
            let envPresent = hasNonEmptyEnv(spec.envVar)
            return DoctorProviderCredentialStatus(
                provider: spec.provider,
                envVar: spec.envVar,
                envConfigured: envPresent,
                keychainConfigured: spec.keychain,
                configured: envPresent || spec.keychain
            )
        }

        let configuredNames = providers.filter(\.configured).map(\.provider)
        let anyConfigured = !configuredNames.isEmpty
        let status: DoctorCheckStatus = anyConfigured ? .pass : .warn
        let detail: String
        if anyConfigured {
            detail = "Cloud/BYOK ready: \(configuredNames.joined(separator: ", ")) configured (secret values redacted)."
        } else if keychainNeedsResave {
            detail = "Keychain entry exists for DEEPSEEK_API_KEY but needs re-save for this binary; Local-Only mode still works."
        } else {
            detail = "No cloud API key configured in Keychain or environment; Local-Only mode (AX/OCR/MCP) works without one."
        }

        return DoctorCredentialsCheck(
            status: status,
            anyCloudConfigured: anyConfigured,
            keychainDeepSeekConfigured: keychainDeepSeekConfigured,
            keychainNeedsResave: keychainNeedsResave,
            providers: providers,
            detail: detail
        )
    }

    private static func runSyntheticFunctionalCheck() -> DoctorSyntheticCheck {
        let start = MachClock.nowNanos()
        let full = CGRect(x: 0, y: 0, width: 1280, height: 720)
        let crop = CGRect(x: 40, y: 20, width: 320, height: 160)
        let context = StructuredDesktopContext(
            objective: "Doctor synthetic check",
            application: "DoctorFixture",
            window: "Main",
            observationId: "doctor-synthetic-1",
            visibleElements: [(101, "Export PDF", "AXButton", crop, true)]
        )

        var coordsOK = false
        var parserOK = false
        var failureDetail: String? = nil

        do {
            let center = try DeepSeekCloudBrain.resolveModelAction(
                try DesktopAction.parse("C 500 500"), context: context, imageRect: full
            )
            let edge = try DeepSeekCloudBrain.resolveModelAction(
                try DesktopAction.parse("C 1000 1000"), context: context, imageRect: full
            )
            let cropped = try DeepSeekCloudBrain.resolveModelAction(
                try DesktopAction.parse("C 500 500"), context: context, imageRect: crop
            )
            let invalidAccepted = (try? DeepSeekCloudBrain.resolveModelAction(
                try DesktopAction.parse("C 1001 0"), context: context, imageRect: full
            )) != nil

            coordsOK = (center == .click(640, 360))
                && (edge == .click(1279, 719))
                && (cropped == .click(200, 100))
                && !invalidAccepted

            let parsedElement = try DesktopAction.parse("E 101")
            let parsedShortcut = try DesktopAction.parse("K CMD+S")
            let parsedType = try DesktopAction.parse("T hello world")
            let parsedHybrid = try DesktopAction.parse("CLICK_LABEL Export PDF")
            parserOK = (parsedElement == .element(101))
                && (parsedShortcut == .shortcut("CMD+S"))
                && (parsedType == .type("hello world"))
                && (parsedHybrid == .hybrid(.clickLabel("Export PDF")))
        } catch {
            failureDetail = error.localizedDescription
        }

        let elapsed = (MachClock.elapsedMs(since: start) * 100).rounded() / 100
        let passed = coordsOK && parserOK
        return DoctorSyntheticCheck(
            status: passed ? .pass : .fail,
            coordinateConversionPassed: coordsOK,
            actionParserPassed: parserOK,
            latencyMs: elapsed,
            detail: passed
                ? "Coordinate conversion (0..1000 → pixel/crop) and DesktopAction/HybridCommand parser passed in \(elapsed) ms."
                : "Synthetic check failed: \(failureDetail ?? "coordinate or parser mismatch")."
        )
    }

    // MARK: - Renderers

    package func renderJSON() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(self)
        return String(decoding: data, as: UTF8.self)
    }

    package func renderTerminal() -> String {
        var lines: [String] = []
        let modeLabel = summary.liveCheck ? "doctor --live-check" : "doctor"
        lines.append("Slipstream Diagnostics (\(modeLabel))")
        lines.append(String(repeating: "─", count: 68))

        lines.append("[\(hardware.status.symbol)] Hardware & OS: \(hardware.detail)")

        lines.append("")
        lines.append("macOS Permissions:")
        for perm in permissions {
            let state = perm.granted ? "granted" : (perm.required ? "missing (required)" : "not granted (optional)")
            lines.append("  [\(perm.status.symbol)] \(perm.label) (\(perm.id)): \(state)")
            if !perm.granted {
                lines.append("      Fix: \(perm.remediation)")
            }
        }

        lines.append("")
        lines.append("Runtime & Functional Checks:")
        lines.append("  [\(functionalAX.status.symbol)] Accessibility (live): \(functionalAX.detail)")
        lines.append("  [\(screenCaptureKit.status.symbol)] ScreenCaptureKit: \(screenCaptureKit.detail)")
        lines.append("  [\(localBrain.status.symbol)] Local-Only Brain (MLX / Ollama): \(localBrain.detail)")
        lines.append("      - Local MLX (127.0.0.1:4791): \(localBrain.localMLX.detail)")
        lines.append("      - Ollama (127.0.0.1:11434): \(localBrain.ollama.detail)")
        lines.append("  [\(holoHelper.status.symbol)] Local Holo-3.1-0.8B (optional): \(holoHelper.detail)")
        lines.append("  [\(credentials.status.symbol)] Cloud / BYOK Credentials: \(credentials.detail)")
        lines.append("  [\(syntheticCheck.status.symbol)] Synthetic Coordinate & Parser Check: \(syntheticCheck.detail)")

        lines.append(String(repeating: "─", count: 68))
        lines.append("Summary: \(summary.status.uppercased()) — \(summary.passCount) pass, \(summary.warnCount) warn, \(summary.failCount) fail")
        return lines.joined(separator: "\n")
    }
}
