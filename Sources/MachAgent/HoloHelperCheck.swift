import Foundation
import MachCore

/// Exercise ownership and shutdown without loading weights or contacting
/// the user's server. The only children here are short-lived sleep processes.
@MainActor
func checkHoloHelper() async throws {
    let env = HoloHelper.childEnvironment(["HOME": "/tmp", "DEEPSEEK_API_KEY": "fixture",
                                           "HOLO_HOST": "0.0.0.0", "PYTHONPATH": "/tmp"])
    guard env["HOME"] == "/tmp", env["DEEPSEEK_API_KEY"] == nil, env["PYTHONPATH"] == nil,
          env["HOLO_HOST"] == "127.0.0.1", env["HOLO_PORT"] == "4790", env["HF_HUB_OFFLINE"] == "1"
    else { throw AgentError("Unsafe Holo helper environment.") }

    func waitFor(_ condition: () -> Bool) async throws {
        for _ in 0..<200 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw AgentError("Timed out waiting for the local helper lifecycle.")
    }

    let report = try JSONDecoder().decode(LocalGroundingClient.Health.self,
        from: Data(#"{"ok":true,"ready":true,"active_memory_gb":0.93}"#.utf8))
    var checks = 0
    var occupied = true
    var launched = [Process]()
    let helper = HoloHelper(probe: {
        checks += 1
        guard occupied else { throw URLError(.cannotConnectToHost) }
        return report
    }, makeChild: {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["10"]
        process.environment = [:]
        launched.append(process)
        return process
    })
    defer { helper.shutdown() }
    helper.setSuspended(true)
    helper.launchIfNeeded()
    helper.refresh()
    await Task.yield()
    guard checks == 0, !helper.canStart, !helper.canRestart else {
        throw AgentError("Observe mode allowed a Holo health check.")
    }
    helper.setSuspended(false)
    try await waitFor { helper.status == "Online (0.93 GB)" }
    helper.startOrRestart()
    guard launched.isEmpty, !helper.canRestart, !helper.canStart else {
        throw AgentError("An external Holo server was treated as an app-owned child.")
    }

    occupied = false
    helper.launchIfNeeded()
    helper.launchIfNeeded()
    try await waitFor { helper.canRestart }
    helper.startOrRestart()
    try await waitFor { launched.count == 2 && !launched[0].isRunning && launched[1].isRunning }
    helper.shutdown()
    try await waitFor { !launched[1].isRunning }
    guard !helper.canStart, !helper.canRestart else { throw AgentError("Closed Holo helper reopened.") }
    print("Local helper checks passed for external ownership, Observe isolation, restart and shutdown.")
}
