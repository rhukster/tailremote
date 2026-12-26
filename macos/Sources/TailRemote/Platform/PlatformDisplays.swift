import AppKit
import ColorSync
import VirtualDisplay

/// Private CoreGraphics call (re-exported from SkyLight) that turns a display off within a
/// display configuration, the way Screen Sharing and display utilities do.
@_silgen_name("CGSConfigureDisplayEnabled")
private func CGSConfigureDisplayEnabled(_ config: CGDisplayConfigRef?, _ display: CGDirectDisplayID, _ enabled: Bool) -> CGError

/// Fork-only diagnostics: NSLog output from the headless host doesn't reach the unified log.
enum ForkLog {
    static let url = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Logs/TailRemote-fork.log")
    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()

    static func write(_ message: String) {
        let line = "\(formatter.string(from: Date())) \(message)\n"
        guard let data = line.data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(data)
            try? handle.close()
        } else {
            try? data.write(to: url)
        }
    }
}

@MainActor
final class PlatformDisplays {
    private struct VirtualSpec {
        let width: Int
        let height: Int
        let hiDPI: Bool
        let refreshRate: Double

        var dictionary: [String: Any] {
            var dict: [String: Any] = ["width": width, "height": height, "hiDPI": hiDPI]
            if refreshRate > 60.0 {
                dict["refreshRate"] = refreshRate
            }
            return dict
        }

        init(width: Int, height: Int, hiDPI: Bool, refreshRate: Double = 60.0) {
            self.width = width
            self.height = height
            self.hiDPI = hiDPI
            self.refreshRate = PlatformDisplays.resolvedVirtualRefreshRate(refreshRate)
        }

        init?(dictionary dict: [String: Any]) {
            guard let w = JSONObject.int(dict, "width"),
                  let h = JSONObject.int(dict, "height"),
                  let d = JSONObject.bool(dict, "hiDPI") else { return nil }
            width = w
            height = h
            hiDPI = d
            refreshRate = PlatformDisplays.resolvedVirtualRefreshRate(JSONObject.double(dict, "refreshRate"))
        }
    }

    private struct Settings {
        var virtualDisplay: VirtualSpec?
        var originalModes: [String: PlatformDisplayMode]?
        var appliedModes: [String: PlatformDisplayMode]?

        init() {}

        init(dictionary dict: [String: Any]) {
            if let v = dict["virtualDisplay"] as? [String: Any] {
                virtualDisplay = VirtualSpec(dictionary: v)
            }
            if let orig = dict["originalModes"] as? [String: Any] {
                var map: [String: PlatformDisplayMode] = [:]
                for (k, v) in orig {
                    if let obj = v as? [String: Any], let m = PlatformDisplayMode(dictionary: obj) { map[k] = m }
                }
                originalModes = map
            }
            if let applied = dict["appliedModes"] as? [String: Any] {
                var map: [String: PlatformDisplayMode] = [:]
                for (k, v) in applied {
                    if let obj = v as? [String: Any], let m = PlatformDisplayMode(dictionary: obj) { map[k] = m }
                }
                appliedModes = map
            }
        }
    }

    private let file: URL
    private var monitor: TVVirtualMonitor?
    private var configuringVirtual = false
    private var settings = Settings()
    var virtualDisplayIDProvider: (() -> CGDirectDisplayID?)?
    var displayModeProvider: ((CGDirectDisplayID) -> PlatformDisplayMode?)?
    var applyVirtualHook: ((Int, Int, Bool, Double) async throws -> Double)?
    var removeVirtualHook: (() -> Void)?

    private var activeVirtualDisplayID: CGDirectDisplayID? {
        virtualDisplayIDProvider?() ?? monitor?.displayID
    }

    private func currentMode(for id: CGDirectDisplayID) -> PlatformDisplayMode? {
        displayModeProvider?(id) ?? CGDisplayCopyDisplayMode(id).map(PlatformDisplayMode.init)
    }

    private func applyVirtual(_ spec: VirtualSpec) async throws -> Double {
        guard !configuringVirtual else {
            throw PlatformError("A virtual display change is in progress.", status: 409)
        }
        configuringVirtual = true
        defer { configuringVirtual = false }
        if let hook = applyVirtualHook {
            return try await hook(spec.width, spec.height, spec.hiDPI, spec.refreshRate)
        } else {
            return try await apply(spec)
        }
    }

    /// A physical display turned off (or mirrored onto the virtual display) while sessions are active.
    private struct ConsolidatedDisplay {
        let key: String
        let name: String
        let origin: CGPoint
        let mode: CGDisplayMode?
    }
    private var consolidated: [CGDirectDisplayID: ConsolidatedDisplay] = [:]
    private var consolidatedVirtualOrigin = CGPoint.zero
    nonisolated static let consolidateSettingKey = "consolidateDisplays"
    nonisolated static let consolidateSizeKey = "consolidateDisplaySize"
    /// True when the virtual display was created for the current session rather than by the user.
    private var sessionVirtual = false
    /// The display menu entry for the session's virtual desktop. It is listed (as the primary
    /// display) even before the virtual display exists; choosing it consolidates.
    nonisolated static let sessionDisplayID = "tailremote-session"
    /// Size the viewer asked for (it matches its own screen) before the session display exists.
    private var sessionSizeOverride: VirtualSpec?
    /// When the person at the Mac pressed Escape to take it back.
    private var localTakeoverAt: Date?

    /// IDs of session displays that have since been removed. A viewer reconnecting to one of
    /// them (after Escape at the Mac, say) gets the main display instead of an error.
    private var removedSessionVirtualIDs: Set<String> = []

    init(settingsURL: URL? = nil) {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        file = settingsURL ?? support.appending(path: "TailRemote/settings.json")
    }

    @inline(never)
    private func loadSavedVirtualSpec() throws -> VirtualSpec? {
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        let dict = try JSONObject.decode(Data(contentsOf: file))
        settings = Settings(dictionary: dict)
        return settings.virtualDisplay
    }

    static func normalizedVirtualLogicalSize(width: Int, height: Int, hiDPI: Bool) -> (width: Int, height: Int)? {
        let limit = hiDPI ? 4096 : 8192
        guard (1...limit).contains(width), (1...limit).contains(height) else { return nil }
        let minWidth = 640
        let minHeight = 600
        if width >= minWidth && height >= minHeight {
            return (width, height)
        }
        let scale = max(Double(minWidth) / Double(width), Double(minHeight) / Double(height))
        let scaledW = max(minWidth, Int((Double(width) * scale / 2.0).rounded()) * 2)
        let scaledH = max(minHeight, Int((Double(height) * scale / 2.0).rounded()) * 2)
        guard scaledW <= limit, scaledH <= limit else { return nil }
        return (scaledW, scaledH)
    }

    static func validatedVirtualLogicalSize(width: Int, height: Int, hiDPI: Bool) throws -> (width: Int, height: Int) {
        let limit = hiDPI ? 4096 : 8192
        guard let normalized = normalizedVirtualLogicalSize(width: width, height: height, hiDPI: hiDPI) else {
            throw PlatformError("Display dimensions must be between 1 and \(limit) pixels per side.", status: 400)
        }
        return normalized
    }

    nonisolated static func resolvedVirtualRefreshRate(_ requested: Double?) -> Double {
        guard let requested, requested.isFinite, requested > 60.0 else {
            return 60.0
        }
        return 120.0
    }

    nonisolated static func configureVirtualMonitor(
        width: Int,
        height: Int,
        hiDPI: Bool,
        refreshRate: Double,
        apply: (Int, Int, Bool, Double) -> Bool
    ) throws -> Double {
        let targetRate = resolvedVirtualRefreshRate(refreshRate)
        if apply(width, height, hiDPI, targetRate) {
            return targetRate
        }
        if targetRate > 60.0, apply(width, height, hiDPI, 60.0) {
            return 60.0
        }
        throw PlatformError("macOS could not activate the requested virtual display mode.")
    }

    func restoreVirtual() async throws {
        if let saved = try loadSavedVirtualSpec() {
            let normalized = Self.normalizedVirtualLogicalSize(width: saved.width, height: saved.height, hiDPI: saved.hiDPI)
            let spec = normalized.map {
                VirtualSpec(width: $0.width, height: $0.height, hiDPI: saved.hiDPI, refreshRate: saved.refreshRate)
            } ?? saved
            _ = try await applyVirtual(spec)
        }
    }

    func setVirtual(width: Int, height: Int, hiDPI: Bool, refreshRate: Double? = nil) async throws {
        let normalized = try Self.validatedVirtualLogicalSize(width: width, height: height, hiDPI: hiDPI)
        let targetRate = Self.resolvedVirtualRefreshRate(refreshRate)
        let spec = VirtualSpec(width: normalized.width, height: normalized.height, hiDPI: hiDPI, refreshRate: targetRate)
        let appliedRate = try await applyVirtual(spec)
        let effectiveSpec = VirtualSpec(width: normalized.width, height: normalized.height, hiDPI: hiDPI, refreshRate: appliedRate)
        sessionVirtual = false
        var next = settings
        next.virtualDisplay = effectiveSpec
        next.originalModes?["virtual"] = nil
        next.appliedModes?["virtual"] = nil
        try save(next)
    }

    nonisolated static let virtualTypeKey = "virtualDisplayType"

    /// The type "+ Add virtual display" creates: "desktop" (default) or "extra".
    var preferredVirtualType: String {
        SettingsStore.readDictionary(from: file)[Self.virtualTypeKey] as? String == "extra" ? "extra" : "desktop"
    }

    func setPreferredVirtualType(_ type: String) throws {
        var root = SettingsStore.readDictionary(from: file)
        root[Self.virtualTypeKey] = type
        try SettingsStore.writeDictionary(root, to: file)
    }

    /// The live virtual display's type, if there is one.
    var currentVirtualType: String? {
        monitor == nil ? nil : (sessionVirtual ? "desktop" : "extra")
    }

    /// Desktop -> extra: the session display (already released) stays as a saved, permanent display.
    func makeVirtualPermanent() throws {
        guard sessionVirtual, let id = monitor?.displayID, let mode = CGDisplayCopyDisplayMode(id) else { return }
        var next = settings
        next.virtualDisplay = VirtualSpec(width: mode.width, height: mode.height, hiDPI: mode.pixelWidth > mode.width)
        try save(next)
        sessionVirtual = false
        ForkLog.write("virtual display converted to an extra display")
    }

    /// Extra -> desktop: the permanent display stops being saved and becomes the session display.
    func makeVirtualSession() throws {
        guard !sessionVirtual, monitor != nil else { return }
        var next = settings
        next.virtualDisplay = nil
        next.originalModes?["virtual"] = nil
        next.appliedModes?["virtual"] = nil
        try save(next)
        sessionVirtual = true
        ForkLog.write("virtual display converted to the virtual desktop")
    }

    func setConsolidateEnabled(_ enabled: Bool) throws {
        var root = SettingsStore.readDictionary(from: file)
        root[Self.consolidateSettingKey] = enabled
        try SettingsStore.writeDictionary(root, to: file)
    }

    /// Off under XCTest: the tests stream from the first display in the list, which is the virtual
    /// desktop on a Mac that has it turned on, and setting that up turns this Mac's displays off.
    nonisolated static let isTestRun = NSClassFromString("XCTestCase") != nil
        || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil

    var consolidateEnabled: Bool {
        !Self.isTestRun && SettingsStore.readDictionary(from: file)[Self.consolidateSettingKey] as? Bool == true
    }

    var isConsolidated: Bool { !consolidated.isEmpty }

    /// Consolidation stays off after a local takeover until the Mac has had no local input for
    /// five minutes, so a viewer's automatic reconnect gets the physical displays.
    var consolidationSuspended: Bool {
        guard localTakeoverAt != nil else { return false }
        if LocalInputGuard.shared.secondsSinceLocalInput > 300 {
            localTakeoverAt = nil
            return false
        }
        return true
    }

    func noteLocalTakeover() { localTakeoverAt = Date() }

    /// Whether the display menu offers the session's virtual desktop. Not when a permanent
    /// virtual display (`tailremote display add`) exists: that one works as in stock TailRemote.
    var sessionModeAvailable: Bool {
        consolidateEnabled && !consolidationSuspended && (monitor == nil || sessionVirtual)
    }

    func setSessionSize(width: Int, height: Int, hiDPI: Bool) throws {
        let limit = hiDPI ? 4096 : 8192
        guard (1...limit).contains(width), (1...limit).contains(height) else {
            throw PlatformError("Display dimensions must be between 1 and \(limit) pixels per side.")
        }
        sessionSizeOverride = VirtualSpec(width: width, height: height, hiDPI: hiDPI)
    }

    /// The menu entry for the session display before it exists.
    func sessionRow() -> [String: Any] {
        let spec = sessionVirtualSpec
        let scale = spec.hiDPI ? 2 : 1
        return ["id": Self.sessionDisplayID, "name": "TailRemote Display",
                "width": spec.width, "height": spec.height,
                "pixelWidth": spec.width * scale, "pixelHeight": spec.height * scale, "refreshRate": 60,
                "primary": true, "isVirtual": true, "canRestore": false]
    }

    /// The size of the display created for a session when no virtual display exists.
    private var sessionVirtualSpec: VirtualSpec {
        if let sessionSizeOverride { return sessionSizeOverride }
        let dict = SettingsStore.readDictionary(from: file)[Self.consolidateSizeKey] as? [String: Any]
        return dict.flatMap { VirtualSpec(dictionary: $0) } ?? VirtualSpec(width: 1440, height: 900, hiDPI: true)
    }

    /// Removes the virtual display if it was created for a session, as Screen Sharing does.
    func removeSessionVirtual() {
        guard sessionVirtual, !isConsolidated, !configuringVirtual else { return }
        sessionVirtual = false
        if let id = monitor?.displayID { removedSessionVirtualIDs.insert(stableID(id)) }
        monitor = nil
        ForkLog.write("session virtual display removed")
    }

    /// Turns every physical display off so the virtual display is the only one left, and macOS
    /// gathers all windows there (as Screen Sharing does). Mirroring is the fallback, but there
    /// the Dock sizes itself to the largest display in the mirror set and ends up off screen.
    /// `.forAppOnly` makes WindowServer revert the change if TailRemote exits or crashes.
    @discardableResult
    func consolidate(beforeDisplaysOff: ((CGDirectDisplayID) async -> Void)? = nil) async -> Bool {
        // A release still in flight would undo this one as soon as it finishes.
        while releasing { try? await Task.sleep(for: .milliseconds(100)) }
        if isConsolidated {
            ForkLog.write("consolidate: already active")
            return true
        }
        guard consolidateEnabled, !configuringVirtual else {
            ForkLog.write("consolidate: skipped (enabled=\(consolidateEnabled), configuring=\(configuringVirtual))")
            return false
        }
        // Reconfiguring displays that are still waking leaves powerd thinking the display is
        // off, and it turns everything off ten seconds later, which stops the capture.
        await wakeDisplays()
        if monitor == nil {
            // No virtual display yet: create one for this session only (it isn't saved).
            let spec = sessionVirtualSpec
            do {
                _ = try await apply(spec)
                sessionVirtual = true
                if let id = monitor?.displayID { removedSessionVirtualIDs.remove(stableID(id)) }
                ForkLog.write("consolidate: created session virtual display \(spec.width)x\(spec.height)\(spec.hiDPI ? " HiDPI" : "")")
            } catch {
                ForkLog.write("consolidate: could not create virtual display: \(error.localizedDescription)")
                return false
            }
        }
        guard let vid = monitor?.displayID else { return false }
        let physical = NSScreen.screens.compactMap(\.platformDisplayID).filter { $0 != vid }
        guard !physical.isEmpty else {
            ForkLog.write("consolidate: no physical displays")
            return false
        }
        var saved: [CGDirectDisplayID: ConsolidatedDisplay] = [:]
        for pid in physical {
            let name = NSScreen.screens.first { $0.platformDisplayID == pid }?.localizedName ?? "Display"
            saved[pid] = ConsolidatedDisplay(key: stableID(pid), name: name, origin: CGDisplayBounds(pid).origin,
                                             mode: CGDisplayCopyDisplayMode(pid))
        }
        let virtualOrigin = CGDisplayBounds(vid).origin
        await beforeDisplaysOff?(vid)
        guard configureConsolidation(vid: vid, physical: physical, disable: true)
                || configureConsolidation(vid: vid, physical: physical, disable: false) else { return false }
        consolidated = saved
        consolidatedVirtualOrigin = virtualOrigin
        ForkLog.write("consolidate: \(physical.count) displays \(physical) onto virtual \(vid)")
        startKeepAwake()
        LocalInputGuard.shared.block()
        // Let WindowServer move the windows before capture starts.
        try? await Task.sleep(for: .milliseconds(500))
        // Displays vanishing makes Universal Control grab this Mac's keyboard and clicks, which
        // would also stop Escape from reaching the local input guard.
        LocalInputGuard.resetUniversalControl()
        return true
    }

    private func configureConsolidation(vid: CGDirectDisplayID, physical: [CGDirectDisplayID], disable: Bool) -> Bool {
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success else { return false }
        // The display at the global origin carries the menu bar and Dock.
        CGConfigureDisplayOrigin(config, vid, 0, 0)
        for pid in physical {
            if disable {
                let err = CGSConfigureDisplayEnabled(config, pid, false)
                if err != .success {
                    ForkLog.write("consolidate: could not turn off display \(pid) (\(err.rawValue))")
                    CGCancelDisplayConfiguration(config)
                    return false
                }
            } else {
                CGConfigureDisplayMirrorOfDisplay(config, pid, vid)
            }
        }
        let result = CGCompleteDisplayConfiguration(config, .forAppOnly)
        if result != .success {
            ForkLog.write("consolidate: \(disable ? "off" : "mirror") failed (\(result.rawValue))")
        }
        return result == .success
    }

    /// Undoes `consolidate()`: turns the physical displays back on (or un-mirrors them) and puts
    /// their origins and modes back, so macOS returns the windows to the displays they came from.
    /// With no session left the displays may already be asleep, and a configuration sent then is
    /// dropped, so this wakes them first and checks that they really came back.
    func releaseConsolidation() async {
        guard isConsolidated, !releasing else { return }
        releasing = true
        defer { releasing = false }
        // The person at the Mac gets the keyboard back as soon as the displays start coming back.
        LocalInputGuard.shared.unblock()
        let saved = consolidated
        // Step 1: turn the displays back on, on their own. Moving or un-mirroring a display that
        // is still off makes WindowServer reject the whole configuration (kCGErrorFailure).
        for attempt in 1...6 {
            await wakeDisplays()
            let off = saved.keys.filter { !activeDisplays().contains($0) }
            if off.isEmpty { break }
            // App-only first, so a crash still reverts it; per-session if WindowServer refuses that.
            let option: CGConfigureOption = attempt <= 2 ? .forAppOnly : .forSession
            var config: CGDisplayConfigRef?
            guard CGBeginDisplayConfiguration(&config) == .success else { return }
            for pid in off { _ = CGSConfigureDisplayEnabled(config, pid, true) }
            let result = CGCompleteDisplayConfiguration(config, option)
            try? await Task.sleep(for: .milliseconds(1500))
            let still = saved.keys.filter { !activeDisplays().contains($0) }
            ForkLog.write("release: enable attempt \(attempt) (\(option == .forAppOnly ? "app" : "session")) result \(result.rawValue), still off \(still)")
            if still.isEmpty { break }
            if attempt == 6 {
                ForkLog.write("release: gave up, displays \(still) still off")
                return
            }
        }
        // Step 2: un-mirror (mirroring fallback) and put every display back where it was.
        var config: CGDisplayConfigRef?
        if CGBeginDisplayConfiguration(&config) == .success {
            for (pid, display) in saved {
                if CGDisplayMirrorsDisplay(pid) != kCGNullDirectDisplay {
                    CGConfigureDisplayMirrorOfDisplay(config, pid, kCGNullDirectDisplay)
                }
                CGConfigureDisplayOrigin(config, pid, Int32(display.origin.x), Int32(display.origin.y))
            }
            if let vid = monitor?.displayID {
                CGConfigureDisplayOrigin(config, vid, Int32(consolidatedVirtualOrigin.x), Int32(consolidatedVirtualOrigin.y))
            }
            let result = CGCompleteDisplayConfiguration(config, .forAppOnly)
            ForkLog.write("release: layout result \(result.rawValue)")
            try? await Task.sleep(for: .milliseconds(500))
        }
        stopKeepAwake()
        consolidated = [:]
        var modes: [CGDirectDisplayID: CGDisplayMode] = [:]
        for (pid, display) in saved {
            if let mode = display.mode { modes[pid] = mode }
        }
        restoreSavedModes(modes)
        ForkLog.write("release: done")
        LocalInputGuard.resetUniversalControl()
    }

    private var keepAwakeTask: Task<Void, Never>?
    private var releasing = false

    /// With only the virtual display on, powerd doesn't count it as a lit display and turns the
    /// display off despite the session's display-sleep assertion. Regular user activity keeps it on.
    private func startKeepAwake() {
        keepAwakeTask?.cancel()
        keepAwakeTask = Task { @MainActor in
            while !Task.isCancelled {
                PlatformPower.wakeDisplay()
                try? await Task.sleep(for: .seconds(4))
            }
        }
    }

    private func stopKeepAwake() {
        keepAwakeTask?.cancel()
        keepAwakeTask = nil
    }

    /// Wakes the displays and waits (up to about 3 seconds) until the main display is awake.
    private func wakeDisplays() async {
        PlatformPower.wakeDisplay()
        for _ in 0..<30 {
            if CGDisplayIsAsleep(CGMainDisplayID()) == 0 && CGDisplayIsActive(CGMainDisplayID()) != 0 { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        try? await Task.sleep(for: .milliseconds(300))
    }

    /// True when `id` names a physical display that currently stands in for the virtual display.
    func isConsolidatedAlias(_ id: String) -> Bool {
        consolidated.values.contains { $0.key == id }
    }

    /// True when `id` names a session display that no longer exists (it resolves to the main display).
    func isRemovedSessionVirtual(_ id: String) -> Bool {
        removedSessionVirtualIDs.contains(id) && !NSScreen.screens.contains { $0.platformDisplayID.flatMap(stableID) == id }
    }

    /// True when the virtual display mirrors something, or something other than a
    /// consolidated physical display mirrors it.
    private func needsExtend(_ id: CGDirectDisplayID) -> Bool {
        if CGDisplayMirrorsDisplay(id) != kCGNullDirectDisplay { return true }
        return onlineDisplays().contains { CGDisplayMirrorsDisplay($0) == id && consolidated[$0] == nil }
    }

    func removeVirtual() throws {
        guard !configuringVirtual else { throw PlatformError("A virtual display change is in progress.", status: 409) }
        guard !isConsolidated else {
            throw PlatformError("The virtual display holds the consolidated desktop during a session.", status: 409)
        }
        var next = settings
        next.virtualDisplay = nil
        next.originalModes?["virtual"] = nil
        next.appliedModes?["virtual"] = nil
        try save(next)
        removeVirtualHook?()
        monitor = nil
        sessionVirtual = false
    }

    @inline(never)
    private func prepareVirtualApply(_ spec: VirtualSpec) throws -> (
        display: TVVirtualMonitor,
        bounds: [CGDirectDisplayID: CGRect],
        savedModes: [CGDirectDisplayID: CGDisplayMode],
        origin: CGPoint,
        appliedRefreshRate: Double
    ) {
        let limit = spec.hiDPI ? 4096 : 8192
        guard (1...limit).contains(spec.width), (1...limit).contains(spec.height) else {
            throw PlatformError("Display dimensions must be between 1 and \(limit) pixels per side.")
        }
        let desktop = enumeratedDisplayIDs().filter { $0 != monitor?.displayID }
        var bounds: [CGDirectDisplayID: CGRect] = [:]
        var savedModes: [CGDirectDisplayID: CGDisplayMode] = [:]
        var rightEdge: CGFloat = 0
        for pid in desktop {
            let rect = CGDisplayBounds(pid)
            bounds[pid] = rect
            if rect.maxX > rightEdge { rightEdge = rect.maxX }
            if let m = CGDisplayCopyDisplayMode(pid) { savedModes[pid] = m }
        }
        let origin = monitor.map { CGDisplayBounds($0.displayID).origin } ?? CGPoint(x: rightEdge, y: 0)
        guard let display = monitor ?? TVVirtualMonitor(name: "TailRemote Display") else {
            throw PlatformError("macOS could not activate the requested virtual display mode.")
        }
        let appliedRefreshRate = try Self.configureVirtualMonitor(
            width: spec.width,
            height: spec.height,
            hiDPI: spec.hiDPI,
            refreshRate: spec.refreshRate
        ) { width, height, hiDPI, rate in
            display.configure(width: UInt(width), height: UInt(height), hiDPI: hiDPI, refreshRate: CGFloat(rate))
        }
        return (display, bounds, savedModes, origin, appliedRefreshRate)
    }

    @inline(never)
    private func extendDisplay(_ id: CGDirectDisplayID, origin: CGPoint, bounds: [CGDirectDisplayID: CGRect]) throws {
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success else { throw PlatformError("Cannot configure displays.") }
        // A mirrored secondary is online but absent from NSScreen.screens.
        for other in onlineDisplays() where CGDisplayMirrorsDisplay(other) == id && consolidated[other] == nil {
            CGConfigureDisplayMirrorOfDisplay(config, other, kCGNullDirectDisplay)
            if let position = bounds[other]?.origin {
                CGConfigureDisplayOrigin(config, other, Int32(position.x), Int32(position.y))
            }
        }
        CGConfigureDisplayMirrorOfDisplay(config, id, kCGNullDirectDisplay)
        CGConfigureDisplayOrigin(config, id, Int32(origin.x), Int32(origin.y))
        guard CGCompleteDisplayConfiguration(config, .forSession) == .success else {
            throw PlatformError("Could not extend the desktop onto the virtual display.")
        }
    }

    @inline(never)
    private func restoreSavedModes(_ savedModes: [CGDirectDisplayID: CGDisplayMode]) {
        for (pid, savedMode) in savedModes {
            if let current = CGDisplayCopyDisplayMode(pid),
               current.ioDisplayModeID != savedMode.ioDisplayModeID {
                _ = CGDisplaySetDisplayMode(pid, savedMode, nil)
            }
        }
    }

    private func apply(_ spec: VirtualSpec) async throws -> Double {
        let prepared = try prepareVirtualApply(spec)
        let display = prepared.display
        let id = display.displayID
        let effectiveSpec = VirtualSpec(
            width: spec.width,
            height: spec.height,
            hiDPI: spec.hiDPI,
            refreshRate: prepared.appliedRefreshRate
        )
        try extendDisplay(id, origin: prepared.origin, bounds: prepared.bounds)
        var mode = try await publishedMode(for: effectiveSpec, on: id)
        if needsExtend(id) { try extendDisplay(id, origin: prepared.origin, bounds: prepared.bounds) }
        if CGDisplayCopyDisplayMode(id)?.ioDisplayModeID != mode.ioDisplayModeID {
            var lastResult: CGError = .success
            for attempt in 0..<5 {
                if attempt > 0 {
                    try await Task.sleep(nanoseconds: 100_000_000)
                    if needsExtend(id) { try extendDisplay(id, origin: prepared.origin, bounds: prepared.bounds) }
                    mode = try await publishedMode(for: effectiveSpec, on: id)
                    if CGDisplayCopyDisplayMode(id)?.ioDisplayModeID == mode.ioDisplayModeID {
                        lastResult = .success
                        break
                    }
                }
                lastResult = CGDisplaySetDisplayMode(id, mode, nil)
                if lastResult == .success { break }
            }
            guard lastResult == .success else {
                throw PlatformError("macOS could not activate the requested virtual display mode.")
            }
        }
        // WindowServer can restore a saved mirror relationship when the mode appears.
        if needsExtend(id) { try extendDisplay(id, origin: prepared.origin, bounds: prepared.bounds) }
        // WindowServer remembers display modes per display-set combination and can revert
        // a physical display's custom resolution when the virtual display comes online.
        restoreSavedModes(prepared.savedModes)
        monitor = display
        return prepared.appliedRefreshRate
    }

    private func activeDisplays() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return [] }
        return Array(ids.prefix(Int(count)))
    }

    private func onlineDisplays() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return [] }
        return Array(ids.prefix(Int(count)))
    }

    private func enumeratedDisplayIDs() -> [CGDirectDisplayID] {
        var ids: [CGDirectDisplayID] = []
        var seen: Set<CGDirectDisplayID> = []
        for id in activeDisplays() where CGDisplayMirrorsDisplay(id) == kCGNullDirectDisplay {
            if seen.insert(id).inserted {
                ids.append(id)
            }
        }
        if ids.isEmpty {
            for id in NSScreen.screens.compactMap(\.platformDisplayID) where seen.insert(id).inserted {
                ids.append(id)
            }
        }
        let mainID = CGMainDisplayID()
        if let mainIndex = ids.firstIndex(of: mainID), mainIndex > 0 {
            ids.remove(at: mainIndex)
            ids.insert(mainID, at: 0)
        }
        if let virtualID = activeVirtualDisplayID, !seen.contains(virtualID),
           onlineDisplays().contains(virtualID) || displayModeProvider?(virtualID) != nil {
            ids.append(virtualID)
        }
        return ids
    }

    private func publishedMode(for spec: VirtualSpec, on id: CGDirectDisplayID) async throws -> CGDisplayMode {
        let scale = spec.hiDPI ? 2 : 1
        func lookup(requireRateMatch: Bool) -> CGDisplayMode? {
            let matches = PlatformDisplayMode.available(on: id).filter {
                $0.width == spec.width && $0.height == spec.height &&
                $0.pixelWidth == spec.width * scale && $0.pixelHeight == spec.height * scale
            }
            let usable = matches.filter { $0.isUsableForDesktopGUI() }
            let pool = usable.isEmpty ? matches : usable
            if let exactRate = pool.first(where: { abs($0.refreshRate - spec.refreshRate) < 1.0 }) {
                return exactRate
            }
            if requireRateMatch {
                return spec.refreshRate <= 60.0 ? pool.first(where: { $0.refreshRate == 0 }) : nil
            }
            return pool.first
        }
        if let mode = lookup(requireRateMatch: true) { return mode }

        let (changes, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let observer = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                                               object: nil, queue: .main) { _ in continuation.yield(()) }
        let timeout = Task {
            try? await Task.sleep(for: .seconds(3))
            continuation.finish()
        }
        defer {
            NotificationCenter.default.removeObserver(observer)
            timeout.cancel()
        }
        for await _ in changes {
            if let mode = lookup(requireRateMatch: true) { return mode }
        }
        if let mode = lookup(requireRateMatch: true) ?? lookup(requireRateMatch: false) { return mode }
        let available = PlatformDisplayMode.available(on: id).map { "\($0.width)×\($0.height)@\($0.pixelWidth)" }
        throw PlatformError("macOS did not publish \(spec.width) × \(spec.height) at \(scale)×. Available modes: \(available.joined(separator: ", ")).")
    }

    private func save(_ next: Settings) throws {
        var root = SettingsStore.readDictionary(from: file)
        root["virtualDisplay"] = next.virtualDisplay?.dictionary
        root["originalModes"] = next.originalModes?.mapValues(\.dictionary)
        root["appliedModes"] = next.appliedModes?.mapValues(\.dictionary)
        try SettingsStore.writeDictionary(root, to: file)
        settings = next
    }

    func stableID(_ id: CGDirectDisplayID) -> String {
        if id == activeVirtualDisplayID { return "virtual" }
        if onlineDisplays().contains(id),
           let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() {
            let s = (CFUUIDCreateString(nil, uuid) as String).lowercased()
            if s != "00000000-0000-0000-0000-000000000000" { return s }
        }
        return "display-\(id)"
    }

    func resolve(_ id: String) -> CGDirectDisplayID? {
        if id == "main" {
            let main = CGMainDisplayID()
            return main != kCGNullDirectDisplay ? main : enumeratedDisplayIDs().first
        }
        if id == "virtual" { return activeVirtualDisplayID }
        if id == Self.sessionDisplayID {
            // Without a session display (session mode off, or taken back at the Mac) the viewer
            // gets the main display.
            if sessionVirtual, let vid = activeVirtualDisplayID { return vid }
            return CGMainDisplayID()
        }
        // A consolidated physical display now shows the virtual display's contents.
        if consolidated.values.contains(where: { $0.key == id }) { return activeVirtualDisplayID }
        if let found = enumeratedDisplayIDs().first(where: { stableID($0) == id }) { return found }
        if removedSessionVirtualIDs.contains(id) { return CGMainDisplayID() }
        return nil
    }

    func match(_ id: CGDirectDisplayID, width: Int, height: Int, hiDPI: Bool, refreshRate: Double? = nil) async throws {
        let key = stableID(id)
        guard width > 0, height > 0 else { throw PlatformError("The display size must be positive.", status: 400) }
        if id == activeVirtualDisplayID {
            let normalized = try Self.validatedVirtualLogicalSize(width: width, height: height, hiDPI: hiDPI)
            guard let current = currentMode(for: id) else {
                throw PlatformError("This display is unavailable.", status: 404)
            }
            let scale = hiDPI ? 2 : 1
            let currentRate = Self.resolvedVirtualRefreshRate(current.refreshRate)
            let targetRate = refreshRate.map(Self.resolvedVirtualRefreshRate) ?? currentRate
            if (normalized.width, normalized.height) == (current.width, current.height),
               current.pixelWidth == current.width * scale && current.pixelHeight == current.height * scale,
               abs(currentRate - targetRate) < 0.1 { return }
            let spec = VirtualSpec(width: normalized.width, height: normalized.height, hiDPI: hiDPI, refreshRate: targetRate)
            _ = try await applyVirtual(spec)
            let next = recordingOriginal(current, applied: currentMode(for: id), for: key)
            try save(next)
            return
        }

        guard let current = CGDisplayCopyDisplayMode(id) else {
            throw PlatformError("This display is unavailable.", status: 404)
        }
        guard let target = PlatformDisplayMode.matching(on: id, current: current, width: width, height: height, hiDPI: hiDPI) else {
            throw PlatformError("Unsupported display mode", status: 422)
        }
        if target.ioDisplayModeID == current.ioDisplayModeID { return }
        // The physical change lasts for the login session, including restarts.
        try save(recordingOriginal(PlatformDisplayMode(current), applied: PlatformDisplayMode(target), for: key))
        try PlatformDisplayMode.set(target, on: id)
    }

    private func recordingOriginal(_ mode: PlatformDisplayMode, applied: PlatformDisplayMode? = nil, for key: String) -> Settings {
        var next = settings
        var originals = next.originalModes ?? [:]
        if originals[key] == nil { originals[key] = mode }
        next.originalModes = originals
        if let applied {
            var appliedMap = next.appliedModes ?? [:]
            appliedMap[key] = applied
            next.appliedModes = appliedMap
        }
        return next
    }

    func restorePhysicalModes() {
        guard let originals = settings.originalModes, !originals.isEmpty else { return }
        for key in originals.keys where key != "virtual" {
            guard let id = resolve(key), id != activeVirtualDisplayID,
                  let current = CGDisplayCopyDisplayMode(id),
                  let original = settings.originalModes?[key] else { continue }
            if let applied = settings.appliedModes?[key], !applied.matches(current) {
                var next = settings
                next.originalModes?[key] = nil
                next.appliedModes?[key] = nil
                try? save(next)
                continue
            }
            if !original.matches(current) {
                guard let target = original.restored(from: PlatformDisplayMode.available(on: id)) else { continue }
                guard (try? PlatformDisplayMode.set(target, on: id)) != nil else { continue }
            }
            var next = settings
            next.originalModes?[key] = nil
            next.appliedModes?[key] = nil
            try? save(next)
        }
    }

    func restoreMatchedModes() async {
        restorePhysicalModes()
        guard let id = activeVirtualDisplayID, settings.originalModes?["virtual"] != nil else { return }
        try? await restoreMode(id, onlyIfUnchanged: true)
    }

    func restoreMode(_ id: CGDirectDisplayID, onlyIfUnchanged: Bool = false) async throws {
        let key = stableID(id)
        guard let current = currentMode(for: id) else {
            throw PlatformError("This display is unavailable.", status: 404)
        }
        guard let original = settings.originalModes?[key] else { return }
        if onlyIfUnchanged, let applied = settings.appliedModes?[key], !applied.matches(current) {
            var next = settings
            next.originalModes?[key] = nil
            next.appliedModes?[key] = nil
            try save(next)
            return
        }
        var restoredVirtual: VirtualSpec?
        if !original.matches(current) {
            if id == activeVirtualDisplayID {
                let spec = VirtualSpec(
                    width: original.width,
                    height: original.height,
                    hiDPI: original.pixelWidth > original.width,
                    refreshRate: original.refreshRate
                )
                let appliedRate = try await applyVirtual(spec)
                restoredVirtual = VirtualSpec(
                    width: spec.width,
                    height: spec.height,
                    hiDPI: spec.hiDPI,
                    refreshRate: appliedRate
                )
            } else {
                guard let target = original.restored(from: PlatformDisplayMode.available(on: id)) else {
                    throw PlatformError("This display no longer offers its original mode.", status: 422)
                }
                try PlatformDisplayMode.set(target, on: id)
            }
        }
        var next = settings
        if let restoredVirtual { next.virtualDisplay = restoredVirtual }
        next.originalModes?[key] = nil
        next.appliedModes?[key] = nil
        try save(next)
    }

    func row(_ id: CGDirectDisplayID, name: String? = nil) -> [String: Any]? {
        guard let mode = currentMode(for: id) else { return nil }
        let key = stableID(id)
        let virtual = id == activeVirtualDisplayID
        let name = name ?? NSScreen.screens.first { $0.platformDisplayID == id }?.localizedName
        let cgMode = CGDisplayCopyDisplayMode(id)
        let swap = cgMode.map { PlatformDisplayMode.swapsAxes(display: id, mode: $0) } ?? false
        var info: [String: Any] = [
            "id": key, "name": name ?? (virtual ? "TailRemote Display" : "Display"),
            "width": swap ? mode.height : mode.width, "height": swap ? mode.width : mode.height,
            "pixelWidth": swap ? mode.pixelHeight : mode.pixelWidth,
            "pixelHeight": swap ? mode.pixelWidth : mode.pixelHeight, "refreshRate": mode.refreshRate,
            "hdr": MediaColor.supportsHDR(id),
            "primary": id == CGMainDisplayID(), "isVirtual": virtual,
            "canRestore": settings.originalModes?[key].map { !$0.matches(mode) } ?? false,
        ]
        if !virtual, let cgMode {
            info["modes"] = PlatformDisplayMode.compatibleModes(on: id, current: cgMode)
        } else if virtual && sessionVirtual {
            info["id"] = Self.sessionDisplayID
            info["name"] = "TailRemote Display"
        }
        return info
    }

    func list() -> [[String: Any]] {
        var screenNames: [CGDirectDisplayID: String] = [:]
        for screen in NSScreen.screens {
            if let displayID = screen.platformDisplayID {
                screenNames[displayID] = screen.localizedName
            }
        }
        var rows = enumeratedDisplayIDs().compactMap { id in
            row(id, name: screenNames[id])
        }
        if isConsolidated {
            // The physical displays are off but stay in the menu: choosing one leaves the
            // virtual desktop and turns them back on.
            for display in consolidated.values.sorted(by: { $0.origin.x < $1.origin.x })
            where !rows.contains(where: { $0["id"] as? String == display.key }) {
                var off: [String: Any] = ["id": display.key, "name": display.name + " (off)",
                                          "primary": false, "isVirtual": false, "canRestore": false]
                if let mode = display.mode {
                    off["width"] = mode.width; off["height"] = mode.height
                    off["pixelWidth"] = mode.pixelWidth; off["pixelHeight"] = mode.pixelHeight
                    off["refreshRate"] = mode.refreshRate
                }
                rows.append(off)
            }
        } else if sessionModeAvailable && monitor == nil {
            rows.insert(sessionRow(), at: 0)
        }
        if isConsolidated && !consolidateEnabled {
            // Turned off mid-session: the display that was main before the session is the way back.
            let mainKey = consolidated.values.first { $0.origin == .zero }?.key
            for i in rows.indices { rows[i]["primary"] = rows[i]["id"] as? String == mainKey }
        } else if isConsolidated || (sessionModeAvailable && monitor == nil) {
            // The session display is the default choice for a new viewer.
            for i in rows.indices { rows[i]["primary"] = rows[i]["id"] as? String == Self.sessionDisplayID }
        }
        return rows
    }
}

private extension NSScreen {
    var platformDisplayID: CGDirectDisplayID? {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }
}

struct PlatformError: LocalizedError {
    var errorDescription: String?
    var status: Int
    init(_ message: String, status: Int = 500) { errorDescription = message; self.status = status }
}
