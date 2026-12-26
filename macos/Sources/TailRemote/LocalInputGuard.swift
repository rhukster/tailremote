import AppKit
import CoreGraphics

/// Watches this Mac's own keyboard and trackpad while a remote session has the desktop
/// consolidated, like Screen Sharing: local key presses and clicks are blocked (the physical
/// displays are off, so they would land blind in the remote's apps), a spoken prompt explains
/// what's going on, and Escape hands the Mac back to the person sitting at it.
///
/// Hardware events carry source process ID 0; everything TailRemote (or its root helper)
/// injects carries the injecting process's ID, so the two are easy to tell apart.
///
/// The taps live on their own thread so a busy main actor can never delay system input.
final class LocalInputGuard: @unchecked Sendable {
    static let shared = LocalInputGuard()

    /// Called on the main actor when the local user presses Escape during a blocked session.
    var onEscape: (@MainActor () -> Void)?

    private let lock = NSLock()
    private var lastLocalInputTime: Date = .distantPast
    private var blocking = false
    private var lastPrompt: Date = .distantPast

    private var runLoop: CFRunLoop?
    private var monitorTap: CFMachPort?
    private var blockTap: CFMachPort?
    private var blockSource: CFRunLoopSource?

    private init() {}

    /// Seconds since the last keyboard or trackpad event from this Mac's own hardware.
    var secondsSinceLocalInput: TimeInterval {
        lock.lock(); defer { lock.unlock() }
        return Date().timeIntervalSince(lastLocalInputTime)
    }

    /// Starts the always-on, listen-only monitor that records local activity.
    func start() {
        guard runLoop == nil else { return }
        let ready = DispatchSemaphore(value: 0)
        let thread = Thread { [self] in
            runLoop = CFRunLoopGetCurrent()
            let mask = Self.mask([.mouseMoved, .leftMouseDown, .rightMouseDown, .keyDown, .scrollWheel])
            if let tap = CGEvent.tapCreate(tap: .cghidEventTap, place: .tailAppendEventTap, options: .listenOnly,
                                           eventsOfInterest: mask, callback: Self.monitorCallback, userInfo: nil) {
                monitorTap = tap
                CFRunLoopAddSource(runLoop, CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes)
            } else {
                ForkLog.write("local input: could not create monitor tap")
            }
            ready.signal()
            CFRunLoopRun()
        }
        thread.name = "TailRemote local input guard"
        thread.qualityOfService = .userInteractive
        thread.start()
        ready.wait()
    }

    /// Blocks local key presses and clicks until `unblock()`.
    func block() {
        lock.lock(); blocking = true; lastPrompt = .distantPast; lock.unlock()
        perform { [self] in
            guard blockTap == nil else { return }
            // Releases (key-up, mouse-up) pass so nothing pressed before the session sticks.
            let mask = Self.mask([.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown,
                                  .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .scrollWheel])
            guard let tap = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap, options: .defaultTap,
                                              eventsOfInterest: mask, callback: Self.blockCallback, userInfo: nil) else {
                ForkLog.write("local input: could not create blocking tap (Accessibility permission?)")
                return
            }
            blockTap = tap
            blockSource = CFMachPortCreateRunLoopSource(nil, tap, 0)
            CFRunLoopAddSource(runLoop, blockSource, .commonModes)
            ForkLog.write("local input: blocking local keys and clicks")
        }
    }

    func unblock() {
        lock.lock(); blocking = false; lock.unlock()
        perform { [self] in
            guard let tap = blockTap else { return }
            CGEvent.tapEnable(tap: tap, enable: false)
            if let source = blockSource { CFRunLoopRemoveSource(runLoop, source, .commonModes) }
            CFMachPortInvalidate(tap)
            blockTap = nil
            blockSource = nil
            ForkLog.write("local input: unblocked")
        }
    }

    /// Universal Control can be left believing the keyboard and clicks belong to another device
    /// after displays disappear and come back, which leaves this Mac with no working keyboard or
    /// left-click. There's no public way to detect that, so restart it (launchd relaunches it).
    static func resetUniversalControl() {
        let kill = Process()
        kill.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
        kill.arguments = ["-KILL", "UniversalControl"]
        kill.standardError = FileHandle.nullDevice
        try? kill.run()
        kill.waitUntilExit()
        ForkLog.write("universal control restarted (\(kill.terminationStatus == 0 ? "was running" : "wasn't running"))")
    }

    static func speak(_ text: String) {
        let say = Process()
        say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        say.arguments = [text]
        try? say.run()
    }

    // MARK: - Tap callbacks (guard thread)

    private static func mask(_ types: [CGEventType]) -> CGEventMask {
        types.reduce(0) { $0 | (1 << $1.rawValue) }
    }

    private static func isLocal(_ event: CGEvent) -> Bool {
        event.getIntegerValueField(.eventSourceUnixProcessID) == 0
    }

    private static let monitorCallback: CGEventTapCallBack = { _, type, event, _ in
        let guardian = LocalInputGuard.shared
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = guardian.monitorTap { CGEvent.tapEnable(tap: tap, enable: true) }
        } else if isLocal(event) {
            guardian.lock.lock(); guardian.lastLocalInputTime = Date(); guardian.lock.unlock()
        }
        return Unmanaged.passUnretained(event)
    }

    private static let blockCallback: CGEventTapCallBack = { _, type, event, _ in
        let guardian = LocalInputGuard.shared
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = guardian.blockTap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        guardian.lock.lock()
        let blocking = guardian.blocking
        guardian.lock.unlock()
        guard blocking, isLocal(event) else { return Unmanaged.passUnretained(event) }

        if type == .keyDown && event.getIntegerValueField(.keyboardEventKeycode) == 53 {
            DispatchQueue.main.async { MainActor.assumeIsolated { guardian.onEscape?() } }
            return nil
        }
        guardian.lock.lock()
        let shouldPrompt = Date().timeIntervalSince(guardian.lastPrompt) > 15
        if shouldPrompt { guardian.lastPrompt = Date() }
        guardian.lock.unlock()
        if shouldPrompt {
            DispatchQueue.global().async {
                speak("This Mac is being controlled remotely with TailRemote. Press Escape to end the remote session.")
            }
        }
        return nil
    }

    private func perform(_ body: @escaping () -> Void) {
        guard let runLoop else { return }
        CFRunLoopPerformBlock(runLoop, CFRunLoopMode.commonModes.rawValue, body)
        CFRunLoopWakeUp(runLoop)
    }
}
