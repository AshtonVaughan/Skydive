import AppKit
import Carbon.HIToolbox

/// Register the system toggle independently of keyboard monitoring permission.
/// Reserve the voice shortcut only while the HUD is on screen.
@MainActor
final class HUDKeys {
    private var handler: EventHandlerRef?
    private var toggleRef: EventHotKeyRef?
    private var voiceRef: EventHotKeyRef?
    private var monitors: [Any] = []
    private var toggle: (() -> Void)?
    private var voice: (() -> Void)?
    private var visible = false
    private var escapeDown = false
    private var escapeTime: TimeInterval?
    private let signature: OSType = 0x4D414348

    func start(toggle: @escaping () -> Void, voice: @escaping () -> Void,
               dragEnd: @escaping () -> Void, stop: @escaping () -> Void) {
        self.toggle = toggle
        self.voice = voice
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let context, let event else { return OSStatus(eventNotHandledErr) }
            var key = EventHotKeyID()
            guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                    nil, MemoryLayout<EventHotKeyID>.size, nil, &key) == noErr else {
                return OSStatus(eventNotHandledErr)
            }
            return MainActor.assumeIsolated {
                let owner = Unmanaged<HUDKeys>.fromOpaque(context).takeUnretainedValue()
                guard key.signature == owner.signature else { return OSStatus(eventNotHandledErr) }
                switch key.id {
                case 1: owner.toggle?()
                case 2: owner.voice?()
                default: return OSStatus(eventNotHandledErr)
                }
                return noErr
            }
        }, 1, &type, Unmanaged.passUnretained(self).toOpaque(), &handler)
        if status == noErr {
            RegisterEventHotKey(UInt32(kVK_Space), UInt32(controlKey), EventHotKeyID(signature: signature, id: 1),
                                GetApplicationEventTarget(), 0, &toggleRef)
        }

        // A monitor covers unregistered shortcuts (e.g. an input-source
        // conflict) and allows Stop even in modes without an input tap.
        if let local = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .leftMouseUp], handler: { [weak self] e in
            if e.type == .leftMouseUp {
                if let panel = e.window as? NSPanel, panel.styleMask.contains(.nonactivatingPanel) {
                    dragEnd()
                }
                return e
            }
            if self?.handle(e, stop: stop) == true { return nil }
            return e
        }) { monitors.append(local) }
        if let global = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown, .keyUp], handler: { [weak self] e in
            _ = self?.handle(e, stop: stop)
        }) { monitors.append(global) }
    }

    private func handle(_ event: NSEvent, stop: () -> Void) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .shift, .control, .option])
        if event.type == .keyDown, !event.isARepeat, event.keyCode == kVK_Space, flags == .control, toggleRef == nil {
            toggle?()
            return true
        }
        guard visible else { return false }
        if event.type == .keyDown, !event.isARepeat, event.keyCode == kVK_ANSI_D,
           flags == [.control, .option], voiceRef == nil {
            voice?()
            return true
        }
        guard event.keyCode == kVK_Escape else { return false }
        if event.type == .keyUp { escapeDown = false; return false }
        guard !event.isARepeat, !escapeDown else { return false }
        escapeDown = true
        if let first = escapeTime, event.timestamp >= first, event.timestamp - first <= 1 {
            escapeTime = nil
            stop()
            return true
        }
        escapeTime = event.timestamp
        return false
    }

    func setVisible(_ value: Bool) {
        guard visible != value else { return }
        visible = value
        if value, handler != nil {
            RegisterEventHotKey(UInt32(kVK_ANSI_D), UInt32(controlKey | optionKey), EventHotKeyID(signature: signature, id: 2),
                                GetApplicationEventTarget(), 0, &voiceRef)
        } else if let voiceRef {
            UnregisterEventHotKey(voiceRef)
            self.voiceRef = nil
        }
        escapeTime = nil
        escapeDown = false
    }

    func close() {
        monitors.forEach(NSEvent.removeMonitor)
        monitors.removeAll()
        setVisible(false)
        if let toggleRef { UnregisterEventHotKey(toggleRef) }
        if let handler { RemoveEventHandler(handler) }
    }
}
