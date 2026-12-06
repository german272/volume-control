import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// Opens the mixer on ⌘F10.
///
/// On Apple keyboards F10 is the Mute key unless "Use F1, F2, etc. as standard function keys"
/// is on, so the physical ⌘F10 press arrives as ⌘ + Mute media key. We handle both:
/// - a Carbon hotkey for a real F10 key press (fn+⌘F10, external keyboards);
/// - an event tap that catches ⌘+Mute and swallows it (needs Accessibility access).
final class HotKeyManager {
    static let shared = HotKeyManager()

    var onTrigger: (() -> Void)?

    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var trustTimer: Timer?

    private(set) var carbonStatus: OSStatus = noErr
    var isMediaKeyTapActive: Bool { eventTap != nil }

    func start(promptForAccessibility: Bool) {
        registerCarbonHotKey()
        if !startMediaKeyTap(prompt: promptForAccessibility) {
            // Pick up the permission as soon as the user grants it.
            trustTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] timer in
                if self?.startMediaKeyTap(prompt: false) == true { timer.invalidate() }
            }
        }
    }

    private func registerCarbonHotKey() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
            DispatchQueue.main.async { HotKeyManager.shared.onTrigger?() }
            return noErr
        }, 1, &spec, nil, &handlerRef)

        let id = EventHotKeyID(signature: OSType(0x564D_4958), id: 1) // 'VMIX'
        carbonStatus = RegisterEventHotKey(UInt32(kVK_F10), UInt32(cmdKey), id,
                                           GetApplicationEventTarget(), 0, &hotKeyRef)
        if carbonStatus != noErr { NSLog("VolumeMixer: ⌘F10 is taken by another app (\(carbonStatus))") }
    }

    @discardableResult
    func startMediaKeyTap(prompt: Bool) -> Bool {
        if eventTap != nil { return true }
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt] as CFDictionary
        guard AXIsProcessTrustedWithOptions(options) else { return false }

        let mask = CGEventMask(1 << 14) // NSEventTypeSystemDefined
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, _ in HotKeyManager.shared.handle(type: type, event: event) },
            userInfo: nil
        ) else { return false }

        eventTap = tap
        runLoopSource = CFMachPortCreateRunLoopSource(nil, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        return true
    }

    private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let eventTap { CGEvent.tapEnable(tap: eventTap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        guard type.rawValue == 14, let ns = NSEvent(cgEvent: event), ns.subtype.rawValue == 8 else {
            return Unmanaged.passUnretained(event)
        }
        let keyCode = (ns.data1 & 0xFFFF_0000) >> 16
        let keyFlags = ns.data1 & 0x0000_FFFF
        let isDown = (keyFlags & 0xFF00) >> 8 == 0x0A
        let isRepeat = keyFlags & 0x1 != 0
        let mods = ns.modifierFlags.intersection([.command, .option, .control, .shift])

        guard keyCode == 7 /* NX_KEYTYPE_MUTE */, mods == .command else {
            return Unmanaged.passUnretained(event)
        }
        if isDown && !isRepeat {
            DispatchQueue.main.async { self.onTrigger?() }
        }
        return nil // swallow both key down and key up so the system doesn't mute
    }

    static func openAccessibilitySettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }
}
