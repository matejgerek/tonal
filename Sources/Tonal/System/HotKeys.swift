import Carbon.HIToolbox
import Foundation

/// System-wide keyboard shortcuts via Carbon hot keys (no Accessibility permission needed).
final class HotKeys {
    struct Shortcut {
        let id: UInt32
        let keyCode: Int
        let display: String
        let title: String
    }

    static let modifiers = UInt32(controlKey | optionKey | cmdKey)
    static let prefix = "⌃⌥⌘"

    static let toggle = Shortcut(id: 1, keyCode: kVK_ANSI_E, display: "⌃⌥⌘E", title: "Turn EQ On/Off")
    static let panel = Shortcut(id: 2, keyCode: kVK_ANSI_O, display: "⌃⌥⌘O", title: "Open Tonal")
    static let bassUp = Shortcut(id: 3, keyCode: kVK_UpArrow, display: "⌃⌥⌘↑", title: "More Bass")
    static let bassDown = Shortcut(id: 4, keyCode: kVK_DownArrow, display: "⌃⌥⌘↓", title: "Less Bass")
    static let nextPreset = Shortcut(id: 5, keyCode: kVK_ANSI_P, display: "⌃⌥⌘P", title: "Next Preset")
    static let all = [toggle, panel, bassUp, bassDown, nextPreset]

    private var refs: [EventHotKeyRef] = []
    private var handlerRef: EventHandlerRef?
    private let action: (UInt32) -> Void

    init(action: @escaping (UInt32) -> Void) {
        self.action = action
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let me = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(GetApplicationEventTarget(), { _, event, userData in
            guard let event, let userData else { return OSStatus(eventNotHandledErr) }
            var hotKeyID = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID)
            let keys = Unmanaged<HotKeys>.fromOpaque(userData).takeUnretainedValue()
            DispatchQueue.main.async { keys.action(hotKeyID.id) }
            return noErr
        }, 1, &spec, me, &handlerRef)

        for shortcut in Self.all {
            var ref: EventHotKeyRef?
            let id = EventHotKeyID(signature: OSType(0x544E_4C51), id: shortcut.id) // 'TNLQ'
            if RegisterEventHotKey(UInt32(shortcut.keyCode), Self.modifiers, id,
                                   GetApplicationEventTarget(), 0, &ref) == noErr, let ref {
                refs.append(ref)
            }
        }
    }

    deinit {
        refs.forEach { UnregisterEventHotKey($0) }
        if let handlerRef { RemoveEventHandler(handlerRef) }
    }
}
