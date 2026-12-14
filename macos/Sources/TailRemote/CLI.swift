import AppKit
import Foundation
import ServiceManagement

/// Agent- and script-friendly CLI entrypoint embedded inside the TailRemote binary.
/// Invoked when the executable receives a known subcommand (e.g. `tailremote status`).
enum TailRemoteCLI {
    private static let subcommands = [
        "start", "stop", "url", "status", "update", "display", "direct", "consolidate", "services", "wake", "help", "--help", "-h"
    ]

    static func shouldHandle(_ args: [String]) -> Bool {
        guard args.count >= 2 else { return false }
        let first = args[1]
        if first == "--daemon" || first == "--headless" || first.hasPrefix("-psn_") {
            return false
        }
        return subcommands.contains(first)
    }

    static func activateExistingIfRunning() {
        let myPID = ProcessInfo.processInfo.processIdentifier
        let existing = NSRunningApplication
            .runningApplications(withBundleIdentifier: "com.reddawn.tailremote")
            .contains { $0.processIdentifier != myPID }
        guard existing else { return }
        let appURL = resolveAppBundleURL()
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        proc.arguments = ["-a", appURL.path]
        try? proc.run()
        proc.waitUntilExit()
        exit(proc.terminationStatus)
    }

    static func run(_ args: [String]) -> Never {
        let cmd = args[1]
        let rest = Array(args.dropFirst(2))

        let code: Int32
        switch cmd {
        case "help", "--help", "-h":
            printHelp()
            code = 0
        case "start":
            code = runStart(args: rest)
        case "stop":
            code = runStop()
        case "url":
            code = runURL()
        case "status":
            code = runStatus()
        case "update":
            code = runUpdate()
        case "display":
            code = runDisplay(args: rest)
        case "direct":
            code = runDirect(args: rest)
        case "consolidate":
            code = runConsolidate(args: rest)
        case "services":
            code = runServices(args: rest)
        case "wake":
            code = runWake(args: rest)
        default:
            printHelp()
            code = 2
        }
        exit(code)
    }

    private static func printHelp() {
        out("""
        TailRemote - Remote desktop over Tailscale

        Usage:
          tailremote                         Open the TailRemote desktop window
          tailremote start [--headless]      Launch host in background and wait until ready
          tailremote stop                    Stop the running TailRemote host
          tailremote status                  Show host status, URL, displays, and online peers
          tailremote url                     Print this device's HTTPS remote desktop URL
          tailremote update                  Check for updates and install if available
          tailremote display add --width W --height H [--hidpi]
                                             Create a virtual display
          tailremote display remove          Remove the virtual display
          tailremote direct on [--port N]    Enable Direct Network (LAN / VPN) listener
          tailremote direct off              Disable Direct Network listener
          tailremote direct rotate-token     Generate a new Direct Network access token
          tailremote services [register|unregister]
                                             Launch at login / remote unlock status; re-registering
                                             fixes them after the app's signature changes
          tailremote consolidate on [--width W --height H [--hidpi]] | off
                                             The display menu offers TailRemote Display (default):
                                             a virtual desktop sized to the viewer's screen with
                                             every window on it and the Mac's own displays off,
                                             or the physical displays. Escape at the Mac takes it
                                             back. --width/--height set the size for viewers
                                             that don't send their screen size
          tailremote wake <peer|mac>         Send Wake-on-LAN packet to an offline peer or MAC
          tailremote --help                  Show this help message

        Troubleshooting & agent guide: https://tailremote.com/SKILL.md
        """)
    }

    // MARK: - Commands

    private static func runStart(args: [String]) -> Int32 {
        if let status = fetchStatus(), status["url"] as? String != nil {
            return emitStatus(status, includePeers: false)
        }

        let appURL = resolveAppBundleURL()
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        // CLI start defaults to headless so agents and scripts never steal window focus.
        proc.arguments = ["-g", "-a", appURL.path, "--args", "--headless"]
        do {
            try proc.run()
            proc.waitUntilExit()
        } catch {
            return fail("Could not launch TailRemote: \(error.localizedDescription)")
        }

        // Wait up to 15 seconds for HTTP server + Tailscale Serve URL to become ready.
        var lastStatus: [String: Any]?
        for _ in 0..<60 {
            if let status = fetchStatus() {
                lastStatus = status
                if let url = status["url"] as? String, !url.isEmpty {
                    return emitStatus(status, includePeers: false)
                }
                if let err = status["networkError"] as? String, !err.isEmpty {
                    return emitStatus(status, includePeers: false)
                }
            }
            Thread.sleep(forTimeInterval: 0.25)
        }
        if let lastStatus {
            return emitStatus(lastStatus, includePeers: false)
        }
        return fail("Timed out waiting for TailRemote host on 127.0.0.1:17581.")
    }

    private static func runStop() -> Int32 {
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: "com.reddawn.tailremote")
        let myPID = ProcessInfo.processInfo.processIdentifier
        var stopped = 0
        for app in running where app.processIdentifier != myPID {
            if app.terminate() { stopped += 1 }
        }
        out(stopped > 0 ? "Stopped TailRemote." : "TailRemote is not running.")
        return 0
    }

    private static func runURL() -> Int32 {
        guard let status = fetchStatus() else {
            return fail("TailRemote is not running. Run `tailremote start` first.")
        }
        guard let url = status["url"] as? String, !url.isEmpty else {
            let reason = (status["networkError"] as? String) ?? "Tailscale HTTPS URL is not ready yet."
            return fail(reason)
        }
        out(url)
        return 0
    }

    private static func runStatus() -> Int32 {
        guard let status = fetchStatus() else {
            fputs("Status:   Not running\n", stderr)
            let peers = discoverPeerLines()
            if let error = peers.error, !error.isEmpty {
                fputs("Peers:    unavailable (\(error))\n", stderr)
            } else if peers.lines.isEmpty {
                fputs("Peers:    none\n", stderr)
            } else {
                printSection("Peers:", peers.lines, stream: stderr)
            }
            fputs("\nAction required:\n  - TailRemote is not running. Run `tailremote start`.\n", stderr)
            return 1
        }
        return emitStatus(status, includePeers: true)
    }

    private static func runUpdate() -> Int32 {
        let checkResult = localRequest(method: "POST", path: "/api/update/check", body: nil, timeout: 15)
        switch checkResult {
        case .notRunning:
            return fail("TailRemote is not running. Run `tailremote start` first.")
        case .transportError(let message):
            return fail(message)
        case .response(let code, let data):
            guard code == 200, let data,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return fail(extractError(data) ?? "Could not check for updates.")
            }
            if (obj["ok"] as? Bool) == false {
                let err = (obj["error"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                return fail((err?.isEmpty == false ? err! : "Could not check for updates."))
            }
            let update = obj["update"] as? [String: Any]
            let current = (update?["current"] as? String) ?? ""
            let available = (update?["available"] as? String) ?? ""
            let state = (update?["state"] as? String) ?? "idle"
            if available.isEmpty || available == current || state == "idle" {
                out(current.isEmpty ? "Up to date." : "Up to date (\(current)).")
                return 0
            }

            let installResult = localRequest(method: "POST", path: "/api/update/install", body: nil, timeout: 15)
            switch installResult {
            case .notRunning:
                return fail("TailRemote is not running. Run `tailremote start` first.")
            case .transportError(let message):
                return fail(message)
            case .response(let installCode, let installData):
                guard installCode == 200 else {
                    return fail(extractError(installData) ?? "Could not start update.")
                }
                out("Updating \(current) -> \(available)...")
                return 0
            }
        }
    }

    private static func discoverPeerLines() -> (lines: [String], error: String?) {
        let sem = DispatchSemaphore(value: 0)
        var lines: [String] = []
        var discoveryError: String?
        Task {
            do {
                let nodes = try await TSAccess.peers()
                let peers = try await PeerDiscovery.discover(recent: [:])
                var byID: [String: TSAccess.Node] = [:]
                for n in nodes { byID[n.ID] = n }
                lines = peers.compactMap { peer -> String? in
                    let node = byID[peer.id]
                    let url = node?.url?.absoluteString ?? ""
                    var meta: [String] = []
                    if let os = node?.OS, !os.isEmpty { meta.append(os) }
                    meta.append(peer.available ? "online" : "offline")
                    if peer.available {
                        let path = peer.networkPath ?? ""
                        let ms = peer.latencyMs.map { "\($0)ms" } ?? ""
                        let route = [path, ms].filter { !$0.isEmpty }.joined(separator: " ")
                        if !route.isEmpty { meta.append(route) }
                    }
                    let summary = "\(peer.name) (\(meta.joined(separator: ", ")))"
                    return url.isEmpty ? summary : "\(summary): \(url)"
                }
            } catch {
                discoveryError = error.localizedDescription
            }
            sem.signal()
        }
        sem.wait()
        return (lines, discoveryError)
    }

    private static func runDisplay(args: [String]) -> Int32 {
        guard let action = args.first else {
            return fail("Usage: tailremote display add --width W --height H [--hidpi] | remove")
        }
        switch action {
        case "add":
            let width = intFlag("--width", in: args) ?? 1920
            let height = intFlag("--height", in: args) ?? 1080
            let hiDPI = args.contains("--hidpi")
            let body: [String: Any] = ["width": width, "height": height, "hiDPI": hiDPI]
            let result = localRequest(method: "POST", path: "/api/displays", body: body)
            guard case .response(let code, let data) = result, code == 200, let data,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                if case .transportError(let msg) = result { return fail(msg) }
                if case .response(_, let data) = result, let err = extractError(data) { return fail(err) }
                return fail("Could not create virtual display.")
            }
            let w = obj["width"] as? Int ?? width
            let h = obj["height"] as? Int ?? height
            let pw = obj["pixelWidth"] as? Int ?? w
            let ph = obj["pixelHeight"] as? Int ?? h
            out("Display:  \(w)x\(h) (\(pw)x\(ph) px)")
            return 0

        case "remove":
            guard let status = fetchStatus(),
                  let displays = status["displays"] as? [[String: Any]],
                  let virtual = displays.first(where: { ($0["isVirtual"] as? Bool) == true }),
                  let id = virtual["id"] as? String else {
                return fail("No virtual display is active.")
            }
            let result = localRequest(method: "DELETE", path: "/api/displays/\(id)", body: nil)
            guard case .response(let code, _) = result, code == 200 else {
                if case .transportError(let msg) = result { return fail(msg) }
                if case .response(_, let data) = result, let err = extractError(data) { return fail(err) }
                return fail("Could not remove virtual display.")
            }
            out("Display:  removed")
            return 0

        default:
            return fail("Unknown display subcommand: \(action)")
        }
    }

    /// `tailremote services [register|unregister]`: login item and Lock Screen daemon status, with real errors.
    private static func runServices(args: [String]) -> Int32 {
        func name(_ s: SMAppService.Status) -> String {
            switch s {
            case .notRegistered: return "not registered"
            case .enabled: return "enabled"
            case .requiresApproval: return "requires approval (System Settings > General > Login Items)"
            case .notFound: return "not found"
            @unknown default: return "unknown (\(s.rawValue))"
            }
        }
        let services: [(String, SMAppService)] = [
            ("Launch at login", .mainApp),
            ("Remote unlock daemon", .daemon(plistName: "com.reddawn.tailremote.daemon.plist")),
        ]
        var code: Int32 = 0
        for (label, service) in services {
            if let action = args.first {
                do {
                    if action == "register" { try service.register() }
                    else if action == "unregister" { try service.unregister() }
                } catch {
                    let ns = error as NSError
                    print("\(label): \(action) failed: \(ns.domain) \(ns.code) \(ns.localizedDescription)")
                    code = 1
                }
            }
            print("\(label): \(name(service.status))")
        }
        return code
    }

    private static func runConsolidate(args: [String]) -> Int32 {
        guard let action = args.first, action == "on" || action == "off" else {
            return fail("Usage: tailremote consolidate on [--width W --height H [--hidpi]] | off")
        }
        // The host reads this setting when each session starts, so no restart is needed.
        var root = SettingsStore.readDictionary()
        root[PlatformDisplays.consolidateSettingKey] = action == "on"
        if action == "on", let width = intFlag("--width", in: args), let height = intFlag("--height", in: args) {
            root[PlatformDisplays.consolidateSizeKey] = ["width": width, "height": height, "hiDPI": args.contains("--hidpi")]
        }
        do {
            try SettingsStore.writeDictionary(root)
        } catch {
            return fail(error.localizedDescription)
        }
        out(action == "on"
            ? "Consolidate: on. Each session gets its own virtual display with every window on it, removed again when the last viewer leaves."
            : "Consolidate: off.")
        return 0
    }

    private static func runDirect(args: [String]) -> Int32 {
        guard let action = args.first else {
            return fail("Usage: tailremote direct on [--port N] | off | rotate-token")
        }
        var payload: [String: Any] = [:]
        switch action {
        case "on":
            payload["enabled"] = true
            if let port = intFlag("--port", in: args) {
                payload["port"] = port
            }
        case "off":
            payload["enabled"] = false
        case "rotate-token":
            payload["rotateToken"] = true
        default:
            return fail("Unknown direct subcommand: \(action)")
        }

        let result = localRequest(method: "POST", path: "/api/direct", body: payload, timeout: 10)
        switch result {
        case .notRunning:
            // Host is not running; persist directly to settings.json for next launch.
            var cfg = SettingsStore.loadDirectNetwork()
            if let enabled = payload["enabled"] as? Bool { cfg.enabled = enabled }
            if let port = payload["port"] as? Int {
                guard (1024...65535).contains(port), port != Int(TSAccess.localPort), port != TSAccess.remotePort else {
                    return fail("Direct port must be between 1024 and 65535 (excluding 7443 and 17581).")
                }
                cfg.port = UInt16(port)
            }
            if (payload["rotateToken"] as? Bool) == true || (cfg.enabled && cfg.token.isEmpty) {
                cfg.token = DirectNetworkConfig.generateToken()
            }
            do {
                try SettingsStore.saveDirectNetwork(cfg)
            } catch {
                return fail(error.localizedDescription)
            }
            let ifaces = DirectNetwork.interfaces()
            let urls = ifaces.map { DirectNetwork.shareURL(ip: $0.address, port: cfg.port, token: cfg.token) }
            out("Direct:   \(cfg.enabled ? "enabled" : "disabled") (port \(cfg.port); starts on next `tailremote start`)")
            if cfg.enabled, !urls.isEmpty { printSection("URLs:", urls) }
            return 0
        case .transportError(let message):
            return fail(message)
        case .response(let code, let data):
            guard code == 200, let data,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return fail(extractError(data) ?? "Could not update Direct Network settings.")
            }
            let enabled = (obj["enabled"] as? Bool) == true
            let port = obj["port"] as? Int ?? Int(DirectNetworkConfig.defaultPort)
            out("Direct:   \(enabled ? "enabled" : "disabled") (port \(port))")
            if enabled, let urls = obj["urls"] as? [String], !urls.isEmpty { printSection("URLs:", urls) }
            return 0
        }
    }

    private static func runWake(args: [String]) -> Int32 {
        var target: String?
        var broadcastOverride: String?
        var i = 0
        while i < args.count {
            let arg = args[i]
            if arg == "--broadcast" {
                guard i + 1 < args.count else {
                    return fail("Missing IPv4 address after --broadcast.")
                }
                broadcastOverride = args[i + 1]
                i += 2
            } else if arg == "--help" || arg == "-h" {
                out("Usage: tailremote wake <peer|mac> [--broadcast <ip>]")
                return 0
            } else if arg.hasPrefix("-") {
                return fail("Unknown flag: \(arg)")
            } else if target == nil {
                target = arg
                i += 1
            } else {
                return fail("Unexpected argument: \(arg)")
            }
        }
        guard let target, !target.isEmpty else {
            return fail("Usage: tailremote wake <peer|mac> [--broadcast <ip>]")
        }
        if let broadcastOverride, !WakeOnLAN.isValidBroadcastIPv4(broadcastOverride) {
            return fail("Invalid broadcast IPv4 address: \(broadcastOverride)")
        }

        let cached = WakeOnLAN.findCachedPeer(matching: target)
        let targetInterfaces = WakeOnLAN.resolveInterfaces(for: target, cached: cached)
        let rawMAC = WakeOnLAN.normalizeMAC(target)
        let localName = Host.current().localizedName ?? "this Mac"

        if targetInterfaces.isEmpty {
            if let rawMAC {
                do {
                    try WakeOnLAN.sendMagicPacket(mac: rawMAC, broadcast: broadcastOverride)
                    out("Wake packet sent via \(localName) (\(rawMAC)).")
                    return 0
                } catch {
                    return fail(error.localizedDescription)
                }
            }
            return fail("No cached MAC address found for '\(target)'. Run `tailremote status` while the peer is online first, or pass a MAC address (XX:XX:XX:XX:XX:XX).")
        }

        let sem = DispatchSemaphore(value: 0)
        var wakeResult: WakeResult?
        var wakeError: String?
        Task {
            do {
                let localLANs = WakeOnLAN.activeLANInterfaces()
                let hasLocalMatch = targetInterfaces.contains {
                    WakeOnLAN.matchesSubnet(interfaces: localLANs, subnet: $0.subnet, ip: $0.ip)
                }
                let onlinePeers = hasLocalMatch ? [] : ((try? await PeerDiscovery.discover(recent: [:])) ?? [])
                wakeResult = try await WakeOnLAN.wakeInterfaces(
                    targetInterfaces,
                    broadcastOverride: broadcastOverride,
                    onlinePeers: onlinePeers,
                    localDeviceName: localName,
                    localLANs: localLANs
                )
            } catch {
                wakeError = error.localizedDescription
            }
            sem.signal()
        }
        sem.wait()

        if let wakeError {
            return fail(wakeError)
        }
        if let wakeResult {
            out("Wake packet sent via \(wakeResult.via) (\(wakeResult.mac)).")
            return 0
        }
        return fail("Could not send Wake-on-LAN packet.")
    }

    // MARK: - Helpers

    private static func emitStatus(_ status: [String: Any], includePeers: Bool) -> Int32 {
        let screenRecording = (status["screenRecording"] as? Bool) == true
        let accessibility = (status["accessibility"] as? Bool) == true
        let url = status["url"] as? String
        let networkError = status["networkError"] as? String
        let displays = status["displays"] as? [[String: Any]] ?? []
        let direct = status["direct"] as? [String: Any]
        let directEnabled = (direct?["enabled"] as? Bool) == true
        let directURLs = direct?["urls"] as? [String] ?? []
        let directPort = direct?["port"] as? Int ?? Int(DirectNetworkConfig.defaultPort)
        let update = status["update"] as? [String: Any]
        let version = (update?["current"] as? String) ?? (update?["currentVersion"] as? String)
        let availableVersion = update?["available"] as? String

        var actions: [String] = []
        if !screenRecording {
            actions.append("Enable Screen Recording for TailRemote in System Settings -> Privacy & Security -> Screen Recording.")
        }
        if !accessibility {
            actions.append("Enable Accessibility for TailRemote in System Settings -> Privacy & Security -> Accessibility.")
        }
        let tailscaleReady = url?.isEmpty == false && networkError == nil
        let directReady = directEnabled && direct?["listening"] as? Bool == true && !directURLs.isEmpty && direct?["error"] == nil
        if !tailscaleReady && !directReady {
            actions.append((direct?["error"] as? String) ?? networkError ?? "Connect Tailscale and enable HTTPS on your tailnet, or enable Direct Network (`tailremote direct on`).")
        }
        if displays.isEmpty {
            actions.append("No display detected. Run `tailremote display add --width 1920 --height 1080 --hidpi` to create a virtual display.")
        }

        let ready = actions.isEmpty
        var hints: [String] = []
        if let sessions = status["sessions"] as? [[String: Any]] {
            var relayedRegions: [String] = []
            for sess in sessions {
                guard let path = sess["networkPath"] as? String, path.hasPrefix("relay:") else { continue }
                let region = String(path.dropFirst(6)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !relayedRegions.contains(region) { relayedRegions.append(region) }
            }
            relayedRegions = relayedRegions.insertionSorted(by: <)
            if !relayedRegions.isEmpty {
                let label = relayedRegions.compactMap { $0.isEmpty ? nil : $0 }.joined(separator: ", ")
                let derp = label.isEmpty ? "DERP" : "DERP (\(label))"
                hints.append("Active session is relayed via \(derp). Run `tailscale netcheck` and check proxy bypass (Tailscale app, 100.64.0.0/10, fd7a:115c:a1e0::/48), IPv6, or router UPnP/NAT-PMP.")
            }
        }

        let name = status["name"] as? String ?? "Mac"
        out("Device:   \(name)")
        if let version, !version.isEmpty {
            if let availableVersion, !availableVersion.isEmpty, availableVersion != version {
                out("Version:  \(version) (\(availableVersion) available; run `tailremote update`)")
            } else {
                out("Version:  \(version)")
            }
        }
        let osVer = ProcessInfo.processInfo.operatingSystemVersion
        let osStr = "\(osVer.majorVersion).\(osVer.minorVersion).\(osVer.patchVersion)"
        #if arch(arm64)
        let arch = "arm64"
        #elseif arch(x86_64)
        let arch = "x86_64"
        #else
        let arch = "unknown"
        #endif
        let codecList = (status["codecs"] as? [String] ?? []).joined(separator: ",")
        out("Host:     macOS \(osStr) (\(arch)), codecs=\(codecList.isEmpty ? "none" : codecList)")
        out("Status:   \(ready ? "Ready" : "Action required")")
        out("URL:      \(url ?? "(unavailable)")")
        if directEnabled {
            printSection("Direct:   enabled (port \(directPort))", directURLs)
        } else {
            out("Direct:   disabled")
        }
        if displays.isEmpty {
            out("Displays: none")
        } else {
            printSection("Displays:", displays.map(formatDisplayLine))
        }
        if let consolidate = status["consolidate"] as? [String: Any], consolidate["enabled"] as? Bool == true {
            let state = consolidate["active"] as? Bool == true ? " (active)"
                : consolidate["suspended"] as? Bool == true ? " (suspended: taken back at the Mac)" : ""
            out("Consolidate: on\(state)")
        }
        let sessions = status["sessions"] as? [[String: Any]] ?? []
        let connections = status["connections"] as? Int ?? 0
        if !sessions.isEmpty {
            printSection("Sessions:", sessions.map(formatSessionLine))
        } else if connections > 0 {
            out("Sessions: \(connections)")
        } else {
            out("Sessions: none")
        }
        if let lastErr = str(status, "lastSessionError") {
            out("LastError: \(lastErr)")
        }
        if let dispErr = str(status, "displayError") {
            out("DisplayErr: \(dispErr)")
        }
        if includePeers {
            let peers = discoverPeerLines()
            if let error = peers.error, !error.isEmpty {
                out("Peers:    unavailable (\(error))")
            } else if peers.lines.isEmpty {
                out("Peers:    none")
            } else {
                printSection("Peers:", peers.lines)
            }
        }
        if !actions.isEmpty { printSection("\nAction required:", actions) }
        if !hints.isEmpty { printSection("\nHints:", hints) }
        if !actions.isEmpty || !hints.isEmpty {
            out("\nHelp:     https://tailremote.com/SKILL.md")
        }
        return 0
    }

    @inline(never)
    private static func str(_ dict: [String: Any], _ key: String) -> String? {
        guard let raw = (dict[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else { return nil }
        return raw
    }

    @inline(never)
    private static func intVal(_ dict: [String: Any], _ key: String) -> Int {
        (dict[key] as? Int) ?? (dict[key] as? Double).map { Int($0.rounded()) } ?? 0
    }

    @inline(never)
    private static func out(_ line: String) {
        fputs("\(line)\n", stdout)
    }

    @inline(never)
    private static func printSection(_ header: String, _ items: [String], stream: UnsafeMutablePointer<FILE> = stdout) {
        fputs("\(header)\n", stream)
        for item in items { fputs("  - \(item)\n", stream) }
    }

    private static func formatDisplayLine(_ display: [String: Any]) -> String {
        let name = str(display, "name") ?? str(display, "id") ?? "Display"
        let width = intVal(display, "width"), height = intVal(display, "height")
        let pixelWidth = intVal(display, "pixelWidth"), pixelHeight = intVal(display, "pixelHeight")
        let hz = intVal(display, "refreshRate")

        var meta: [String] = []
        if width > 0 && height > 0 { meta.append("\(width)x\(height)") }
        if pixelWidth > 0 && pixelHeight > 0 && (pixelWidth != width || pixelHeight != height) {
            meta.append("\(pixelWidth)x\(pixelHeight) px")
        }
        if hz > 0 { meta.append("\(hz)Hz") }
        if (display["primary"] as? Bool) == true { meta.append("primary") }
        if (display["isVirtual"] as? Bool) == true { meta.append("virtual") }
        if (display["hdr"] as? Bool) == true { meta.append("HDR") }
        if let gpu = str(display, "gpu") { meta.append(gpu) }
        return meta.isEmpty ? name : "\(name) (\(meta.joined(separator: ", ")))"
    }

    private static func formatSessionLine(_ session: [String: Any]) -> String {
        let width = intVal(session, "width"), height = intVal(session, "height")
        let fps = intVal(session, "fps")
        let isDirect = (session["direct"] as? Bool) == true

        var meta: [String] = []
        if width > 0 && height > 0 { meta.append("\(width)x\(height)") }
        if fps > 0 { meta.append("\(fps)fps") }
        if let enc = str(session, "encoder") ?? str(session, "codec") { meta.append(enc) }
        if let path = str(session, "networkPath") { meta.append(path) }
        else if isDirect { meta.append("direct") }
        if let state = str(session, "connectionState") { meta.append(state) }
        if let ice = str(session, "iceState"), ice != "connected" { meta.append("ice=\(ice)") }
        if session["framesEncoded"] is NSNumber { meta.append("frames=\(intVal(session, "framesEncoded"))") }
        if !meta.isEmpty { return meta.joined(separator: ", ") }
        return str(session, "id") ?? "active"
    }

    private enum LocalRequestResult {
        case response(Int, Data?)
        case notRunning
        case transportError(String)
    }

    private static func fetchStatus() -> [String: Any]? {
        guard case .response(let code, let data) = localRequest(method: "GET", path: "/api/status", body: nil),
              code == 200, let data else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private static func localRequest(method: String, path: String, body: [String: Any]?, timeout: TimeInterval = 5) -> LocalRequestResult {
        guard let url = URL(string: "http://127.0.0.1:17581\(path)") else { return .transportError("Invalid local API URL.") }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        req.httpMethod = method
        if method != "GET" && method != "HEAD" {
            req.setValue("http://127.0.0.1:17581", forHTTPHeaderField: "Origin")
        }
        if let body, let encoded = try? JSONSerialization.data(withJSONObject: body) {
            req.httpBody = encoded
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let sem = DispatchSemaphore(value: 0)
        var result: LocalRequestResult = .transportError("Could not reach local TailRemote host.")
        URLSession.shared.dataTask(with: req) { data, response, error in
            if let http = response as? HTTPURLResponse {
                result = .response(http.statusCode, data)
            } else if let urlErr = error as? URLError, urlErr.code == .cannotConnectToHost {
                result = .notRunning
            } else {
                result = .transportError(error?.localizedDescription ?? "Could not reach local TailRemote host.")
            }
            sem.signal()
        }.resume()
        sem.wait()
        return result
    }

    private static func resolveAppBundleURL() -> URL {
        // Walk up from Contents/MacOS/TailRemote to TailRemote.app using the real executable path
        // (CommandLine.arguments[0] is bare "tailremote" when invoked through a PATH symlink).
        if let exec = Bundle.main.executableURL?.resolvingSymlinksInPath() {
            let bundle = exec.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            if bundle.pathExtension == "app" {
                return bundle
            }
        }
        let bundleURL = Bundle.main.bundleURL.resolvingSymlinksInPath()
        if bundleURL.pathExtension == "app" {
            return bundleURL
        }
        let systemApp = URL(fileURLWithPath: "/Applications/TailRemote.app")
        if FileManager.default.fileExists(atPath: systemApp.path) {
            return systemApp
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/TailRemote.app")
    }

    private static func intFlag(_ flag: String, in args: [String]) -> Int? {
        guard let idx = args.firstIndex(of: flag), idx + 1 < args.count else { return nil }
        return Int(args[idx + 1])
    }

    private static func extractError(_ data: Data?) -> String? {
        guard let data,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let err = obj["error"] as? String else { return nil }
        return err
    }

    private static func fail(_ message: String) -> Int32 {
        fputs("Error: \(message)\n", stderr)
        return 1
    }
}
