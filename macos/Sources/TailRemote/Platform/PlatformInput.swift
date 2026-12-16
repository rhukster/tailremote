import AppKit
import Carbon

enum BinaryInputFrame: Equatable {
    case mouseMove(modifiers: UInt8, x: UInt16, y: UInt16, seq: UInt32)
    case mouseButton(down: Bool, modifiers: UInt8, button: UInt8, x: UInt16, y: UInt16, seq: UInt32)
    case wheel(modifiers: UInt8, isPixel: Bool, hasCoords: Bool, x: UInt16, y: UInt16, dx: Float, dy: Float)
    case key(down: Bool, modifiers: UInt8, isRepeat: Bool, code: String)

    static func decode(_ data: Data) -> BinaryInputFrame? {
        guard !data.isEmpty else { return nil }
        return data.withUnsafeBytes { raw -> BinaryInputFrame? in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return nil }
            let count = raw.count
            let tag = base[0]
            switch tag {
            case 0x01:
                guard count == 10 else { return nil }
                let mods = base[1]
                let x = UInt16(base[2]) | (UInt16(base[3]) << 8)
                let y = UInt16(base[4]) | (UInt16(base[5]) << 8)
                let seq = UInt32(base[6])
                    | (UInt32(base[7]) << 8)
                    | (UInt32(base[8]) << 16)
                    | (UInt32(base[9]) << 24)
                return .mouseMove(modifiers: mods, x: x, y: y, seq: seq)
            case 0x02, 0x03:
                guard count == 11 else { return nil }
                let mods = base[1]
                let button = base[2]
                let x = UInt16(base[3]) | (UInt16(base[4]) << 8)
                let y = UInt16(base[5]) | (UInt16(base[6]) << 8)
                let seq = UInt32(base[7])
                    | (UInt32(base[8]) << 8)
                    | (UInt32(base[9]) << 16)
                    | (UInt32(base[10]) << 24)
                return .mouseButton(down: tag == 0x02, modifiers: mods, button: button, x: x, y: y, seq: seq)
            case 0x04:
                guard count == 15 else { return nil }
                let mods = base[1]
                let flags = base[2]
                let x = UInt16(base[3]) | (UInt16(base[4]) << 8)
                let y = UInt16(base[5]) | (UInt16(base[6]) << 8)
                let dxBits = UInt32(base[7])
                    | (UInt32(base[8]) << 8)
                    | (UInt32(base[9]) << 16)
                    | (UInt32(base[10]) << 24)
                let dyBits = UInt32(base[11])
                    | (UInt32(base[12]) << 8)
                    | (UInt32(base[13]) << 16)
                    | (UInt32(base[14]) << 24)
                let dx = Float(bitPattern: dxBits)
                let dy = Float(bitPattern: dyBits)
                guard dx.isFinite, dy.isFinite else { return nil }
                return .wheel(
                    modifiers: mods,
                    isPixel: (flags & 1) != 0,
                    hasCoords: (flags & 2) != 0,
                    x: x,
                    y: y,
                    dx: dx,
                    dy: dy
                )
            case 0x05, 0x06:
                guard count >= 4 else { return nil }
                let mods = base[1]
                let isRepeat = base[2] != 0
                let codeLen = Int(base[3])
                guard codeLen > 0, count == 4 + codeLen else { return nil }
                let codeBuf = UnsafeBufferPointer(start: base.advanced(by: 4), count: codeLen)
                guard let code = String(bytes: codeBuf, encoding: .utf8) else { return nil }
                return .key(down: tag == 0x05, modifiers: mods, isRepeat: isRepeat, code: code)
            default:
                return nil
            }
        }
    }
}

@MainActor
final class PlatformInputSession: NSObject {
    private let sessionID = UUID().uuidString
    private var display: CGDirectDisplayID
    private var bounds: CGRect
    private var keysDown: [CGKeyCode] = []
    private var buttonsDown: [Int64] = []
    private var pinchLocation: CGPoint?
    private var forwardedToDaemon = false
    private var lastPointerSeq: UInt32 = 0
    private var hasPointerSeq = false
    private var lastPointerLocation: CGPoint?
    private var lastClickButton: UInt8 = 0xFF
    private var lastClickTime: TimeInterval = 0
    private var lastClickPoint: CGPoint = .zero
    private var lastClickCount: Int64 = 1
    private let postEvent: (CGEvent) -> Void

    init(display: CGDirectDisplayID) {
        self.display = display
        bounds = CGDisplayBounds(display)
        postEvent = { $0.post(tap: .cghidEventTap) }
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(updateBounds),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }

    init(bounds: CGRect, postEvent: @escaping (CGEvent) -> Void) {
        self.display = kCGNullDirectDisplay
        self.bounds = bounds
        self.postEvent = postEvent
        super.init()
    }

    @objc private func updateBounds(_ notification: Notification) {
        bounds = CGDisplayBounds(display)
    }

    func setDisplay(_ newDisplay: CGDirectDisplayID) {
        guard newDisplay != display else { return }
        releaseHeld()
        display = newDisplay
        bounds = CGDisplayBounds(newDisplay)
    }

    func releaseHeld() {
        if let pinchLocation { postMagnify(at: pinchLocation, phase: 4, amount: 0) }
        pinchLocation = nil
        for key in keysDown {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: false)
            if Self.modifierKeys.contains(key) { event?.type = .flagsChanged }
            event?.flags = []
            event?.post(tap: .cghidEventTap)
        }
        keysDown.removeAll()
        if !buttonsDown.isEmpty, let point = CGEvent(source: nil)?.location ?? lastPointerLocation {
            for buttonNumber in buttonsDown {
                let up: CGEventType = buttonNumber == 0 ? .leftMouseUp : buttonNumber == 1 ? .rightMouseUp : .otherMouseUp
                if let event = Self.makeMouseEvent(type: up, point: point, cgButtonNumber: buttonNumber) {
                    postEvent(event)
                }
            }
        }
        buttonsDown.removeAll()
        if forwardedToDaemon {
            forwardedToDaemon = false
            PrivilegedInputClient.shared.release(sessionID: sessionID)
        }
    }

    /// The session selects the display. Coordinates are normalized within its captured image.
    func handle(_ data: Data) {
        if IsSecureEventInputEnabled(),
           PrivilegedInputClient.shared.forward(sessionID: sessionID, display: display, data: data) {
            forwardedToDaemon = true
            return
        }
        handleDirect(data)
    }

    func handleDirect(_ data: Data) {
        guard let first = data.first else { return }
        if first != 0x7B {
            guard let frame = BinaryInputFrame.decode(data) else { return }
            handleBinary(frame)
            return
        }
        guard let message = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        switch message["type"] as? String {
        case "pointer":
            guard let nx = message["x"] as? Double,
                  let ny = message["y"] as? Double,
                  let point = point(normalizedX: nx, normalizedY: ny),
                  let action = message["action"] as? String else { return }
            let buttons = message["buttons"] as? Int ?? 0
            let seq = (message["seq"] as? Int).flatMap { $0 > 0 ? UInt32(truncatingIfNeeded: $0) : nil } ?? 0
            if seq != 0 {
                if action == "move" && hasPointerSeq && Int32(bitPattern: seq &- lastPointerSeq) <= 0 { return }
                if !hasPointerSeq || Int32(bitPattern: seq &- lastPointerSeq) > 0 {
                    lastPointerSeq = seq
                    hasPointerSeq = true
                }
            }
            let previousLocation = lastPointerLocation
            let buttonNumber: Int64
            let type: CGEventType
            if action == "move" {
                if buttons & 1 != 0 { (buttonNumber, type) = (0, .leftMouseDragged) }
                else if buttons & 2 != 0 { (buttonNumber, type) = (1, .rightMouseDragged) }
                else if buttons & 4 != 0 { (buttonNumber, type) = (2, .otherMouseDragged) }
                else if buttons & 8 != 0 { (buttonNumber, type) = (3, .otherMouseDragged) }
                else if buttons & 16 != 0 { (buttonNumber, type) = (4, .otherMouseDragged) }
                else { (buttonNumber, type) = (0, .mouseMoved) }
            } else {
                guard action == "down" || action == "up",
                      let domButton = message["button"] as? Int,
                      let mapped = Self.cgButtonNumber(for: domButton) else { return }
                let down = action == "down"
                buttonNumber = mapped
                type = mapped == 0 ? (down ? .leftMouseDown : .leftMouseUp)
                     : mapped == 1 ? (down ? .rightMouseDown : .rightMouseUp)
                     : (down ? .otherMouseDown : .otherMouseUp)
            }
            let eventPoint: CGPoint
            let deltaX: Int64
            let deltaY: Int64
            if type == .mouseMoved {
                let resolved = Self.resolvePointerMove(
                    point: point,
                    normalizedX: nx,
                    normalizedY: ny,
                    previous: previousLocation,
                    bounds: bounds
                )
                eventPoint = resolved.point
                deltaX = resolved.deltaX
                deltaY = resolved.deltaY
            } else {
                eventPoint = point
                deltaX = 0
                deltaY = 0
            }
            lastPointerLocation = eventPoint
            guard let event = Self.makeMouseEvent(
                type: type,
                point: eventPoint,
                cgButtonNumber: buttonNumber,
                deltaX: deltaX,
                deltaY: deltaY
            ) else { return }
            if action != "move" {
                if action == "down" {
                    if !buttonsDown.contains(buttonNumber) { buttonsDown.append(buttonNumber) }
                } else {
                    buttonsDown.removeAll { $0 == buttonNumber }
                }
                event.setIntegerValueField(.mouseEventClickState, value: Int64(message["clickCount"] as? Int ?? 1))
            }
            event.flags = flags(from: message)
            postEvent(event)

        case "magnify":
            guard let point = point(from: message),
                  let amount = message["amount"] as? Double, amount.isFinite else { return }
            switch message["phase"] as? String {
            case "begin":
                pinchLocation = point
                postMagnify(at: point, phase: 1, amount: 0)
            case "change" where pinchLocation != nil:
                pinchLocation = point
                postMagnify(at: point, phase: 2, amount: amount)
            case "end" where pinchLocation != nil:
                postMagnify(at: point, phase: 4, amount: 0)
                pinchLocation = nil
            default:
                return
            }

        case "wheel":
            guard let point = point(from: message),
                  let dx = message["dx"] as? Double, let dy = message["dy"] as? Double,
                  let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                                      wheel1: wheelDelta(dy), wheel2: wheelDelta(dx), wheel3: 0) else { return }
            event.location = point
            event.flags = flags(from: message)
            postEvent(event)

        case "key":
            guard let code = message["code"] as? String,
                  let action = message["action"] as? String, action == "down" || action == "up" else { return }
            postKey(
                code: code,
                down: action == "down",
                modifiers: message["modifiers"] as? Int ?? 0,
                isRepeat: message["repeat"] as? Bool == true
            )

        case "text":
            guard let text = message["text"] as? String else { return }
            for character in text {
                let units = Array(String(character).utf16)
                for down in [true, false] {
                    guard let event = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down) else { return }
                    event.flags = []
                    event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
                    event.post(tap: .cghidEventTap)
                }
            }
        default:
            return
        }
    }

    private func handleBinary(_ frame: BinaryInputFrame) {
        switch frame {
        case .mouseMove(let mods, let xRaw, let yRaw, let seq):
            if seq != 0 {
                if hasPointerSeq && Int32(bitPattern: seq &- lastPointerSeq) <= 0 { return }
                lastPointerSeq = seq
                hasPointerSeq = true
            }
            let nx = Double(xRaw) / 65535.0
            let ny = Double(yRaw) / 65535.0
            guard let point = point(normalizedX: nx, normalizedY: ny) else { return }
            let previousLocation = lastPointerLocation
            let buttonNumber: Int64
            let type: CGEventType
            if buttonsDown.contains(0) { (buttonNumber, type) = (0, .leftMouseDragged) }
            else if buttonsDown.contains(1) { (buttonNumber, type) = (1, .rightMouseDragged) }
            else if let other = buttonsDown.first(where: { $0 >= 2 }) { (buttonNumber, type) = (other, .otherMouseDragged) }
            else { (buttonNumber, type) = (0, .mouseMoved) }
            let eventPoint: CGPoint
            let deltaX: Int64
            let deltaY: Int64
            if type == .mouseMoved {
                let resolved = Self.resolvePointerMove(
                    point: point,
                    normalizedX: nx,
                    normalizedY: ny,
                    previous: previousLocation,
                    bounds: bounds
                )
                eventPoint = resolved.point
                deltaX = resolved.deltaX
                deltaY = resolved.deltaY
            } else {
                eventPoint = point
                deltaX = 0
                deltaY = 0
            }
            lastPointerLocation = eventPoint
            guard let event = Self.makeMouseEvent(
                type: type,
                point: eventPoint,
                cgButtonNumber: buttonNumber,
                deltaX: deltaX,
                deltaY: deltaY
            ) else { return }
            event.flags = flags(fromBits: Int(mods))
            postEvent(event)

        case .mouseButton(let down, let mods, let buttonCode, let xRaw, let yRaw, let seq):
            if seq != 0 {
                if !hasPointerSeq || Int32(bitPattern: seq &- lastPointerSeq) > 0 {
                    lastPointerSeq = seq
                    hasPointerSeq = true
                }
            }
            let nx = Double(xRaw) / 65535.0
            let ny = Double(yRaw) / 65535.0
            guard let point = point(normalizedX: nx, normalizedY: ny) else { return }
            lastPointerLocation = point
            guard let buttonNumber = Self.cgButtonNumber(for: Int(buttonCode)) else { return }
            let type: CGEventType = buttonNumber == 0 ? (down ? .leftMouseDown : .leftMouseUp)
                                  : buttonNumber == 1 ? (down ? .rightMouseDown : .rightMouseUp)
                                  : (down ? .otherMouseDown : .otherMouseUp)
            if down {
                let now = ProcessInfo.processInfo.systemUptime
                let adjacent = hypot(point.x - lastClickPoint.x, point.y - lastClickPoint.y) < 5.0
                if buttonCode == lastClickButton && (now - lastClickTime) < 0.48 && adjacent {
                    lastClickCount = min(3, lastClickCount + 1)
                } else {
                    lastClickCount = 1
                }
                lastClickButton = buttonCode
                lastClickTime = now
                lastClickPoint = point
                if !buttonsDown.contains(buttonNumber) { buttonsDown.append(buttonNumber) }
            } else {
                buttonsDown.removeAll { $0 == buttonNumber }
            }
            guard let event = Self.makeMouseEvent(type: type, point: point, cgButtonNumber: buttonNumber) else { return }
            event.setIntegerValueField(.mouseEventClickState, value: lastClickCount)
            event.flags = flags(fromBits: Int(mods))
            postEvent(event)

        case .wheel(let mods, let isPixel, let hasCoords, let xRaw, let yRaw, let dx, let dy):
            let location: CGPoint?
            if hasCoords {
                let nx = Double(xRaw) / 65535.0
            let ny = Double(yRaw) / 65535.0
            guard let point = point(normalizedX: nx, normalizedY: ny) else { return }
                lastPointerLocation = point
                location = point
            } else {
                location = lastPointerLocation ?? CGEvent(source: nil)?.location
            }
            let units: CGScrollEventUnit = isPixel ? .pixel : .line
            guard let event = CGEvent(scrollWheelEvent2Source: nil, units: units, wheelCount: 2,
                                      wheel1: wheelDelta(Double(dy)), wheel2: wheelDelta(Double(dx)), wheel3: 0) else { return }
            if let location {
                event.location = location
            }
            event.flags = flags(fromBits: Int(mods))
            postEvent(event)

        case .key(let down, let mods, let isRepeat, let code):
            postKey(code: code, down: down, modifiers: Int(mods), isRepeat: isRepeat)
        }
    }

    private static func cgButtonNumber(for domButton: Int) -> Int64? {
        switch domButton {
        case 0: return 0
        case 1: return 2
        case 2: return 1
        case 3: return 3
        case 4: return 4
        default: return nil
        }
    }

    static func resolvePointerMove(
        point: CGPoint,
        normalizedX: Double,
        normalizedY: Double,
        previous: CGPoint?,
        bounds: CGRect
    ) -> (point: CGPoint, deltaX: Int64, deltaY: Int64) {
        var resolved = point
        let atLeft = !bounds.isEmpty && normalizedX <= 0
        let atRight = !bounds.isEmpty && !atLeft && normalizedX >= 1
        let atBottom = !bounds.isEmpty && normalizedY >= 1
        if atLeft {
            resolved.x = bounds.minX
        } else if atRight {
            resolved.x = bounds.maxX - 1
        }
        if atBottom {
            resolved.y = bounds.maxY - 1
        }
        var dx: Int64 = previous.map { Int64((resolved.x - $0.x).rounded()) } ?? 0
        var dy: Int64 = previous.map { Int64((resolved.y - $0.y).rounded()) } ?? 0
        if atLeft {
            dx = min(dx, -4)
        } else if atRight {
            dx = max(dx, 4)
        }
        if atBottom {
            dy = max(dy, 4)
        }
        return (resolved, dx, dy)
    }

    private static func makeMouseEvent(
        type: CGEventType,
        point: CGPoint,
        cgButtonNumber: Int64,
        deltaX: Int64 = 0,
        deltaY: Int64 = 0
    ) -> CGEvent? {
        let button: CGMouseButton = cgButtonNumber == 0 ? .left : cgButtonNumber == 1 ? .right : .center
        guard let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: button) else { return nil }
        if cgButtonNumber >= 2 {
            event.setIntegerValueField(.mouseEventButtonNumber, value: cgButtonNumber)
        }
        if deltaX != 0 {
            event.setIntegerValueField(.mouseEventDeltaX, value: deltaX)
        }
        if deltaY != 0 {
            event.setIntegerValueField(.mouseEventDeltaY, value: deltaY)
        }
        return event
    }

    private func postKey(code: String, down: Bool, modifiers: Int, isRepeat: Bool) {
        guard let key = Self.keyCodes[code],
              let event = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: down) else { return }
        if down {
            if !keysDown.contains(key) { keysDown.append(key) }
        } else {
            keysDown.removeAll { $0 == key }
        }
        if Self.modifierKeys.contains(key) { event.type = .flagsChanged }
        var eventFlags = flags(fromBits: modifiers)
        if let classification = Self.keyClassificationFlags[key] {
            eventFlags.formUnion(classification)
        }
        if keysDown.contains(Self.fnKeyCode) {
            eventFlags.insert(.maskSecondaryFn)
        }
        event.flags = eventFlags
        if isRepeat { event.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
        postEvent(event)
    }

    private func postMagnify(at point: CGPoint, phase: Int64, amount: Double) {
        // CoreGraphics gesture fields used by WebKit's macOS event tests.
        guard let event = CGEvent(source: nil) else { return }
        event.type = CGEventType(rawValue: 29)!
        event.location = point
        event.setIntegerValueField(CGEventField(rawValue: 110)!, value: 8)
        event.setIntegerValueField(CGEventField(rawValue: 132)!, value: phase)
        event.setDoubleValueField(CGEventField(rawValue: 113)!, value: amount)
        event.post(tap: .cghidEventTap)
    }

    private func point(normalizedX x: Double, normalizedY y: Double) -> CGPoint? {
        // Quartz takes global points with a top-left origin, even on a Retina screen.
        guard !bounds.isEmpty else { return nil }
        return CGPoint(x: bounds.minX + min(max(x, 0), 1) * (bounds.width - 1),
                       y: bounds.minY + min(max(y, 0), 1) * (bounds.height - 1))
    }

    private func point(from message: [String: Any]) -> CGPoint? {
        guard let x = message["x"] as? Double, let y = message["y"] as? Double else { return nil }
        return point(normalizedX: x, normalizedY: y)
    }

    private func wheelDelta(_ webDelta: Double) -> Int32 {
        // DOM deltas increase down/right. Quartz wheel deltas increase up/left.
        Int32(min(max(-webDelta.rounded(), Double(Int32.min)), Double(Int32.max)))
    }

    private func flags(fromBits bits: Int) -> CGEventFlags {
        var flags: CGEventFlags = []
        if bits & 1 != 0 { flags.insert(.maskShift) }
        if bits & 2 != 0 { flags.insert(.maskControl) }
        if bits & 4 != 0 { flags.insert(.maskAlternate) }
        if bits & 8 != 0 { flags.insert(.maskCommand) }
        if bits & 16 != 0 { flags.insert(.maskAlphaShift) }
        return flags
    }

    private func flags(from message: [String: Any]) -> CGEventFlags {
        flags(fromBits: message["modifiers"] as? Int ?? 0)
    }

    private static let fnKeyCode: CGKeyCode = 0x3F
    private static let modifierKeys: ClosedRange<CGKeyCode> = 0x36...0x3F
    private static let nativeKeyClassificationFlags: CGEventFlags = [
        .maskNumericPad,
        .maskHelp,
        .maskSecondaryFn,
    ]
    private static let keyClassificationFlags: [CGKeyCode: CGEventFlags] = {
        let source = CGEventSource(stateID: .privateState)
        var map: [CGKeyCode: CGEventFlags] = [:]
        for key in keyCodes.values where !modifierKeys.contains(key) && map[key] == nil {
            if let flags = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: true)?
                .flags.intersection(nativeKeyClassificationFlags),
               !flags.isEmpty {
                map[key] = flags
            }
        }
        return map
    }()

    private static let keyCodes: [String: CGKeyCode] = {
        let table = """
        KeyA,KeyS,KeyD,KeyF,KeyH,KeyG,KeyZ,KeyX,KeyC,KeyV,IntlBackslash,KeyB,KeyQ,KeyW,KeyE,KeyR,KeyY,KeyT,\
        Digit1,Digit2,Digit3,Digit4,Digit6,Digit5,Equal,Digit9,Digit7,Minus,Digit8,Digit0,BracketRight,KeyO,\
        KeyU,BracketLeft,KeyI,KeyP,Enter,KeyL,KeyJ,Quote,KeyK,Semicolon,Backslash|IntlHash,Comma,Slash,KeyN,KeyM,Period,\
        Tab,Space,Backquote,Backspace,,Escape,MetaRight,MetaLeft,ShiftLeft,CapsLock,AltLeft,ControlLeft,\
        ShiftRight,AltRight,ControlRight,Fn,F17,NumpadDecimal,,NumpadMultiply,,NumpadAdd,,NumLock,\
        AudioVolumeUp,AudioVolumeDown,AudioVolumeMute,NumpadDivide,NumpadEnter,,NumpadSubtract,F18,F19,\
        NumpadEqual,Numpad0,Numpad1,Numpad2,Numpad3,Numpad4,Numpad5,Numpad6,Numpad7,F20,Numpad8,Numpad9,\
        IntlYen,IntlRo,NumpadComma,F5,F6,F7,F3,F8,F9,Lang2,F11,Lang1,F13,F16,F14,,F10,ContextMenu,F12,,F15,\
        Insert|Help,Home,PageUp,Delete,F4,End,F2,PageDown,F1,ArrowLeft,ArrowRight,ArrowDown,ArrowUp
        """
        var map: [String: CGKeyCode] = [:]
        map.reserveCapacity(120)
        for (i, slot) in table.split(separator: ",", omittingEmptySubsequences: false).enumerated() where !slot.isEmpty {
            let code = CGKeyCode(i)
            for name in slot.split(separator: "|") {
                map[String(name)] = code
            }
        }
        return map
    }()
}
