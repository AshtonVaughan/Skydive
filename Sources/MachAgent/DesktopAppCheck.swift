import AppKit
import MachCore

/// Exercise the launch and menu paths without activating apps, requesting
/// permissions or touching the user's real settings or learned records.
@MainActor
func checkDesktopApp() async throws {
    let launch = LaunchRequest(["-psn_0_12345"])
    let cli = LaunchRequest(["route", "--prompt", "-psn_42"])
    guard LaunchRequest([]).command == "hud", launch.command == "hud", launch.options.isEmpty,
          LaunchRequest(["--help"]).command == "--help",
          cli.command == "route", cli.options.elementsEqual(["--prompt", "-psn_42"]),
          !CollaborationReview.requiresConfirmation("Clicking Export PDF"),
          !CollaborationReview.requiresConfirmation("Opening Calculator"),
          CollaborationReview.requiresConfirmation("Clicking Send message"),
          CollaborationReview.requiresConfirmation("Pressing CMD+BACKSPACE") else {
        throw AgentError("Launch routing or collaboration policy check failed.")
    }
    let target = NSObject()
    let selector = #selector(getter: NSObject.description)
    let menu = SlipstreamMenus.main(target: target, settings: selector, toggle: selector, reset: selector)
    guard let app = menu.items.first?.submenu, let edit = menu.item(withTitle: "Edit")?.submenu,
          app.item(withTitle: "Settings…")?.keyEquivalent == ",",
          app.item(withTitle: "Toggle Capsule")?.keyEquivalentModifierMask == .control,
          app.item(withTitle: "Reset Memory")?.target === target, app.item(withTitle: "About Slipstream") != nil,
          app.item(withTitle: "Quit Slipstream")?.keyEquivalent == "q",
          ["c", "v", "a", "z"].allSatisfy({ key in edit.items.contains { $0.keyEquivalent == key && $0.target == nil } })
    else { throw AgentError("Standard desktop menu or responder-chain binding failed.") }

    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let file = folder.appending(path: "experience.json")
    defer { try? FileManager.default.removeItem(at: folder) }
    var cache = ExperienceCache(file: file)
    let context = DesktopContext(appPID: 7, windowID: 3, frame: CGRect(x: 0, y: 0, width: 320, height: 180),
                                 appBundleId: "test.window")
    cache.remember(prompt: "Target", context: context, point: CGPoint(x: 10, y: 10),
                   item: nil, visualHash: "abc", latencyMs: 20)
    try cache.flush()
    let key = ExperienceCache.Key(context: context, prompt: "Target")
    guard ExperienceCache(file: file)[key] != nil else { throw AgentError("Experience fixture was unavailable.") }
    let router = AdaptiveRouter(experienceCache: cache)
    _ = try await router.route(prompt: "Copy", localOnly: true)
    try await router.resetMemory()
    guard await router.localResolutionPct == 0, !FileManager.default.fileExists(atPath: file.path)
    else { throw AgentError("Clearing memory retained experience records.") }
    print("Desktop checks passed for launch, Edit shortcuts, collaboration and session and cache reset.")
}
