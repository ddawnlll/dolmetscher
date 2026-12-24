import Carbon
import Foundation

final class HotkeyManager {
    var onToggleVisibility: (() -> Void)?
    var onToggleUnlock: (() -> Void)?
    var onToggleStartPause: (() -> Void)?

    private var handlerRef: EventHandlerRef?
    private var hotKeyRefs: [EventHotKeyRef] = []
    private let signature: OSType = 0x444C4D54 // 'DLMT'

    var registeredCount: Int { hotKeyRefs.count }
    var allRegistered: Bool { hotKeyRefs.count == 3 }

    init() {
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(
            GetApplicationEventTarget(),
            { _, eventRef, userData -> OSStatus in
                guard let eventRef = eventRef, let userData = userData else { return noErr }
                let manager = Unmanaged<HotkeyManager>.fromOpaque(userData).takeUnretainedValue()
                var hotKeyID = EventHotKeyID()
                let status = GetEventParameter(
                    eventRef,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hotKeyID
                )
                guard status == noErr else { return status }
                switch hotKeyID.id {
                case 1: manager.onToggleVisibility?()
                case 2: manager.onToggleUnlock?()
                case 3: manager.onToggleStartPause?()
                default: break
                }
                return noErr
            },
            1,
            &eventType,
            selfPtr,
            &handlerRef
        )

        register(id: 1, keyCode: UInt32(kVK_ANSI_T), modifiers: UInt32(optionKey))
        register(id: 2, keyCode: UInt32(kVK_ANSI_T), modifiers: UInt32(optionKey | shiftKey))
        register(id: 3, keyCode: UInt32(kVK_ANSI_S), modifiers: UInt32(optionKey))
    }

    private func register(id: UInt32, keyCode: UInt32, modifiers: UInt32) {
        var ref: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(signature: signature, id: id)
        let status = RegisterEventHotKey(
            keyCode,
            modifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &ref
        )
        if status == noErr, let ref = ref {
            hotKeyRefs.append(ref)
        }
    }

    deinit {
        for ref in hotKeyRefs {
            UnregisterEventHotKey(ref)
        }
        if let handlerRef = handlerRef {
            RemoveEventHandler(handlerRef)
        }
    }
}
