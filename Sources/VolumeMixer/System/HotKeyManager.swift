import AppKit
import ApplicationServices
import Carbon.HIToolbox
import IOKit.hid

/// Opens the mixer from the keyboard.
///
/// - ⌘F10. On Apple keyboards F10 is the Mute key unless "Use F1, F2, etc. as standard function
///   keys" is on, so the physical press arrives as ⌘ + Mute media key. We handle both a real F10
///   (Carbon hotkey: fn+⌘F10, external keyboards) and ⌘+Mute (event tap, needs Accessibility).
/// - Plain Mute from an external keyboard, e.g. pressing the volume knob on a Keychron.
///   The media key event doesn't say which keyboard sent it, so an IOHIDManager watches
///   Consumer › Mute presses per device (needs Input Monitoring), and the event tap matches the
///   two up. The built-in keyboard's Mute keeps muting as usual.
final class HotKeyManager {
    static let shared = HotKeyManager()

    var onTrigger: (() -> Void)?

    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var hidManager: IOHIDManager?
    private var retryTimer: Timer?

    private(set) var carbonStatus: OSStatus = noErr
    var isMediaKeyTapActive: Bool { eventTap != nil }
    var isExternalButtonMonitorActive: Bool { hidManager != nil }

    static let externalMuteDefaultsKey = "externalMuteOpensMixer"
    var externalMuteOpensMixer: Bool {
        get { UserDefaults.standard.object(forKey: Self.externalMuteDefaultsKey) as? Bool ?? true }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.externalMuteDefaultsKey)
            if newValue { startExternalButtonMonitor(prompt: true); scheduleRetries() } else { stopExternalButtonMonitor() }
        }
    }

    // Matching a Mute media key event with the HID press that caused it.
    private static let repostMarker: Int64 = 0x564D_4958 // 'VMIX', tags events we re-post ourselves
    private var lastExternalMute: UInt64 = 0
    private var pendingDown: CGEvent?
    private var pendingUp: CGEvent?
    private var pendingTimeout: DispatchWorkItem?
    private var swallowNextUp = false
    private(set) var lastExternalDeviceName: String?

    func start(promptForAccessibility: Bool) {
        registerCarbonHotKey()
        startMediaKeyTap(prompt: promptForAccessibility)
        if externalMuteOpensMixer { startExternalButtonMonitor(prompt: true) }
        scheduleRetries()
    }

    /// Picks up permissions as soon as the user grants them in System Settings.
    private func scheduleRetries() {
        guard retryTimer == nil else { return }
        retryTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] timer in
            guard let self else { return timer.invalidate() }
            let tapReady = self.startMediaKeyTap(prompt: false)
            let hidReady = !self.externalMuteOpensMixer || self.startExternalButtonMonitor(prompt: false)
            if tapReady && hidReady {
                timer.invalidate()
                self.retryTimer = nil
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

    // MARK: Media key event tap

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
        let pass = Unmanaged.passUnretained(event)
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let eventTap { CGEvent.tapEnable(tap: eventTap, enable: true) }
            return pass
        }
        guard type.rawValue == 14,
              event.getIntegerValueField(.eventSourceUserData) != Self.repostMarker,
              let ns = NSEvent(cgEvent: event), ns.subtype.rawValue == 8 else { return pass }

        let keyCode = (ns.data1 & 0xFFFF_0000) >> 16
        let keyFlags = ns.data1 & 0x0000_FFFF
        let isDown = (keyFlags & 0xFF00) >> 8 == 0x0A
        let isRepeat = keyFlags & 0x1 != 0
        let mods = ns.modifierFlags.intersection([.command, .option, .control, .shift])
        guard keyCode == 7 /* NX_KEYTYPE_MUTE */ else { return pass }

        // ⌘ + Mute = ⌘F10 on an Apple keyboard.
        if mods == .command {
            if isDown && !isRepeat { DispatchQueue.main.async { self.onTrigger?() } }
            return nil
        }

        // Plain Mute: open the mixer only if it came from an external keyboard.
        guard mods.isEmpty, externalMuteOpensMixer, hidManager != nil else { return pass }
        if isDown {
            if isRepeat { return pendingDown != nil || swallowNextUp ? nil : pass }
            if consumeRecentExternalMute() {
                swallowNextUp = true
                trigger()
                return nil
            }
            // The HID report may not have reached us yet: hold the event briefly and decide then.
            pendingDown = event.copy()
            pendingUp = nil
            let work = DispatchWorkItem { [weak self] in self?.resolvePending(timedOut: true) }
            pendingTimeout = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: work)
            return nil
        } else {
            if swallowNextUp { swallowNextUp = false; return nil }
            if pendingDown != nil { pendingUp = event.copy(); return nil }
            return pass
        }
    }

    private func resolvePending(timedOut: Bool) {
        guard let down = pendingDown else { return }
        if consumeRecentExternalMute() {
            if pendingUp == nil { swallowNextUp = true }
            clearPending()
            trigger()
        } else if timedOut {
            // Built-in keyboard (or anything else): let the system mute as usual.
            let up = pendingUp
            clearPending()
            repost(down)
            if let up { repost(up) }
        }
    }

    private func clearPending() {
        pendingTimeout?.cancel()
        pendingTimeout = nil
        pendingDown = nil
        pendingUp = nil
    }

    private func repost(_ event: CGEvent) {
        guard let copy = event.copy() else { return }
        copy.setIntegerValueField(.eventSourceUserData, value: Self.repostMarker)
        copy.post(tap: .cghidEventTap)
    }

    private func trigger() {
        DispatchQueue.main.async { self.onTrigger?() }
    }

    private func consumeRecentExternalMute() -> Bool {
        let now = DispatchTime.now().uptimeNanoseconds
        guard lastExternalMute > 0, now &- lastExternalMute < 300_000_000 else { return false }
        lastExternalMute = 0
        return true
    }

    // MARK: External keyboards (IOHIDManager)

    static var inputMonitoringGranted: Bool {
        IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted
    }

    @discardableResult
    func startExternalButtonMonitor(prompt: Bool) -> Bool {
        if hidManager != nil { return true }
        if !Self.inputMonitoringGranted {
            guard prompt, IOHIDRequestAccess(kIOHIDRequestTypeListenEvent) else { return false }
        }

        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        IOHIDManagerSetDeviceMatching(manager, [
            kIOHIDDeviceUsagePageKey: 0x0C, // Consumer
            kIOHIDDeviceUsageKey: 0x01,     // Consumer Control
        ] as CFDictionary)
        IOHIDManagerSetInputValueMatching(manager, [
            kIOHIDElementUsagePageKey: 0x0C,
            kIOHIDElementUsageKey: 0xE2,    // Mute
        ] as CFDictionary)
        IOHIDManagerRegisterInputValueCallback(manager, { _, _, _, value in
            HotKeyManager.shared.hidMuteValue(value)
        }, nil)
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        guard IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone)) == kIOReturnSuccess else {
            IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
            return false
        }
        hidManager = manager
        return true
    }

    private func stopExternalButtonMonitor() {
        guard let hidManager else { return }
        IOHIDManagerUnscheduleFromRunLoop(hidManager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        IOHIDManagerClose(hidManager, IOOptionBits(kIOHIDOptionsTypeNone))
        self.hidManager = nil
        clearPending()
        swallowNextUp = false
    }

    private func hidMuteValue(_ value: IOHIDValue) {
        guard IOHIDValueGetIntegerValue(value) != 0 else { return } // press only
        let device = IOHIDElementGetDevice(IOHIDValueGetElement(value))
        let builtIn = (IOHIDDeviceGetProperty(device, kIOHIDBuiltInKey as CFString) as? NSNumber)?.boolValue ?? false
        guard !builtIn else { return }
        lastExternalDeviceName = IOHIDDeviceGetProperty(device, kIOHIDProductKey as CFString) as? String
        lastExternalMute = DispatchTime.now().uptimeNanoseconds
        resolvePending(timedOut: false)
    }

    // MARK: Settings links

    static func openAccessibilitySettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    static func openInputMonitoringSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent")!)
    }
}
