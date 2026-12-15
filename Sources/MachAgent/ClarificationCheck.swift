import Foundation
import MachCore

func checkClarification() throws {
    var memory = AgentSessionMemory(objective: "Adjust the control")
    let frame = CGRect(x: 20, y: 30, width: 90, height: 24)
    func target(_ value: String = "114.4", window: UInt32 = 7) -> PendingClarification.Target {
        .init(context: DesktopContext(appPID: 16, windowID: window, frame: frame), id: 4,
              role: "AXSlider", label: "Saturation", frame: frame, value: value)
    }
    let previous = memory.ask("Old", about: target(), epoch: 1, now: 0)
    let id = memory.ask("Private prompt", about: target(), epoch: 4, now: 100)
    let encoded = String(decoding: try JSONEncoder().encode(memory), as: UTF8.self)
    guard !encoded.contains("Private prompt"), !encoded.contains("114.4"),
          memory.redeem(previous, answer: "42", live: target(), epoch: 4, now: 101) == nil,
          memory.redeem(id, answer: "130", live: target(), epoch: 4, now: 102) == "130",
          memory.redeem(id, answer: "130", live: target(), epoch: 4, now: 103) == nil else {
        throw AgentError("Question leaked into memory or allowed a duplicate reply.")
    }
    for (live, epoch, now, reply) in [(target("120"), 1, 1, "130"), (target(window: 8), 1, 1, "130"),
                                      (target(), 2, 1, "130"), (target(), 1, 31_000_000_000, "130"),
                                      (target(), 1, 1, "NaN"), (target(), 1, 1, "up by 20")] {
        let token = memory.ask("Value?", about: target(), epoch: 1, now: 0)
        guard memory.redeem(token, answer: reply, live: live, epoch: UInt64(epoch), now: UInt64(now)) == nil,
              memory.clarification == nil else { throw AgentError("Unsafe clarification was redeemed.") }
    }
    print("Clarifications passed for scoped targets, edits, epoch, expiry, redaction and one-time commit.")
}
